#!/usr/bin/env python3
"""Loader of the per-repository factory configuration `.factory/factory.yaml` (pillar 2). Built into the agent image
(/opt/factory/factory_config.py, pinned by digest in gitops) like the approve-gate: what limits a repository's settings
must not change with a pull request or with an agent in the workspace.

  factory_config.py load --repo OWNER/REPO --out DIR [--operator FILE ...] [--result FILE] [--labels FILE] [--number N]
      Reads .factory/factory.yaml (and the verify script it names) from the repository's DEFAULT branch, at the commit
      that branch points to now, through the GitHub API (gh, GH_TOKEN). Never from a checkout, a pull request branch or
      the base branch of a pull request. Writes the bundle to DIR: config.json (validated, clamped values), verify.sh,
      ci-known.txt. Prints `<commit sha>:<sha256 of the bundle>:<status>` (also to --result, a Tekton result).
  factory_config.py validate FILE [--operator FILE ...]      checks a file before it is merged (exit 1 on errors)
      With --number (the issue or pull request of the run) the same call also reads the annotations ai-factory/size,
      ai-factory/history and ai-factory/plan of the task's Lease (get; a pull request is first resolved to its issue:
      branch issue-<nr>-..., else Closes / Fixes / Resolves #<nr>, else the pull request itself) and keeps them in the
      bundle as `size` ("<s|m|l> <human|plan|triage>"), `history.json` and `approved-plan.json`, so they are covered by
      the digest like every file of the bundle. A Lease that cannot be read: fail-open (no such files, the status is
      in config.json under task.lease and on stderr).
  factory_config.py plan-approval --repo OWNER/REPO --number N --run NAME --sha7 HEX7 [--wait SECONDS]
      The pipeline of a `go` run (parameter approved-plan, planning flow D2b) asks which plan it executes: the plan of the
      task's Lease (read now, not from the bundle: reconcile writes `consumed` just after it created the run) must be
      `consumed` with `by` equal to NAME or to NAME without its -resume<n> suffix, and its sha must start with HEX7. Waits up
      to --wait seconds for that. Prints {sha, comment_id, by}; exit 3 when the plan is not consumed by this run, 4 when the
      Lease could not be read (fail-closed: no approval is assumed).
  factory_config.py digest DIR                                 sha256 of a bundle
  factory_config.py file DIR NAME --expect RESULT              one of the task files (size, history.json, approved-plan.json)
  factory_config.py labels DIR --expect RESULT                 labels of the issue / PR kept in the bundle (--labels of load)
  factory_config.py get DIR FIELD [--expect RESULT] [--operator FILE ...]
      One value (dotted path, e.g. verify.max_fix_attempts) as JSON. The values are validated and clamped AGAIN with the
      operator's limits (a changed config.json cannot go past them), and with --expect the bundle's digest must match the
      result of `load` (exit 3 otherwise: the caller falls back to the operator's defaults and turns auto-merge off).

Status: absent (no file: everything as before), ok, partial (some fields dropped, see errors), invalid (whole file
ignored), error (GitHub API failed: callers turn auto-merge off), ignored / off (operator switches).
Classes of fields: R the repository decides (within allowlists), S it can only make things stricter (min / union with
the operator), O only the operator (not in the schema; a key in the file is a warning and is ignored).
Standard library + PyYAML.
"""
import argparse
import base64
import hashlib
import json
import os
import re
import subprocess
import sys
import time
import urllib.parse

import yaml

CONFIG_PATH = ".factory/factory.yaml"
MAX_CONFIG_BYTES = 64 * 1024
MAX_SCRIPT_BYTES = 256 * 1024
ENGINES = ("opencode", "claude")
TASKS = ("plan", "implement", "implement_bug", "fix", "ci_fix", "review", "triage", "requirements")
SEVERITIES = ("blocker", "major", "minor")
DEFAULT_OPERATOR_FILES = ("/config/factory-config.env", "/config/review.env", "/config/routing.env", "/config/skills.env")
# Operator values used when the operator files do not set them (the values of today's ConfigMap)
OPERATOR_DEFAULTS = {
    "FACTORY_CONFIG_MODE": "observe",
    "FACTORY_CONFIG_IGNORE_REPOS": "",
    "FACTORY_CONFIG_IGNORE_SECTIONS": "",
    "FACTORY_MAX_BUILD_MINUTES": "30",
    "FACTORY_MAX_FIX_ATTEMPTS": "3",
    "FACTORY_MAX_SELF_REVIEW_FIX_ROUNDS": "1",
    "FACTORY_MAX_CI_WAIT_SECONDS": "1800",
    "FACTORY_MAX_REQUIREMENTS_OPEN": "2",
    "FACTORY_MAX_OPUS_PLANS": "3",
    "FACTORY_MAX_CLAUDE_SECONDS": "7200",
    "FACTORY_VERIFY_SERVICES": "postgres",
    "FACTORY_AUTO_RUN_REPOS": "",
    "FACTORY_ALLOWED_MODELS_CLAUDE": "sonnet haiku",
    "FACTORY_ALLOWED_MODELS_CLAUDE_PLAN": "opus sonnet haiku",
    "FACTORY_ALLOWED_MODELS_OPENCODE": "opencode-go/deepseek-v4.1-flash",
    "FACTORY_ALLOWED_VARIANTS_OPENCODE": "low high max",
    "AUTO_REVIEW_BLOCKING": "blocker",
    "AUTO_REVIEW_FIX_ROUNDS": "1",
    # skills packs (agents/skills/packs): which packs a repository may choose, the packs of every repository without an
    # entry, and the packs per repository as a list "owner/repo:pack[,pack] ..." (the pack core is always installed)
    "FACTORY_ALLOWED_SKILL_PACKS": "",
    "FACTORY_SKILL_PACKS_DEFAULT": "",
    "FACTORY_SKILL_PACKS": "",
    "FACTORY_SKILLS_AUTODETECT": "off",   # on: packs of the languages found in the repository (go.mod -> go, pyproject.toml -> python, package.json/tsconfig.json -> typescript)
    "FACTORY_SKILLS_MODE": "observe",   # observe: the selection is only logged; enforce: the packs are installed
}
# Keys that belong to the operator: named so that the warning says why they are ignored
OPERATOR_ONLY = {
    "approve": "approving pull requests (REVIEW_APPROVE_REPOS)",
    "auto_review": "the independent review before auto-merge (AUTO_REVIEW)",
    "slots": "LLM slots (LLM_SLOTS_*)",
    "quota": "usage limits and fallbacks",
    "secrets": "secrets",
    "resources": "pod resources",
    "repos": "the repositories the factory serves",
}
ENV_NAME = re.compile(r"^(REPO_[A-Z0-9_]{1,59}|VERIFY_GATES)$")
SCRIPT_PATH = re.compile(r"^\.factory/[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$")
GLOB_PATH = re.compile(r"^[A-Za-z0-9._*?/-]+$")
MODEL = re.compile(r"^[A-Za-z0-9._:/@-]{1,100}$")


class ConfigError(Exception):
    pass


# --- JSON Schema (factory.schema.json): structural check next to the hand-written validators; log only, never changes the result ---
SCHEMA_FILES = (os.path.join(os.path.dirname(os.path.abspath(__file__)), "factory.schema.json"), "/opt/factory/factory.schema.json")


def schema_errors(data):
    """-> list of "path: message" for a parsed file, [] when it fits the schema, None when the check cannot run
    (no jsonschema module or no schema file). Warnings of the run only: v_* still decides what is used."""
    try:
        import jsonschema
    except ImportError:
        return None
    for path in SCHEMA_FILES:
        try:
            with open(path, encoding="utf-8") as f:
                schema = json.load(f)
            break
        except (OSError, ValueError):
            continue
    else:
        return None
    try:
        v = jsonschema.Draft202012Validator(schema)
        return sorted(f"{'.'.join(str(x) for x in e.absolute_path) or '(file)'}: {e.message[:200]}" for e in v.iter_errors(data))[:20]
    except Exception:  # noqa: BLE001 (observe only: a damaged schema or a pathological file must not fail `load`)
        return None


# --- YAML: safe, no aliases or anchors, no duplicate keys ---
class StrictLoader(yaml.SafeLoader):
    def compose_node(self, parent, index):
        if self.check_event(yaml.AliasEvent):
            raise ConfigError("YAML aliases are not allowed")
        event = self.peek_event()
        if getattr(event, "anchor", None):
            raise ConfigError("YAML anchors are not allowed")
        return super().compose_node(parent, index)

    def construct_mapping(self, node, deep=False):
        seen = set()
        for key_node, _ in node.value:
            key = self.construct_object(key_node, deep=deep)
            if key in seen:
                raise ConfigError(f"duplicate key {key!r} (line {key_node.start_mark.line + 1})")
            seen.add(key)
        return super().construct_mapping(node, deep=deep)


