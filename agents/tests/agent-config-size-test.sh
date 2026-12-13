#!/usr/bin/env bash
# Regression test for issue #287:
# - Every ConfigMap rendered by `kubectl kustomize agents` fits within Kubernetes's 262,144 B (256 KiB)
#   `kubectl.kubernetes.io/last-applied-configuration` annotation limit.
# - `agents`, `deploy/k3s`, and `deploy/openshift` render cleanly with Kustomize, generating `agent-config`
#   (operator `.env` keys) and the split `agent-config-*` ConfigMaps via `configMapGenerator` with
#   `disableNameSuffixHash: true`.
# - Every file in `agents/agent-config/` is mapped to exactly one ConfigMap with no duplicate keys.
# - Every `/config/<key>` referenced by Tekton manifests is provided by its `/config` volume, with no
#   missing ConfigMaps or colliding keys across projected volume sources.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
python3 -c 'import yaml' 2>/dev/null || { echo "FAIL: python3 yaml missing"; exit 1; }
command -v kubectl >/dev/null 2>&1 || { echo "FAIL: kubectl missing"; exit 1; }

python3 - "$repo_root" <<'PY'
import glob
import json
import os
import re
import subprocess
import sys
import yaml

root = sys.argv[1]
LIMIT = 262144  # 256 KiB Kubernetes last-applied-configuration annotation limit
fails = 0


def check(name, cond, detail=""):
    global fails
    if cond:
        print(f"ok   {name}")
    else:
        msg = f"FAIL {name}"
        if detail:
            msg += f": {detail}"
        print(msg)
        fails += 1


def kustomize_docs(rel_dir):
    path = os.path.join(root, rel_dir)
    r = subprocess.run(["kubectl", "kustomize", path], capture_output=True, text=True)
    if r.returncode != 0:
        check(f"kubectl kustomize {rel_dir}", False, r.stderr.strip())
        return None
    docs = [d for d in yaml.safe_load_all(r.stdout) if d]
    check(f"kubectl kustomize {rel_dir}", True)
    return docs


# 1. Render agents, deploy/k3s, and deploy/openshift
agents_docs = kustomize_docs("agents")
k3s_docs = kustomize_docs("deploy/k3s")
openshift_docs = kustomize_docs("deploy/openshift")

if agents_docs is None:
    print(f"{fails} failure(s)")
    sys.exit(1)

# 2. Every rendered ConfigMap in agents must be <= 262,144 B in compact JSON
rendered_cms = {}
for doc in agents_docs:
    if doc.get("kind") != "ConfigMap":
        continue
    name = doc.get("metadata", {}).get("name", "<unnamed>")
    rendered_cms[name] = doc
    compact = json.dumps(doc, separators=(",", ":"), sort_keys=True).encode("utf-8")
    size = len(compact)
    check(
        f"ConfigMap/{name} compact JSON <= {LIMIT} B ({size} B)",
        size <= LIMIT,
        f"{size} B exceeds {LIMIT} B by {size - LIMIT} B",
    )

# 3. agents/agent-config/kustomization.yaml uses configMapGenerator with disableNameSuffixHash: true
ac_dir = os.path.join(root, "agents", "agent-config")
ac_kust_path = os.path.join(ac_dir, "kustomization.yaml")
if not os.path.isfile(ac_kust_path):
    check("agents/agent-config/kustomization.yaml exists", False, "file missing")
else:
    ac_kust = yaml.safe_load(open(ac_kust_path, encoding="utf-8")) or {}
    disable_hash = (ac_kust.get("generatorOptions") or {}).get("disableNameSuffixHash") is True
    check("agents/agent-config/kustomization.yaml sets disableNameSuffixHash: true", disable_hash)

    generators = ac_kust.get("configMapGenerator") or []
    check("agents/agent-config/kustomization.yaml defines configMapGenerator entries", len(generators) >= 2)

    # 4. Every file in agents/agent-config/ mapped to exactly one ConfigMap, no duplicate keys
    disk_files = sorted(
        f
        for f in os.listdir(ac_dir)
        if os.path.isfile(os.path.join(ac_dir, f)) and f != "kustomization.yaml"
    )
    file_to_cms = {}
    key_to_cms = {}
    gen_names = []
    for gen in generators:
        cm_name = gen.get("name", "")
        gen_names.append(cm_name)
        check(
            f"generated ConfigMap/{cm_name} is present without hash suffix",
            cm_name in rendered_cms,
            f"not found in rendered ConfigMaps",
        )
        for entry in gen.get("files") or []:
            if "=" in entry:
                key, rel = entry.split("=", 1)
            else:
                rel = entry
                key = os.path.basename(entry)
            file_to_cms.setdefault(rel, []).append(cm_name)
            key_to_cms.setdefault(key, []).append(cm_name)

    check("ConfigMap/agent-config is generated for operator .env keys", "agent-config" in gen_names)
    if "agent-config" in rendered_cms:
        ac_keys = set((rendered_cms["agent-config"].get("data") or {}).keys())
        env_keys = {"routing.env", "review.env", "skills.env", "factory-config.env", "telemetry.env"}
        check(
            "ConfigMap/agent-config contains operator .env keys",
            env_keys.issubset(ac_keys),
            f"missing {sorted(env_keys - ac_keys)}",
        )

    unmapped = [f for f in disk_files if f not in file_to_cms]
    multi_mapped = {f: cms for f, cms in file_to_cms.items() if len(cms) != 1}
    missing_on_disk = [f for f in file_to_cms if not os.path.isfile(os.path.join(ac_dir, f))]
    dup_keys = {k: cms for k, cms in key_to_cms.items() if len(cms) > 1}

    check("every file in agents/agent-config/ is mapped to a ConfigMap", not unmapped, f"unmapped: {unmapped}")
    check("no file in agents/agent-config/ is mapped more than once", not multi_mapped, f"duplicates: {multi_mapped}")
    check("every file referenced in kustomization.yaml exists on disk", not missing_on_disk, f"missing: {missing_on_disk}")
    check("no duplicate keys across agent-config* ConfigMaps", not dup_keys, f"collisions: {dup_keys}")

    # Verify rendered data matches files on disk
    content_mismatches = []
    for gen in generators:
        cm_name = gen.get("name", "")
        if cm_name not in rendered_cms:
            continue
        cm_data = rendered_cms[cm_name].get("data") or {}
        for entry in gen.get("files") or []:
            key, rel = entry.split("=", 1) if "=" in entry else (os.path.basename(entry), entry)
            disk_path = os.path.join(ac_dir, rel)
            if os.path.isfile(disk_path):
                disk_text = open(disk_path, encoding="utf-8").read()
                if cm_data.get(key) != disk_text:
                    content_mismatches.append(f"{cm_name}/{key}")
    check("rendered ConfigMap data matches files in agents/agent-config/", not content_mismatches, f"mismatches: {content_mismatches}")