StrictLoader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, StrictLoader.construct_mapping)


def parse_yaml(text):
    if len(text.encode()) > MAX_CONFIG_BYTES:
        raise ConfigError(f"file larger than {MAX_CONFIG_BYTES} bytes")
    try:
        data = yaml.load(text, Loader=StrictLoader)  # noqa: S506 (StrictLoader is a SafeLoader)
    except ConfigError:
        raise
    except yaml.YAMLError as e:
        raise ConfigError(f"YAML: {str(e).splitlines()[0][:200]}")
    if not isinstance(data, dict):
        raise ConfigError("the file must be a mapping")
    if data.get("version") != 1:
        raise ConfigError("version must be 1")
    return data


# --- operator settings: KEY=VALUE files as the ConfigMap holds them (sourced by bash elsewhere) ---
def read_operator(files):
    op = dict(OPERATOR_DEFAULTS)
    for path in files:
        try:
            text = read_bytes(path).decode("utf-8")
        except (OSError, UnicodeDecodeError):
            continue
        for line in text.splitlines():
            m = re.match(r'^\s*([A-Z][A-Z0-9_]*)=(.*)$', line)
            if not m:
                continue
            value = m.group(2).strip()
            if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
                value = value[1:-1]
            op[m.group(1)] = value
    return op


def op_int(op, key):
    try:
        return int(op.get(key, OPERATOR_DEFAULTS.get(key, "0")))
    except ValueError:
        return int(OPERATOR_DEFAULTS.get(key, "0"))


def op_list(op, key):
    return op.get(key, OPERATOR_DEFAULTS.get(key, "")).replace(",", " ").split()


def read_bytes(path):
    with open(path, "rb") as f:
        return f.read()


# --- validation and composition ---
class Result:
    def __init__(self):
        self.errors, self.warnings = [], []

    def err(self, field, why):
        self.errors.append(f"{field}: {why}")

    def warn(self, field, why):
        self.warnings.append(f"{field}: {why}")


def is_int(v):
    return isinstance(v, int) and not isinstance(v, bool)


def clamp_int(res, field, v, lo, hi):
    """S/limited integer: wrong type or below lo -> dropped (None); above hi -> hi (stricter or the operator's limit)."""
    if not is_int(v) or v < lo:
        res.err(field, f"must be an integer >= {lo}")
        return None
    if v > hi:
        res.warn(field, f"{v} is above the operator's limit {hi}; {hi} used")
        return hi
    return v


def short_text(res, field, v, limit, single_line=True):
    if not isinstance(v, str) or not v.strip():
        res.err(field, "must be a non-empty string")
        return None
    if len(v.encode()) > limit or "\0" in v or (single_line and ("\n" in v or "\r" in v)):
        res.err(field, f"at most {limit} bytes" + (", one line" if single_line else ""))
        return None
    return v


def mapping(res, field, v):
    if not isinstance(v, dict):
        res.err(field, "must be a mapping")
        return None
    return v


def unknown_keys(res, prefix, data, known):
    for k in data:
        if k not in known:
            res.warn(f"{prefix}{k}", "unknown key, ignored")


def safe_relpath(p):
    return isinstance(p, str) and 0 < len(p) <= 256 and not p.startswith("/") and "\\" not in p \
        and ".." not in p.split("/") and "//" not in p and GLOB_PATH.match(p) is not None


def v_verify(res, d, op):
    out = {}
    unknown_keys(res, "verify.", d, {"script", "command", "build_timeout_minutes", "max_fix_attempts",
                                     "self_review_fix_rounds", "regression_test", "env", "services"})
    if "script" in d and "command" in d:
        res.err("verify", "script and command are exclusive; both ignored")
    elif "script" in d:
        s = d["script"]
        if isinstance(s, str) and SCRIPT_PATH.match(s) and ".." not in s.split("/") and len(s) <= 200:
            out["script"] = s
        else:
            res.err("verify.script", "must be a path under .factory/ (letters, digits, . _ -)")
    elif "command" in d:
        c = short_text(res, "verify.command", d["command"], 1024)
        if c is not None:
            out["command"] = c
    if "build_timeout_minutes" in d:
        v = clamp_int(res, "verify.build_timeout_minutes", d["build_timeout_minutes"], 1, op_int(op, "FACTORY_MAX_BUILD_MINUTES"))
        if v is not None:
            out["build_timeout_minutes"] = v
    if "max_fix_attempts" in d:
        v = clamp_int(res, "verify.max_fix_attempts", d["max_fix_attempts"], 0, op_int(op, "FACTORY_MAX_FIX_ATTEMPTS"))
        if v is not None:
            out["max_fix_attempts"] = v
    if "self_review_fix_rounds" in d:
        v = clamp_int(res, "verify.self_review_fix_rounds", d["self_review_fix_rounds"], 0,
                      op_int(op, "FACTORY_MAX_SELF_REVIEW_FIX_ROUNDS"))
        if v is not None:
            out["self_review_fix_rounds"] = v
    if "regression_test" in d:
        if d["regression_test"] in ("auto", "always"):
            out["regression_test"] = d["regression_test"]
        else:
            res.err("verify.regression_test", "auto or always (it cannot be turned off)")
    if "env" in d:
        env = mapping(res, "verify.env", d["env"])
        if env is not None:
            clean = {}
            for k, v in env.items():
                if not isinstance(k, str) or not ENV_NAME.match(k):
                    res.err(f"verify.env.{k}", "name must be REPO_<NAME> or VERIFY_GATES")
                    continue
                if isinstance(v, bool) or v is None or not isinstance(v, (str, int, float)):
                    res.err(f"verify.env.{k}", "value must be a string or a number")
                    continue
                v = str(v)
                if len(v.encode()) > 1024 or "\0" in v or "\n" in v:
                    res.err(f"verify.env.{k}", "value: at most 1024 bytes, one line")
                    continue
                if len(clean) >= 20:
                    res.err(f"verify.env.{k}", "at most 20 variables")
                    continue
                clean[k] = v
            if clean:
                out["env"] = clean
    if "services" in d:
        allowed = op_list(op, "FACTORY_VERIFY_SERVICES")
        sv = d["services"]
        if isinstance(sv, list) and all(isinstance(x, str) and x in allowed for x in sv):
            out["services"] = sorted(set(sv))
        else:
            res.err("verify.services", f"a list of: {', '.join(allowed) or '(none)'}")
    return out


def v_ci(res, d, op):
    out = {}
    unknown_keys(res, "ci.", d, {"known_failures", "wait_seconds"})
    if "known_failures" in d:
        kf = d["known_failures"]
        if not isinstance(kf, list):
            res.err("ci.known_failures", "must be a list")
        else:
            clean = []
            for i, e in enumerate(kf):
                f = f"ci.known_failures[{i}]"
                if len(clean) >= 50:
                    res.err(f, "at most 50 entries")
                    break
                if not isinstance(e, dict) or set(e) - {"pattern", "reason"}:
                    res.err(f, "must be {pattern, reason}")
                    continue
                pat = short_text(res, f + ".pattern", e.get("pattern"), 512)
                why = short_text(res, f + ".reason", e.get("reason"), 500)
                if pat is None or why is None:
                    continue
                if "\t" in pat or "\t" in why:
                    res.err(f, "no TAB characters")
                    continue
                try:
                    re.compile(pat)
                except re.error as ex:
                    res.err(f + ".pattern", f"not a valid regular expression: {ex}")
                    continue
                clean.append({"pattern": pat, "reason": why})
            if clean:
                out["known_failures"] = clean
    if "wait_seconds" in d:
        v = clamp_int(res, "ci.wait_seconds", d["wait_seconds"], 0, op_int(op, "FACTORY_MAX_CI_WAIT_SECONDS"))
        if v is not None:
            out["wait_seconds"] = v
    return out


def v_protected(res, v):
    if not isinstance(v, list):
        res.err("protected_paths", "must be a list")
        return None
    clean = []
    for i, p in enumerate(v):
        if len(clean) >= 100:
            res.err("protected_paths", "at most 100 entries")
            break
        if safe_relpath(p):
            clean.append(p)
        else:
            res.err(f"protected_paths[{i}]", "relative path or glob (* ? **), no '..', no leading /")
    return sorted(set(clean)) or None


GATE_ID = re.compile(r"^[a-z0-9][a-z0-9-]{0,39}$")
GATE_WHEN = {"paths", "dependency_major"}


def v_gates(res, v):
    """gates (class S): the repository can only ADD a reason for a person to decide. A bad gate is dropped with an error
    (never turned into a fired gate), so a typo cannot hold every pull request of the repository."""
    if not isinstance(v, list):
        res.err("gates", "must be a list")
        return None
    clean, seen = [], set()
    for i, g in enumerate(v):
        f = f"gates[{i}]"
        if len(clean) >= 30:
            res.err("gates", "at most 30 entries")
            break
        if not isinstance(g, dict):
            res.err(f, "must be a mapping")
            continue
        unknown_keys(res, f + ".", g, {"id", "when", "reason"})
        gid = g.get("id")
        if not isinstance(gid, str) or not GATE_ID.match(gid) or gid in seen:
            res.err(f + ".id", "unique, lowercase letters, digits and '-', at most 40 characters")
            continue
        w = g.get("when")
        if not isinstance(w, dict) or not w:
            res.err(f + ".when", "must be a non-empty mapping")
            continue
        bad = sorted(set(w) - GATE_WHEN)
        if bad:  # a gate with a condition we do not know would fire broader than its author meant: drop it whole
            res.err(f + ".when", f"unknown condition {bad[0]!r}; gate dropped")
            continue
        when = {}
        if "paths" in w:
            paths = w["paths"]
            if not isinstance(paths, list) or not paths or len(paths) > 20 or not all(safe_relpath(x) for x in paths):
                res.err(f + ".when.paths", "1..20 relative paths or globs (* ? **), no '..', no leading /")
                continue
            when["paths"] = sorted(set(paths))
        if "dependency_major" in w:
            if w["dependency_major"] is not True:
                res.err(f + ".when.dependency_major", "must be true")
                continue
            when["dependency_major"] = True
        if not when:
            res.err(f + ".when", "no known condition")
            continue
        entry = {"id": gid, "when": when}
        if "reason" in g:
            r = short_text(res, f + ".reason", g["reason"], 200)
            if r is None:
                continue
            entry["reason"] = r
        seen.add(gid)
        clean.append(entry)
    return clean or None


def v_review(res, d, op):
    out = {}
    unknown_keys(res, "review.", d, {"blocking", "fix_rounds", "advice", "focus"})
    base = set(op_list(op, "AUTO_REVIEW_BLOCKING")) & set(SEVERITIES) or {"blocker"}
    if "blocking" in d:
        b = d["blocking"]
        if isinstance(b, list) and all(x in SEVERITIES for x in b):
            out["blocking"] = [s for s in SEVERITIES if s in base | set(b)]
        else:
            res.err("review.blocking", "a list of: blocker, major, minor")
    if "fix_rounds" in d:
        v = clamp_int(res, "review.fix_rounds", d["fix_rounds"], 0, op_int(op, "AUTO_REVIEW_FIX_ROUNDS"))
        if v is not None:
            out["fix_rounds"] = v
    if "advice" in d:
        if isinstance(d["advice"], bool):
            if d["advice"]:
                out["advice"] = True
        else:
            res.err("review.advice", "must be true or false")
    if "focus" in d:
        f = short_text(res, "review.focus", d["focus"], 2048, single_line=False)
        if f is not None:
            out["focus"] = f
    return out


def v_engines(res, d, op):
    out = {}
    unknown_keys(res, "engines.", d, {"default", "tasks", "models", "variants"})
    if "default" in d:
        if d["default"] in ENGINES:
            out["default"] = d["default"]
        else:
            res.err("engines.default", "opencode or claude")
    if "tasks" in d:
        t = mapping(res, "engines.tasks", d["tasks"])
        if t is not None:
            clean = {}
            for k, v in t.items():
                if k not in TASKS:
                    res.err(f"engines.tasks.{k}", f"unknown task ({', '.join(TASKS)})")
                elif v not in ENGINES:
                    res.err(f"engines.tasks.{k}", "opencode or claude")
                else:
                    clean[k] = v
            if clean:
                out["tasks"] = clean
    for kind, prefix in (("models", "FACTORY_ALLOWED_MODELS"), ("variants", "FACTORY_ALLOWED_VARIANTS")):
        if kind not in d:
            continue
        m = mapping(res, f"engines.{kind}", d[kind])
        if m is None:
            continue
        clean = {}
        for eng, per in m.items():
            f = f"engines.{kind}.{eng}"
            if eng not in ENGINES or not isinstance(per, dict):
                res.err(f, "engine opencode or claude, with a mapping of task -> value")
                continue
            for task, val in per.items():
                ff = f"{f}.{task}"
                if task != "default" and task not in TASKS:
                    res.err(ff, "unknown task")
                    continue
                key = f"{prefix}_{eng.upper()}"
                allowed = op_list(op, f"{key}_{task.upper()}") if task != "default" and f"{key}_{task.upper()}" in op \
                    else op_list(op, key)
                if not isinstance(val, str) or not MODEL.match(val) or val not in allowed:
                    res.err(ff, f"not allowed by the operator ({', '.join(allowed) or 'nothing'})")
                    continue
                clean.setdefault(eng, {})[task] = val
        if clean:
            out[kind] = clean
    return out


def v_triage(res, d):
    out = {}
    unknown_keys(res, "triage.", d, {"split_size"})
    if "split_size" in d:
        if d["split_size"] in ("M", "L"):
            out["split_size"] = d["split_size"]
        else:
            res.err("triage.split_size", "M or L")
    return out


PACK_NAME = re.compile(r"^[a-z][a-z0-9-]{0,30}$")


def v_skills(res, d, op):
    out = {}
    unknown_keys(res, "skills.", d, {"packs"})
    if "packs" in d:
        allowed = op_list(op, "FACTORY_ALLOWED_SKILL_PACKS")
        v = d["packs"]
        if not isinstance(v, list) or len(v) > 10:
            res.err("skills.packs", "a list of at most 10 pack names")
        else:
            clean = []
            for p in v:
                if not isinstance(p, str) or not PACK_NAME.match(p):
                    res.err("skills.packs", "a pack name is lowercase letters, digits and -")
                elif p not in allowed:
                    res.err("skills.packs", f"{p!r} not allowed by the operator ({', '.join(allowed) or 'nothing'})")
                elif p not in clean:
                    clean.append(p)
            if clean:
                out["packs"] = clean
    return out


# Files that show the language of (a part of) a repository, anywhere in its tree up to STACK_MAX_DEPTH directories deep
STACK_MARKERS = {"go.mod": "go", "pyproject.toml": "python", "setup.py": "python", "setup.cfg": "python",
                 "pytest.ini": "python", "tox.ini": "python", "requirements.txt": "python",
                 "package.json": "typescript", "tsconfig.json": "typescript"}
STACK_SKIP_DIRS = {"vendor", "node_modules", "testdata", "third_party", "site-packages", ".git", ".venv", "venv"}
STACK_MAX_DEPTH = 4


def stacks_from_tree(paths):
    """-> sorted languages whose marker file is in the list of paths (outside vendored or test-data directories)."""
    found = set()
    for path in paths:
        parts = path.split("/")
        if len(parts) - 1 > STACK_MAX_DEPTH or any(d in STACK_SKIP_DIRS for d in parts[:-1]):
            continue
        if parts[-1] in STACK_MARKERS:
            found.add(STACK_MARKERS[parts[-1]])
    return sorted(found)


def detect_stacks(repo, sha):
    """-> (languages, truncated) of the commit's tree, from the API (one call); a failure gives ([], True)."""
    try:
        tree = gh_json(f"repos/{repo}/git/trees/{sha}?recursive=1")
    except (RuntimeError, ValueError):
        return [], True
    if not isinstance(tree, dict):
        return [], True
    paths = [e.get("path", "") for e in tree.get("tree", []) if e.get("type") == "blob"]
    return stacks_from_tree(paths), bool(tree.get("truncated"))