# 5. Every Tekton manifest mounting /config provides every /config/<key> it references with no collisions
CONFIG_REF_RE = re.compile(r"(?:^|[^A-Za-z0-9_./-])(/config/([A-Za-z0-9._-]+))(?![$*])")


def collect_strings(obj, out):
    if isinstance(obj, str):
        out.append(obj)
    elif isinstance(obj, dict):
        for v in obj.values():
            collect_strings(v, out)
    elif isinstance(obj, list):
        for x in obj:
            collect_strings(x, out)


def extract_config_refs(obj):
    strings = []
    collect_strings(obj, strings)
    refs = set()
    for s in strings:
        for m in CONFIG_REF_RE.finditer(s):
            key = m.group(2)
            # Skip dynamic shell prefixes like /config/verify--$(...)
            end_pos = m.end(2)
            if end_pos < len(s) and s[end_pos] in "$*(":
                continue
            if "." in key:
                refs.add(key)
    return sorted(refs)


def resolve_volume_keys(vol, where):
    """Return (available_keys_set, ok) for a volume mounted at /config."""
    cm_names = []
    if "configMap" in vol:
        cm_names.append(vol["configMap"]["name"])
    elif "projected" in vol:
        for src in vol["projected"].get("sources") or []:
            if "configMap" in src:
                cm_names.append(src["configMap"]["name"])
    else:
        return set(), True

    seen = {}
    collisions = {}
    missing_cms = []
    for name in cm_names:
        if name not in rendered_cms:
            missing_cms.append(name)
            continue
        for k in (rendered_cms[name].get("data") or {}).keys():
            if k in seen:
                collisions.setdefault(k, [seen[k]]).append(name)
            else:
                seen[k] = name

    if missing_cms:
        check(f"{where}: /config volume ConfigMaps exist", False, f"missing {missing_cms}")
    if collisions:
        check(f"{where}: /config volume has no colliding keys", False, f"collisions {collisions}")
    return set(seen.keys()), (not missing_cms and not collisions)


def iter_pod_specs(doc, rel_path):
    """Yield (label, spec_dict_with_volumes_and_containers) for every pod/task spec."""
    kind = doc.get("kind", "")
    spec = doc.get("spec") or {}
    if kind == "Pipeline":
        for section in ("tasks", "finally"):
            for t in spec.get(section) or []:
                ts = t.get("taskSpec")
                if isinstance(ts, dict):
                    yield f"{rel_path}:{section}.{t.get('name', '?')}", ts
    elif kind == "Task":
        yield f"{rel_path}:Task", spec
    elif kind == "Deployment":
        pod_spec = ((spec.get("template") or {}).get("spec")) or {}
        yield f"{rel_path}:Deployment", pod_spec
    elif kind == "CronJob":
        pod_spec = ((((spec.get("jobTemplate") or {}).get("spec") or {}).get("template") or {}).get("spec")) or {}
        yield f"{rel_path}:CronJob", pod_spec


checked_mounts = 0
for f in sorted(glob.glob(os.path.join(root, "tekton", "**", "*.yaml"), recursive=True)):
    rel = os.path.relpath(f, root)
    for doc in yaml.safe_load_all(open(f, encoding="utf-8")):
        if not isinstance(doc, dict):
            continue
        for label, pspec in iter_pod_specs(doc, rel):
            vols = {v["name"]: v for v in (pspec.get("volumes") or []) if isinstance(v, dict) and "name" in v}
            containers = (
                (pspec.get("steps") or [])
                + (pspec.get("containers") or [])
                + (pspec.get("initContainers") or [])
            )
            config_vol_names = set()
            for c in containers:
                for m in c.get("volumeMounts") or []:
                    if m.get("mountPath") == "/config":
                        config_vol_names.add(m["name"])
            if not config_vol_names:
                continue
            checked_mounts += 1
            avail = set()
            for vname in sorted(config_vol_names):
                if vname not in vols:
                    check(f"{label}: volume {vname} defined", False, "volumeMount has no matching volume")
                    continue
                keys, _ = resolve_volume_keys(vols[vname], f"{label}[{vname}]")
                avail |= keys
            refs = extract_config_refs(pspec)
            missing = [r for r in refs if r not in avail]
            check(
                f"{label}: all {len(refs)} /config/<key> ref(s) provided by /config volume",
                not missing,
                f"missing keys: {missing}",
            )

check("verified /config mounts across Tekton manifests", checked_mounts >= 25, f"only found {checked_mounts}")

print(f"{fails} failure(s)")
sys.exit(1 if fails else 0)
PY