def select_skill_packs(cfg, op, repo, stacks=None):
    """-> packs to install for a repository: core, then the operator's packs for it (its entry in FACTORY_SKILL_PACKS, else
    FACTORY_SKILL_PACKS_DEFAULT), then the packs of the file; all but core only from FACTORY_ALLOWED_SKILL_PACKS."""
    allowed = op_list(op, "FACTORY_ALLOWED_SKILL_PACKS")
    mine = None
    for entry in op.get("FACTORY_SKILL_PACKS", "").split():
        name, _, packs = entry.partition(":")
        if name.lower() == repo.lower():
            mine = [x for x in packs.split(",") if x]
    chosen = mine if mine is not None else op_list(op, "FACTORY_SKILL_PACKS_DEFAULT")
    chosen = list(chosen) + list((cfg.get("skills") or {}).get("packs") or [])
    if op.get("FACTORY_SKILLS_AUTODETECT", "off") == "on":
        chosen += [x for x in (stacks or []) if isinstance(x, str)]
    out = ["core"]
    for p in chosen:
        if p != "core" and p in allowed and p not in out:
            out.append(p)
    return out


def v_issues(res, d, op, repo):
    out = {}
    unknown_keys(res, "issues.", d, {"auto_run_new"})
    if "auto_run_new" in d:
        if not isinstance(d["auto_run_new"], bool):
            res.err("issues.auto_run_new", "must be true or false")
        else:
            allowed = repo_listed(op_list(op, "FACTORY_AUTO_RUN_REPOS"), repo)
            if d["auto_run_new"] and not allowed:
                res.warn("issues.auto_run_new", "the operator does not allow automatic runs for this repository")
            out["auto_run_new"] = bool(d["auto_run_new"] and allowed)
    return out


def v_requirements(res, d, op):
    out = {}
    unknown_keys(res, "requirements.", d, {"enabled", "max_open"})
    if "enabled" in d:
        if isinstance(d["enabled"], bool):
            out["enabled"] = d["enabled"]
        else:
            res.err("requirements.enabled", "must be true or false")
    if "max_open" in d:
        v = clamp_int(res, "requirements.max_open", d["max_open"], 1, op_int(op, "FACTORY_MAX_REQUIREMENTS_OPEN"))
        if v is not None:
            out["max_open"] = v
    return out


def v_budgets(res, d, op):
    out = {}
    unknown_keys(res, "budgets.", d, {"opus_plans_per_task", "claude_seconds_per_task"})
    for key, lim in (("opus_plans_per_task", "FACTORY_MAX_OPUS_PLANS"), ("claude_seconds_per_task", "FACTORY_MAX_CLAUDE_SECONDS")):
        if key in d:
            v = clamp_int(res, f"budgets.{key}", d[key], 0, op_int(op, lim))
            if v is not None:
                out[key] = v
    return out


def repo_listed(items, repo):
    return "*" in items or repo.lower() in {i.lower() for i in items}


SECTIONS = ("verify", "ci", "protected_paths", "auto_merge", "gates", "review", "engines", "triage", "issues", "requirements", "budgets", "skills")


def normalize(data, op, repo, res=None):
    """Validated, clamped values of a parsed file (or of config.json again). Fields that fail are left out."""
    res = res or Result()
    out = {}
    ignored = {s.split(":", 1)[1] for s in op_list(op, "FACTORY_CONFIG_IGNORE_SECTIONS")
               if ":" in s and s.split(":", 1)[0].lower() == repo.lower()}
    for k in data:
        if k == "version":
            continue
        if k in OPERATOR_ONLY:
            res.warn(k, f"set by the operator only ({OPERATOR_ONLY[k]}); ignored")
        elif k not in SECTIONS:
            res.warn(k, "unknown key, ignored")
    for sec in SECTIONS:
        if sec not in data:
            continue
        if sec in ignored:
            res.warn(sec, "section switched off by the operator (FACTORY_CONFIG_IGNORE_SECTIONS)")
            continue
        v = data[sec]
        if sec == "protected_paths":
            val = v_protected(res, v)
        elif sec == "gates":
            val = v_gates(res, v)
        elif sec == "auto_merge":
            if not isinstance(v, bool):
                res.err("auto_merge", "must be true or false")
                val = None
            else:
                val = False if v is False else None  # true changes nothing: the operator decides whether it is on
        else:
            d = mapping(res, sec, v)
            if d is None:
                continue
            val = {"verify": lambda: v_verify(res, d, op), "ci": lambda: v_ci(res, d, op),
                   "review": lambda: v_review(res, d, op), "engines": lambda: v_engines(res, d, op),
                   "triage": lambda: v_triage(res, d), "issues": lambda: v_issues(res, d, op, repo),
                   "requirements": lambda: v_requirements(res, d, op), "budgets": lambda: v_budgets(res, d, op),
                   "skills": lambda: v_skills(res, d, op)}[sec]()
        if val not in (None, {}):
            out[sec] = val
    return out, res


# --- task state of the Lease (size, history, plan) ---
LEASE_ANNOTATIONS = {"size": "ai-factory/size", "history.json": "ai-factory/history", "approved-plan.json": "ai-factory/plan"}
# size-scope: "run" when the size is a person's `@ai size` written on the issue / pull request of this run (a fix on a pull request
# then keeps the plan model of that size; a size inherited from the issue does not make the fix's plan an Opus plan)
TASK_FILES = ("size", "size-scope", "history.json", "approved-plan.json")
SIZES = ("s", "m", "l")
SIZE_SRC = ("human", "plan", "triage")
MAX_TASK_JSON = 16 * 1024
BRANCH_ISSUE = re.compile(r"^issue-([0-9]+)(-|$)")
CLOSES_ISSUE = re.compile(r"(?i)\b(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\s*:?\s+#([0-9]+)")
SA_DIR = "/var/run/secrets/kubernetes.io/serviceaccount"


def task_lease_name(key):
    """The name of the task Lease of KEY: the same as task_lease_name of agents/reconcile/task-lease.sh."""
    n = re.sub(r"[^a-z0-9]+", "-", key.lower()).strip("-")[:40]
    if n.endswith("-"):
        n = n[:-1]
    return "task-%s-%s" % (n, hashlib.sha1(key.encode()).hexdigest()[:10])


def resolve_task_key(repo, number):
    """The task of an issue or pull request of REPO: an issue is its own task; a pull request belongs to the issue of its
    branch (issue-<nr>-...) or the first one its description closes, as reconcile.sh pr_task does (same repository, an
    author that is a bot or has write access by the permission API); anything else, an unreadable pull request included: the key of the number."""
    key = f"{repo}#{number}"
    try:
        obj = gh_json(f"repos/{repo}/issues/{number}")  # an issue number also answers for a pull request
        if not isinstance(obj, dict) or "pull_request" not in obj:
            return key
        pr = gh_json(f"repos/{repo}/pulls/{number}")
        if not isinstance(pr, dict):
            return key
        head = pr.get("head") or {}
        if ((head.get("repo") or {}).get("full_name") or "").lower() != repo.lower():
            return key
        m = BRANCH_ISSUE.match(head.get("ref") or "") or CLOSES_ISSUE.search(pr.get("body") or "")
        if not m:
            return key
        user = pr.get("user") or {}
        if user.get("type") != "Bot":
            # A person names the task only with write access, read from the API like reconcile.sh pr_task does (author_association
            # says nothing about the permission on the repository: a member of the organisation may only read it)
            login = user.get("login") or ""
            if not re.match(r"^[A-Za-z0-9][A-Za-z0-9-]{0,38}$", login):
                return key
            perm = gh_json(f"repos/{repo}/collaborators/{login}/permission")
            if not isinstance(perm, dict) or perm.get("permission") not in ("admin", "maintain", "write"):
                return key
        return f"{repo}#{m.group(1)}"
    except (RuntimeError, ValueError, OSError):
        return key


def read_lease_annotations(name):
    """-> (status, annotations): GET of Lease NAME with the service account of the pod. ok / absent (404) / error."""
    import ssl
    import urllib.error
    import urllib.request
    try:
        host, port = os.environ.get("KUBERNETES_SERVICE_HOST", "kubernetes.default.svc"), os.environ.get("KUBERNETES_SERVICE_PORT", "443")
        ns = open(f"{SA_DIR}/namespace").read().strip()
        req = urllib.request.Request(f"https://{host}:{port}/apis/coordination.k8s.io/v1/namespaces/{ns}/leases/{name}",
                                     headers={"Authorization": "Bearer " + open(f"{SA_DIR}/token").read().strip()})
        with urllib.request.urlopen(req, timeout=10, context=ssl.create_default_context(cafile=f"{SA_DIR}/ca.crt")) as r:
            return "ok", ((json.loads(r.read()).get("metadata") or {}).get("annotations") or {})
    except urllib.error.HTTPError as e:
        return ("absent", {}) if e.code == 404 else ("error", {})
    except Exception:  # fail-open: no state of the task is no routing by size
        return "error", {}


def norm_size(raw):
    """ai-factory/size {v, src, ...} -> "<s|m|l> <human|plan|triage>" or None."""
    try:
        d = json.loads(raw)
    except (TypeError, ValueError):
        return None
    if not isinstance(d, dict):
        return None
    v, src = str(d.get("v", "")).lower(), d.get("src")
    return f"{v} {src}\n" if v in SIZES and src in SIZE_SRC else None


def norm_json(raw, want):
    """A JSON annotation (history: list or object, plan: object) -> compact text, or None when it is not valid, of the wrong
    kind or longer than MAX_TASK_JSON."""
    try:
        d = json.loads(raw)
    except (TypeError, ValueError):
        return None
    if not isinstance(d, want):
        return None
    text = json.dumps(d, sort_keys=True, ensure_ascii=False, separators=(",", ":")) + "\n"
    return text if len(text.encode()) <= MAX_TASK_JSON else None


# The one valid size command (SIZE_CMD_RE of agents/reconcile/reserved-command.sh, in Python's syntax: \Z for \z)
SIZE_CMD = re.compile(r"\A@ai[ \t\r\n\f]+(?i:size[ \t\r\n\f]+([sml]))[ \t\r\n\f]*\Z")
# How long a run waits for a size command that the reconciler has not applied yet (its scan runs every few ticks: in mm round 5
# `@ai implement` came a minute after `@ai size`, the run loaded the Lease at 12:33:57 and the size was written at 12:34:30)
def _env_int(name, default, empty=0):
    """An int from the environment: a missing variable gives DEFAULT, an empty one gives EMPTY (the old `or 0`), and a value
    that is not an int is reported on stderr and ignored, so a typo in one variable never breaks every subcommand."""
    raw = os.environ.get(name)
    if raw is None:
        return default
    raw = raw.strip()
    if not raw:
        return empty
    try:
        return int(raw)
    except ValueError:
        print(f"warning: ignoring invalid {name}={raw!r}, using {default}", file=sys.stderr)
        return default


SIZE_WAIT_SECONDS = _env_int("FACTORY_SIZE_WAIT_SECONDS", 240)
SIZE_POLL_SECONDS = 10
# CMD_BOT_ALLOW of agents/reconcile/commands.sh: "login@owner/repo" pairs of a Bot whose size command the reconciler applies
CMD_BOT_ALLOW = os.environ.get("CMD_BOT_ALLOW", "klaudiuszai[bot]@Majowka/factory-canary").split()


def pending_size_command(repo, numbers, ann):
    """The newest `@ai size` of a person on the issue / pull request NUMBERS (last 24 h) that is newer than the size of the
    Lease (annotations ANN): (comment id, size) or None. Only an author with write access counts (the reconciler applies no
    other: waiting for the command of a reader would cost every run of the task the whole wait). Never raises."""
    try:
        cur = json.loads(ann.get(LEASE_ANNOTATIONS["size"]) or "{}")
    except (TypeError, ValueError):
        cur = {}
    cur = cur if isinstance(cur, dict) else {}
    cur_at = str(cur.get("at") or "")
    since = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - 86400))
    best, perms = None, {}
    for n in dict.fromkeys(numbers):
        try:
            items = gh_json(f"repos/{repo}/issues/{n}/comments?per_page=100&since={since}") or []
        except (RuntimeError, ValueError, OSError):
            continue
        for c in items if isinstance(items, list) else []:
            if not isinstance(c, dict):
                continue
            user = c.get("user") or {}
            login = user.get("login") or ""
            allowed_bot = user.get("type") == "Bot" and f"{login}@{repo}" in CMD_BOT_ALLOW
            if user.get("type") == "Bot" and not allowed_bot:
                continue
            m = SIZE_CMD.match(c.get("body") or "")
            # The comment the Lease names is applied, whatever its updated_at says now. Others count by created_at: updated_at also
            # moves on a reaction (the reconciler's +1 on an older command), which would make an applied command look pending and
            # cost every run of the task the whole wait. An edited old command is left to the reconciler (not waited for).
            if c.get("id") == cur.get("comment_id"):
                continue
            at = str(c.get("created_at") or "")
            if m and at > cur_at and (best is None or at > best[0]) and (allowed_bot or can_write(repo, login, perms)):
                best = (at, c.get("id"), m.group(1).lower())
    return best[1:] if best else None


def can_write(repo, login, cache):
    """Write access of LOGIN to REPO (the permission API, as the reconciler's input_can_write); unreadable = no."""
    if login not in cache:
        ok = False
        if re.match(r"^[A-Za-z0-9][A-Za-z0-9-]{0,38}$", login):
            try:
                perm = gh_json(f"repos/{repo}/collaborators/{login}/permission")
                ok = isinstance(perm, dict) and perm.get("permission") in ("admin", "maintain", "write")
            except (RuntimeError, ValueError, OSError):
                ok = False
        cache[login] = ok
    return cache[login]


def wait_for_size(repo, numbers, key, status, ann):
    """A size command of the issue / pull request that the reconciler has not written to the Lease yet: the Lease is read
    again every SIZE_POLL_SECONDS, at most SIZE_WAIT_SECONDS, until its size is at least as new. -> (status, ann)."""
    if SIZE_WAIT_SECONDS <= 0 or status == "error":
        return status, ann
    pend = pending_size_command(repo, numbers, ann)
    if not pend:
        return status, ann
    print(f"task {key}: size command {pend[0]} ({pend[1]}) not in the Lease yet, waiting up to {SIZE_WAIT_SECONDS}s", file=sys.stderr)
    deadline = time.time() + SIZE_WAIT_SECONDS
    while time.time() < deadline:
        time.sleep(SIZE_POLL_SECONDS)
        status, ann = read_lease_annotations(task_lease_name(key))
        if status == "ok" and not pending_size_command(repo, numbers, ann):
            print(f"task {key}: size in the Lease", file=sys.stderr)
            return status, ann
    print(f"task {key}: the size command was not applied within {SIZE_WAIT_SECONDS}s: the run goes on without it", file=sys.stderr)
    return status, ann


def size_on_run(repo, number, key, raw):
    """True when the size (annotation RAW) is a person's `@ai size` written on NUMBER itself. A pull request of an issue's task
    inherits the issue's size: only a command on the pull request (its comment's issue_url ends in NUMBER) counts as the size
    of the fix. Fail-closed (an unreadable comment is not on the run): the fix is then planned as a fix (CLAUDE_MODEL_PLAN_PR)."""
    try:
        d = json.loads(raw)
        if not isinstance(d, dict) or d.get("src") != "human":
            return False
        if key == f"{repo}#{number}":
            return True
        cid = d.get("comment_id")
        if not isinstance(cid, int) or isinstance(cid, bool) or cid <= 0:
            return False
        c = gh_json(f"repos/{repo}/issues/comments/{cid}")
        return isinstance(c, dict) and str(c.get("issue_url") or "").rsplit("/", 1)[-1] == str(number)
    except Exception:  # fail-closed: a fix plan
        return False


def task_files(repo, number):
    """-> (task info for config.json, {file name: text}) of the task of NUMBER (issue or pull request). Never raises."""
    key = resolve_task_key(repo, number)
    status, ann = read_lease_annotations(task_lease_name(key))
    try:
        status, ann = wait_for_size(repo, [str(number), key.rsplit("#", 1)[1]], key, status, ann)
    except Exception as e:  # fail-open: the run goes on with what the Lease has
        print(f"task {key}: could not check for a pending size command: {e}", file=sys.stderr)
    files = {}
    if status == "ok":
        n = norm_size(ann.get(LEASE_ANNOTATIONS["size"]))
        if n:
            files["size"] = n
            if size_on_run(repo, number, key, ann.get(LEASE_ANNOTATIONS["size"])):
                files["size-scope"] = "run\n"
        for name, want in (("history.json", (list, dict)), ("approved-plan.json", dict)):
            t = norm_json(ann.get(LEASE_ANNOTATIONS[name]), want)
            if t:
                files[name] = t
    return {"key": key, "lease": status, "files": sorted(files)}, files


def cmd_plan_approval(a):
    """The plan a `go` run executes, from the live Lease: consumed by this run (or the run it resumes) and sha7 as asked."""
    deadline = time.time() + max(0, a.wait)
    key = resolve_task_key(a.repo, a.number)
    base = re.sub(r"-resume[0-9]+$", "", a.run)
    why = "unknown"
    while True:
        status, ann = read_lease_annotations(task_lease_name(key))
        if status == "ok":
            try:
                plan = json.loads(ann.get(LEASE_ANNOTATIONS["approved-plan.json"]) or "")
            except (TypeError, ValueError):
                plan = None
            if not isinstance(plan, dict):
                why = "the task has no plan"
            elif plan.get("state") != "consumed":
                why = "the plan is %s, not consumed" % (plan.get("state") or "unknown")
            elif plan.get("by") not in (a.run, base):
                why = "the plan was consumed by another run"
            elif not str(plan.get("sha", "")).startswith(a.sha7) or not re.fullmatch(r"[0-9a-f]{16}", str(plan.get("sha", ""))):
                why = "the plan has another sha than %s" % a.sha7
            elif not isinstance(plan.get("comment_id"), int):
                why = "the plan has no comment"
            else:
                print(json.dumps({"sha": plan["sha"], "comment_id": plan["comment_id"], "by": plan["by"]}, sort_keys=True))
                return 0
        else:
            why = "the Lease of the task could not be read (%s)" % status
        if time.time() >= deadline:
            print("plan-approval: " + why, file=sys.stderr)
            return 4 if status != "ok" else 3
        time.sleep(a.interval)


# --- bundle ---
def bundle_digest(dirpath):
    return digest_of(read_bundle(dirpath))


def write_bundle(outdir, meta, script_text=None, labels=None, extra=None):
    os.makedirs(outdir, exist_ok=True)
    for name in os.listdir(outdir):
        p = os.path.join(outdir, name)
        if os.path.islink(p) or os.path.isfile(p):
            os.unlink(p)
    with open(os.path.join(outdir, "config.json"), "w", encoding="utf-8") as f:
        json.dump(meta, f, indent=2, sort_keys=True, ensure_ascii=False)
        f.write("\n")
    kf = meta.get("config", {}).get("ci", {}).get("known_failures")
    if kf:
        with open(os.path.join(outdir, "ci-known.txt"), "w", encoding="utf-8") as f:
            for e in kf:
                f.write(f"{e['pattern']}\t{e['reason']}\n")
    if script_text is not None:
        with open(os.path.join(outdir, "verify.sh"), "w", encoding="utf-8") as f:
            f.write(script_text)
    if labels is not None:
        with open(os.path.join(outdir, "labels"), "w", encoding="utf-8") as f:
            f.write("".join(f"{l}\n" for l in labels))
    for name, text in sorted((extra or {}).items()):
        if name not in TASK_FILES:
            raise ConfigError(f"{name}: not a task file")
        with open(os.path.join(outdir, name), "w", encoding="utf-8") as f:
            f.write(text)
    return bundle_digest(outdir)


def read_labels(path):
    """Labels of the issue / pull request, one per line (written by the load task from the API), at most 100."""
    text = read_bytes(path).decode("utf-8", errors="replace")
    return [l.strip() for l in text.splitlines() if l.strip() and len(l) <= 200][:100]


# --- GitHub ---
def gh(*args):
    return subprocess.run(["gh", *args], capture_output=True, text=True)


def gh_json(path):
    p = gh("api", path)
    if p.returncode != 0:
        if "404" in p.stderr or "Not Found" in p.stderr:
            return None
        raise RuntimeError(f"{path.split('?')[0]}: {p.stderr.strip()[:150]}")
    return json.loads(p.stdout)


def fetch_file(repo, path, sha, limit):
    """-> text or None (404). Only a regular file (not a symlink or submodule) within the size limit."""
    obj = gh_json(f"repos/{repo}/contents/{path}?ref={sha}")
    if obj is None:
        return None
    if not isinstance(obj, dict) or obj.get("type") != "file":
        raise ConfigError(f"{path}: not a regular file")
    if obj.get("size", 0) > limit:
        raise ConfigError(f"{path}: larger than {limit} bytes")
    if obj.get("encoding") != "base64":
        raise ConfigError(f"{path}: unexpected encoding")
    raw = base64.b64decode(obj.get("content", ""))
    if len(raw) > limit:
        raise ConfigError(f"{path}: larger than {limit} bytes")
    try:
        return raw.decode("utf-8")
    except UnicodeDecodeError:
        raise ConfigError(f"{path}: not UTF-8 text")


def load(repo, outdir, op):
    meta = {"schema": 1, "repo": repo, "default_branch": "", "sha": "", "status": "", "errors": [], "warnings": [], "config": {}}
    mode = op.get("FACTORY_CONFIG_MODE", "observe")
    meta["mode"] = mode
    if mode not in ("observe", "enforce"):
        meta["status"] = "off"
        return meta, None
    if repo_listed(op_list(op, "FACTORY_CONFIG_IGNORE_REPOS"), repo):
        meta["status"] = "ignored"
        return meta, None
    try:
        info = gh_json(f"repos/{repo}")
        branch = (info or {}).get("default_branch") or ""
        if not branch:
            raise RuntimeError("no default branch")
        meta["default_branch"] = branch
        head = gh_json(f"repos/{repo}/commits/{urllib.parse.quote(branch, safe='')}")
        sha = (head or {}).get("sha", "")
        if not re.fullmatch(r"[0-9a-f]{40}", sha):
            raise RuntimeError("no commit of the default branch")
        meta["sha"] = sha
        meta["stacks"], truncated = detect_stacks(repo, sha)
        if truncated:
            meta["stacks_incomplete"] = True
        try:
            text = fetch_file(repo, CONFIG_PATH, sha, MAX_CONFIG_BYTES)
        except ConfigError as e:
            meta["status"], meta["errors"] = "invalid", [str(e)]
            return meta, None
        if text is None:
            meta["status"] = "absent"
            return meta, None
        try:
            data = parse_yaml(text)
        except ConfigError as e:
            meta["status"], meta["errors"] = "invalid", [str(e)]
            return meta, None
        cfg, res = normalize(data, op, repo)
        meta["schema_errors"] = schema_errors(data)
        script_text = None
        script = cfg.get("verify", {}).get("script")
        if script:
            try:
                script_text = fetch_file(repo, script, sha, MAX_SCRIPT_BYTES)
                if script_text is None:
                    raise ConfigError(f"{script}: not found")
            except ConfigError as e:
                res.err("verify.script", str(e))
                del cfg["verify"]["script"]
                if not cfg["verify"]:
                    del cfg["verify"]
                script_text = None
        meta["config"], meta["errors"], meta["warnings"] = cfg, res.errors, res.warnings
        meta["status"] = "partial" if res.errors else "ok"
        return meta, script_text
    except (RuntimeError, ValueError, OSError) as e:
        meta["status"], meta["errors"] = "error", [str(e)[:300]]
        return meta, None


# --- commands ---
def cmd_load(a):
    op = read_operator(a.operator or DEFAULT_OPERATOR_FILES)
    meta, script_text = load(a.repo, a.out, op)
    labels = None
    if a.labels:
        try:
            labels = read_labels(a.labels)
        except OSError:
            labels = []
    extra = None
    if a.number:
        info, extra = task_files(a.repo, a.number)
        meta["task"] = info
        print(f"task {info['key']}: Lease {info['lease']}, files {', '.join(info['files']) or '-'}", file=sys.stderr)
    digest = write_bundle(a.out, meta, script_text, labels, extra)
    line = f"{meta['sha'] or '-'}:{digest}:{meta['status']}"
    if a.result:
        with open(a.result, "w") as f:
            f.write(line)
    print(line)
    for e in meta["errors"][:5]:
        print(f"error: {e}", file=sys.stderr)
    for w in meta["warnings"][:5]:
        print(f"warning: {w}", file=sys.stderr)
    se = meta.get("schema_errors")
    print("schema: unavailable" if se is None and meta["status"] in ("ok", "partial") else
          f"schema: {len(se)} error(s)" if se else "schema: ok" if se == [] else "schema: -", file=sys.stderr)
    for e in (se or [])[:5]:
        print(f"schema error: {e}", file=sys.stderr)
    return 0


def cmd_file(a):
    """One task file of the bundle (size, size-scope, history.json, approved-plan.json), only when the digest of the bundle matches the
    load task's result (exit 3 otherwise). Nothing printed when the file is not there; the size file is checked again."""
    if a.name not in TASK_FILES:
        print("not a task file", file=sys.stderr)
        return 2
    try:
        files = read_bundle(a.dir)
        ok = digest_of(files) == (a.expect or "").split(":")[1]
    except (ConfigError, OSError, IndexError):
        ok = False
    if not ok:
        print("factory configuration bundle changed since it was loaded", file=sys.stderr)
        return 3
    text = files.get(a.name, b"").decode("utf-8", errors="replace")
    if a.name == "size":
        v, _, src = text.strip().partition(" ")
        text = f"{v} {src}\n" if v in SIZES and src in SIZE_SRC else ""
    elif a.name == "size-scope":
        text = "run\n" if text.strip() == "run" else ""
    sys.stdout.write(text)
    return 0


def cmd_validate(a):
    op = read_operator(a.operator or DEFAULT_OPERATOR_FILES)
    try:
        data = parse_yaml(read_bytes(a.file).decode("utf-8"))
    except (ConfigError, OSError, UnicodeDecodeError) as e:
        print(f"invalid: {e}")
        return 1
    cfg, res = normalize(data, op, a.repo or "")
    se = schema_errors(data)
    for e in se or []:
        print(f"schema error: {e}")
    for e in res.errors:
        print(f"error: {e}")
    for w in res.warnings:
        print(f"warning: {w}")
    print(json.dumps(cfg, indent=2, sort_keys=True, ensure_ascii=False))
    return 1 if res.errors or (se and a.schema_strict) else 0


def cmd_digest(a):
    print(bundle_digest(a.dir))
    return 0


def expect_ok(dirpath, expect):
    parts = (expect or "").split(":")
    try:
        return len(parts) == 3 and bundle_digest(dirpath) == parts[1]
    except (ConfigError, OSError):
        return False


def cmd_labels(a):
    """Labels from the bundle, only when its digest matches the load task's result (exit 3 otherwise)."""
    if not expect_ok(a.dir, a.expect):
        print("factory configuration bundle changed since it was loaded", file=sys.stderr)
        return 3
    p = os.path.join(a.dir, "labels")
    if os.path.isfile(p):
        sys.stdout.write("".join(f"{l}\n" for l in read_labels(p)))
    return 0


def cmd_get(a):
    op = read_operator(a.operator or DEFAULT_OPERATOR_FILES)
    if a.expect is not None:
        if not expect_ok(a.dir, a.expect):
            print("factory configuration bundle changed since it was loaded", file=sys.stderr)
            return 3
    try:
        meta = json.loads(read_bytes(os.path.join(a.dir, "config.json")).decode("utf-8"))
    except (OSError, ValueError):
        return 3
    if meta.get("status") not in ("ok", "partial"):
        print("null")
        return 0
    cfg, _ = normalize(meta.get("config") or {}, op, meta.get("repo", ""))
    if a.field == ".":
        print(json.dumps(cfg, sort_keys=True))
        return 0
    v = cfg
    for part in a.field.split("."):
        v = v.get(part) if isinstance(v, dict) else None
    print(json.dumps(v, sort_keys=True))
    return 0


def cmd_skills(a):
    """The packs of skills selected for a repository, as one line `mode=enforce packs=core python` (observe: logged by agent-home.sh,
    which installs them in mode enforce). Exit 3 when the bundle changed since it was loaded; a bundle that cannot be used
    gives core only."""
    op = read_operator(a.operator or DEFAULT_OPERATOR_FILES)
    cfg, stacks, incomplete = {}, [], False
    if a.expect is not None:
        if not expect_ok(a.dir, a.expect):
            print("factory configuration bundle changed since it was loaded", file=sys.stderr)
            return 3
        try:
            meta = json.loads(read_bytes(os.path.join(a.dir, "config.json")).decode("utf-8"))
            incomplete = bool(meta.get("stacks_incomplete"))
            if isinstance(meta.get("stacks"), list):
                stacks = [x for x in meta["stacks"] if isinstance(x, str) and PACK_NAME.match(x)]
            if meta.get("status") in ("ok", "partial"):
                cfg, _ = normalize(meta.get("config") or {}, op, a.repo)
        except (OSError, ValueError):
            cfg = {}
    mode = op.get("FACTORY_SKILLS_MODE", "observe")
    print(f"mode={mode if mode in ('observe', 'enforce') else 'observe'} packs=" + " ".join(select_skill_packs(cfg, op, a.repo, stacks)))
    if incomplete:
        print("stacks=incomplete")
    return 0


def read_bundle(dirpath):
    """-> {name: bytes} of the bundle, read once (a symlink or anything but a regular file is refused)."""
    files = {}
    for name in sorted(os.listdir(dirpath)):
        p = os.path.join(dirpath, name)
        if os.path.islink(p) or not os.path.isfile(p):
            raise ConfigError(f"{name}: not a regular file")
        files[name] = read_bytes(p)
    return files


def digest_of(files):
    h = hashlib.sha256()
    for name in sorted(files):
        h.update(name.encode() + b"\0" + hashlib.sha256(files[name]).hexdigest().encode() + b"\n")
    return h.hexdigest()


def cmd_export(a):
    """Everything a consumer uses, from one read of the bundle checked against the load task's result: mode (the
    operator's, never the bundle's), status, the configuration clamped again with the operator's limits, the verify
    script and the known CI failures. Exit 3 (nothing printed) when the bundle changed since it was loaded."""
    op = read_operator(a.operator or DEFAULT_OPERATOR_FILES)
    parts = (a.expect or "").split(":")
    try:
        files = read_bundle(a.dir)
        ok = len(parts) == 3 and digest_of(files) == parts[1]
        meta = json.loads(files.get("config.json", b"{}").decode("utf-8")) if ok else None
    except (ConfigError, OSError, ValueError):
        ok = False
    if not ok or not isinstance(meta, dict):
        print("factory configuration bundle changed since it was loaded", file=sys.stderr)
        return 3
    status = meta.get("status", "")
    out = {"mode": op.get("FACTORY_CONFIG_MODE", "observe"), "status": status, "sha": meta.get("sha", ""),
           "config": {}, "verify_script": None, "ci_known": ""}
    if status in ("ok", "partial"):
        cfg, _ = normalize(meta.get("config") or {}, op, meta.get("repo", ""))
        out["config"] = cfg
        if cfg.get("verify", {}).get("script") and "verify.sh" in files:
            out["verify_script"] = files["verify.sh"].decode("utf-8", errors="replace")
        kf = cfg.get("ci", {}).get("known_failures") or []
        out["ci_known"] = "".join(f"{e['pattern']}\t{e['reason']}\n" for e in kf)
    print(json.dumps(out, sort_keys=True, ensure_ascii=False))
    return 0


def glob_regex(pattern):
    """* ? within a path segment, ** over directories (case-insensitive, like the approve-gate's protected paths)."""
    out, i = "", 0
    while i < len(pattern):
        if pattern.startswith("**", i):
            out += ".*"; i += 2
        elif pattern[i] == "*":
            out += "[^/]*"; i += 1
        elif pattern[i] == "?":
            out += "[^/]"; i += 1
        else:
            out += re.escape(pattern[i]); i += 1
    return re.compile("^" + out + "$", re.I)


def protected_match(path, patterns):
    """-> the protected_paths entry that covers path, or None. 'dir/' is a prefix, a glob matches the whole path (or a
    directory it names), a plain path matches itself and everything under it."""
    low = path.lower()
    for p in patterns:
        pl = p.lower()
        if pl.endswith("/"):
            if low.startswith(pl):
                return p
        elif re.search(r"[*?]", pl):
            rx = glob_regex(pl)
            if rx.match(low) or any(rx.match(low[:i]) for i in range(len(low)) if low[i] == "/"):
                return p
        elif low == pl or low.startswith(pl + "/"):
            return p
    return None


def cmd_hold(a):
    """Why the repository's .factory/factory.yaml keeps auto-merge off for a pull request whose changed paths come on
    stdin (one per line): auto_merge false, or a path under its protected_paths. Mode enforce only. Exit 0 with the
    reasons, 1 = no reason (or not enforce), 3 = the bundle changed since it was loaded."""
    op = read_operator(a.operator or DEFAULT_OPERATOR_FILES)
    if op.get("FACTORY_CONFIG_MODE", "observe") != "enforce" and not getattr(a, "any_mode", False):
        return 1
    parts = (a.expect or "").split(":")
    try:
        files = read_bundle(a.dir)
        if len(parts) != 3 or digest_of(files) != parts[1]:
            raise ConfigError("digest")
        meta = json.loads(files.get("config.json", b"{}").decode("utf-8"))
    except (ConfigError, OSError, ValueError):
        print("factory configuration bundle changed since it was loaded", file=sys.stderr)
        return 3
    if meta.get("status") not in ("ok", "partial"):
        return 1
    cfg, _ = normalize(meta.get("config") or {}, op, meta.get("repo", ""))
    reasons = []
    if cfg.get("auto_merge") is False:
        reasons.append("auto_merge: false in .factory/factory.yaml")
    patterns = cfg.get("protected_paths") or []
    hits = []
    for line in sys.stdin.read().splitlines():
        path = line.strip()
        if path and (m := protected_match(path, patterns)):
            hits.append(f"{path} (protected_paths: {m})")
    reasons += [f"protected path {h}" for h in sorted(set(hits))[:20]]
    if not reasons:
        return 1
    print("\n".join(reasons))
    return 0


# --- dependency major bumps, read from a unified diff (gates: dependency_major) ---
SEMVER_MAJOR = re.compile(r"(?<![0-9A-Za-z.])v?(\d+)(?:\.\d+)*")


def _major(spec):
    """Major of a version spec like ^1.2.3, ~1.2, ==1.2.3, v2.0.0, >=1; None when no number is found."""
    m = SEMVER_MAJOR.search(spec or "")
    return int(m.group(1)) if m else None


PKG_META_KEYS = {"version", "name", "main", "module", "types", "license", "description", "node", "npm", "yarn", "pnpm",
                 "packagemanager", "homepage", "author", "type", "private"}


def dependency_majors(diff_text):
    """-> (majors, unknown): names of packages whose major version goes UP in the diff of package.json, requirements*.txt and
    go.mod, and the changed manifest files this parser cannot judge (anything else that looks like a manifest or lock file).
    Reads only the -/+ lines of the diff, never the repository."""
    majors, unknown = set(), set()
    cur, old, new = None, {}, {}

    def flush():
        for k in old.keys() & new.keys():
            a, b = _major(old[k]), _major(new[k])
            if a is not None and b is not None and b > a:
                majors.add(k)

    for line in diff_text.splitlines():
        if line.startswith("diff --git "):
            flush()
            old, new = {}, {}
            cur = line.rsplit(" b/", 1)[-1].lower() if " b/" in line else None
            base = (cur or "").rsplit("/", 1)[-1]
            if base in ("pyproject.toml", "cargo.toml", "cargo.lock", "poetry.lock", "pnpm-lock.yaml", "yarn.lock",
                        "package-lock.json", "go.sum", "gemfile.lock", "pom.xml", "build.gradle"):
                unknown.add(cur)
            continue
        if not cur or line.startswith(("+++", "---")) or line[:1] not in ("+", "-"):
            continue
        base, side, body = cur.rsplit("/", 1)[-1], (old if line[0] == "-" else new), line[1:].strip()
        if base == "package.json":
            m = re.match(r'^"(@?[A-Za-z0-9._/~-]+)"\s*:\s*"([^"]+)",?$', body)
            # the package's own "version", "engines" and similar are not dependencies: skip names that are metadata keys
            if m and m.group(1) not in PKG_META_KEYS:
                side[m.group(1)] = m.group(2)
        elif re.match(r"^requirements[A-Za-z0-9._-]*\.txt$", base):
            m = re.match(r"^([A-Za-z0-9._-]+)\s*(?:[=<>!~]=?|===)\s*([^\s;#,]+)", body)
            if m:
                side[m.group(1).lower()] = m.group(2)
        elif base == "go.mod":
            m = re.match(r"^(?:require\s+)?([A-Za-z0-9._~/-]+)\s+(v[0-9][^\s]*)", body)
            if m:
                mod = re.sub(r"/v[0-9]+$", "", m.group(1))
                vm = re.search(r"/v([0-9]+)$", m.group(1))
                # a module path /vN with N > 1 is the major in itself
                side[mod] = m.group(2) if not vm else "v" + vm.group(1) + ".0.0"
    flush()
    return sorted(majors), sorted(u for u in unknown if u)


def cmd_gates(a):
    """Ids of the gates of the repository's factory.yaml that fire for a change: the changed paths come on stdin (one per
    line), the unified diff in --diff (needed for dependency_major). Any mode (observe logs only). Exit 0 with ids (one per
    line), 1 = none, 3 = the bundle changed since it was loaded. Never decides anything by itself."""
    op = read_operator(a.operator or DEFAULT_OPERATOR_FILES)
    parts = (a.expect or "").split(":")
    try:
        files = read_bundle(a.dir)
        if len(parts) != 3 or digest_of(files) != parts[1]:
            raise ConfigError("digest")
        meta = json.loads(files.get("config.json", b"{}").decode("utf-8"))
    except (ConfigError, OSError, ValueError):
        print("factory configuration bundle changed since it was loaded", file=sys.stderr)
        return 3
    if meta.get("status") not in ("ok", "partial"):
        return 1
    cfg, _ = normalize(meta.get("config") or {}, op, meta.get("repo", ""))
    paths = [x.strip() for x in sys.stdin.read().splitlines() if x.strip()]
    diff_text = ""
    if getattr(a, "diff", None):
        try:
            diff_text = open(a.diff, errors="replace").read()
        except OSError:
            diff_text = ""
    dep, unknown = dependency_majors(diff_text)
    if unknown:  # not judged (lock files, pyproject.toml ...): said on stderr so enforce can be decided on real data
        print("gates: dependency_major cannot judge: " + ", ".join(unknown[:5]), file=sys.stderr)
    fired = []
    for g in cfg.get("gates") or []:
        w, hit = g.get("when") or {}, True
        if "paths" in w and not any(protected_match(x, w["paths"]) for x in paths):
            hit = False
        if w.get("dependency_major") and not dep:
            hit = False
        if hit:
            fired.append(g["id"])
    if not fired:
        return 1
    print("\n".join(fired))
    return 0


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("load")
    s.add_argument("--repo", required=True)
    s.add_argument("--out", required=True)
    s.add_argument("--result")
    s.add_argument("--operator", action="append")
    s.add_argument("--labels", help="file with the labels of the issue / PR, one per line (kept in the bundle)")
    s.add_argument("--number", help="the issue or pull request of the run: its task's size, history and plan are kept in the bundle")
    s = sub.add_parser("file")
    s.add_argument("dir")
    s.add_argument("name")
    s.add_argument("--expect", required=True)
    s = sub.add_parser("plan-approval")
    s.add_argument("--repo", required=True)
    s.add_argument("--number", required=True)
    s.add_argument("--run", required=True)
    s.add_argument("--sha7", required=True)
    s.add_argument("--wait", type=int, default=0)
    s.add_argument("--interval", type=int, default=5)
    s = sub.add_parser("validate")
    s.add_argument("file")
    s.add_argument("--repo")
    s.add_argument("--operator", action="append")
    s.add_argument("--schema-strict", action="store_true", help="exit 1 also on JSON Schema errors (CI)")
    s = sub.add_parser("digest")
    s.add_argument("dir")
    s = sub.add_parser("get")
    s.add_argument("dir")
    s.add_argument("field")
    s.add_argument("--expect")
    s.add_argument("--operator", action="append")
    s = sub.add_parser("skills")
    s.add_argument("--dir", default="/workspace/factory")
    s.add_argument("--repo", required=True)
    s.add_argument("--expect")
    s.add_argument("--operator", action="append")
    s = sub.add_parser("labels")
    s.add_argument("dir")
    s.add_argument("--expect", required=True)
    s = sub.add_parser("hold")
    s.add_argument("dir")
    s.add_argument("--expect", required=True)
    s.add_argument("--any-mode", action="store_true", help="also in mode observe (diff gate, which only logs)")
    s.add_argument("--operator", action="append")
    s = sub.add_parser("gates")
    s.add_argument("dir")
    s.add_argument("--expect", required=True)
    s.add_argument("--diff", help="unified diff of the change (for dependency_major)")
    s.add_argument("--operator", action="append")
    s = sub.add_parser("export")
    s.add_argument("dir")
    s.add_argument("--expect", required=True)
    s.add_argument("--operator", action="append")
    a = p.parse_args(argv)
    if a.cmd == "load" and not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", a.repo):
        p.error("--repo must be owner/repo")
    if a.cmd == "load" and a.number and not re.fullmatch(r"[0-9]{1,9}", a.number):
        a.number = None  # a run without an issue / pull request number: no task state
    if a.cmd == "plan-approval":
        if not (re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", a.repo) and re.fullmatch(r"[0-9]{1,9}", a.number)
                and re.fullmatch(r"[a-z0-9][a-z0-9.-]{0,62}", a.run) and re.fullmatch(r"[0-9a-f]{7}", a.sha7)):
            p.error("plan-approval: repo, number, run or sha7 malformed")
    return {"plan-approval": cmd_plan_approval, "load": cmd_load, "validate": cmd_validate, "digest": cmd_digest, "get": cmd_get, "labels": cmd_labels, "file": cmd_file, "export": cmd_export, "hold": cmd_hold, "gates": cmd_gates, "skills": cmd_skills}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
