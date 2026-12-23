#!/usr/bin/env python3
"""Writes tekton/components/stateless-review/pipeline.yaml: pr-review-agent in one pod (stateless run, P1).

The scripts come from the sources of today's pipeline (pipeline-pr-review-agent.yaml, task-load-factory-config.yaml,
task-record-run.yaml), so there is one place to change them. Run after changing any of them; the test
agents/tests/stateless-review-test.sh fails when the committed file is stale. `--check` only compares.
"""
import copy
import pathlib
import sys

import yaml

ROOT = pathlib.Path(__file__).resolve().parent
OUT = ROOT / "components" / "stateless-review" / "pipeline.yaml"


def load(name):
    return yaml.safe_load((ROOT / name).read_text(encoding="utf-8"))


def sub(text, old, new):
    """Replace, and fail when the source no longer has what is expected."""
    if old not in text:
        raise SystemExit(f"gen-stateless-review: the source no longer contains {old!r}")
    return text.replace(old, new)


def env_of(step):
    return {e["name"]: e for e in step.setdefault("env", [])}


def set_env(step, name, value):
    e = env_of(step).get(name)
    if e is None:
        step["env"].append({"name": name, "value": value})
    else:
        e.clear()
        e.update(name=name, value=value)


def mounts(step, work_ro=False, trusted_ro=True, extra=()):
    kept = [m for m in step.get("volumeMounts", []) if m["name"] in ("config", "code-review-skill", "anthropic-wif-token")]
    work = {"name": "work", "mountPath": "/workspace"}
    trusted = {"name": "trusted", "mountPath": "/workspace/factory"}
    if work_ro:
        work["readOnly"] = True
    if trusted_ro:
        trusted["readOnly"] = True
    step["volumeMounts"] = kept + [work, *extra, trusted]


def safe_git(step):
    # The checkout directory is the mount point of a volume (owned by root): git of uid 1001 must accept it
    set_env(step, "GIT_CONFIG_COUNT", "1")
    set_env(step, "GIT_CONFIG_KEY_0", "safe.directory")
    set_env(step, "GIT_CONFIG_VALUE_0", "*")


def build():
    pipeline = load("pipeline-pr-review-agent.yaml")
    tasks = {t["name"]: t for t in pipeline["spec"]["tasks"]}
    finals = {t["name"]: t for t in pipeline["spec"]["finally"]}
    cfg_task = load("task-load-factory-config.yaml")
    rec_task = load("task-record-run.yaml")

    # --- load: factory configuration into the `trusted` volume ---
    step = copy.deepcopy(cfg_task["spec"]["steps"][0])
    script = sub(step["script"], '"$(results.factory-config.path)"', '"$(step.results.factory-config.path)"')
    script = sub(script, 'if [ "$(workspaces.skills.bound)" = "true" ]; then mkdir -p /skills/opencode || true; fi\n', "")
    # A mount point cannot be removed, only emptied
    step["script"] = sub(script, "rm -rf /workspace/factory; mkdir -p /workspace/factory", "rm -rf /workspace/factory/*")
    step["results"] = [{"name": "factory-config", "type": "string"}]
    set_env(step, "NUMBER", "$(params.pr-number)")
    step["computeResources"] = {"requests": {"cpu": "10m", "memory": "64Mi"}}
    mounts(step, trusted_ro=False)
    s_load = step

    # --- prepare ---
    step = copy.deepcopy(tasks["prepare"]["taskSpec"]["steps"][0])
    script = step["script"]
    for r in ("head-sha", "skip", "engine"):
        script = sub(script, f"$(results.{r}.path)", f"$(step.results.{r}.path)")
    step["script"] = script
    step["results"] = [{"name": r, "type": "string"} for r in ("head-sha", "skip", "engine")]
    step["computeResources"] = {"requests": {"cpu": "50m", "memory": "128Mi"}}
    mounts(step)
    safe_git(step)
    s_prepare = step

    # --- review: the agent. It sees the checkout and the factory configuration read-only ---
    step = copy.deepcopy(tasks["review"]["taskSpec"]["steps"][0])
    step["script"] = sub(step["script"], "$(results.engine.path)", "$(step.results.engine.path)")
    step["results"] = [{"name": "engine", "type": "string"}]
    step["onError"] = "continue"
    set_env(step, "REVIEW_SKIP", "$(steps.prepare.results.skip)")
    set_env(step, "AGENT_ENGINE_FIXED", "$(steps.prepare.results.engine)")
    set_env(step, "FACTORY_CONFIG", "$(steps.load.results.factory-config)")
    step["computeResources"]["requests"]["ephemeral-storage"] = "1Gi"
    step["computeResources"]["limits"]["ephemeral-storage"] = "4Gi"
    mounts(step, extra=[{"name": "work", "mountPath": "/workspace/repo", "subPath": "repo", "readOnly": True}])
    safe_git(step)
    s_review = step

    # --- publish: only after a review that ended well; the fix round is sent by a later task (no egress from this pod) ---
    step = copy.deepcopy(tasks["publish"]["taskSpec"]["steps"][0])
    guard = (
        "set -euo pipefail\n"
        "# Every step of the pod can write the results of the task: drop what the agent may have left\n"
        '# (an empty file, not a missing one: send-event reads the result in its when)\n'
        ': > "$(results.event.path)"; : > "$(results.observe.path)"; : > "$(results.review-result.path)"\n'
        'if [ "$(cat "$(steps.step-review.exitCode.path)")" != 0 ]; then echo "The review failed: nothing to publish"; exit 0; fi\n'
    )
    step["script"] = sub(step["script"], "set -euo pipefail\n", guard)
    step["onError"] = "continue"
    set_env(step, "REVIEW_HEAD_SHA", "$(steps.prepare.results.head-sha)")
    set_env(step, "REVIEW_SKIP", "$(steps.prepare.results.skip)")
    set_env(step, "REVIEW_ENGINE_LABEL", "$(steps.review.results.engine)")
    set_env(step, "FACTORY_CONFIG", "$(steps.load.results.factory-config)")
    step["env"] = [e for e in step["env"] if e["name"] != "FACTORY_WEBHOOK_SECRET"]
    set_env(step, "FACTORY_EVENT_OUTBOX", "$(results.event.path)")
    step["computeResources"] = {"requests": {"cpu": "50m", "memory": "128Mi"}}
    mounts(step)  # writable: out/net-error is the marker of a publish that could not reach GitHub (asf#752)
    s_publish = step

    # --- record: the steps of Task record-run, in the same pod ---
    # trim-workspace (new in record-run) only trims a work volume that lives on after the run: not needed on an emptyDir
    rec_steps = {x["name"]: x for x in rec_task["spec"]["steps"]}
    s_debug = copy.deepcopy(rec_steps["debug-upload"])
    s_record = copy.deepcopy(next(x for x in rec_task["spec"]["steps"] if x["name"] not in ("debug-upload", "trim-workspace")))
    s_record["name"] = "record-summary"
    # The script already reads $FACTORY_CONFIG (an env of the step, set below)
    script = s_record["script"]
    # The 4 KB of results are shared by the whole pod; the source caps the summary at 2100 B (escaped) already
    s_record["script"] = script
    set_env(s_record, "FACTORY_CONFIG", "$(steps.load.results.factory-config)")
    set_env(s_record, "AUTHOR", "$(params.comment-author)")
    set_env(s_record, "BOT_LOGIN", "klaudiuszai[bot]")
    mounts(s_record, work_ro=True)
    safe_git(s_record)
    set_env(s_debug, "RUN_UID", "$(params.run-uid)")
    s_debug["onError"] = "continue"
    mounts(s_debug, work_ro=True)

    s_verdict = {
        "name": "verdict",
        "image": "ghcr.io/majowka/factory-agent:latest",
        "computeResources": {"requests": {"cpu": "10m", "memory": "16Mi"}},
        "script": (
            "#!/usr/bin/env bash\n"
            "# The task fails when the review or the publication failed (both continue, so that the run is recorded)\n"
            'r="$(cat "$(steps.step-review.exitCode.path)")"; p="$(cat "$(steps.step-publish.exitCode.path)")"\n'
            'echo "review exit ${r}, publish exit ${p}"\n'
            '[ "$r" = 0 ] || exit "$r"; [ "$p" = 0 ] || exit "$p"\n'
        ),
    }

    names = ["repo-url", "repo-full-name", "pr-number", "comment-id", "comment-author", "comment-body", "mode",
             "review-engine", "implement-engine"]
    review_task = {
        "name": "review",  # the NetworkPolicy of the agent selects this task name: it now covers the whole pod
        "runAfter": ["authorize"],
        "params": [{"name": n, "value": f"$(params.{n})"} for n in names]
        + [{"name": "run-uid", "value": "$(context.pipelineRun.uid)"}],
        "taskSpec": {
            "params": [{"name": n, "type": "string"} for n in names + ["run-uid"]],
            "results": [
                next(r for r in tasks["publish"]["taskSpec"]["results"] if r["name"] == "observe"),
                next(r for r in tasks["publish"]["taskSpec"]["results"] if r["name"] == "review-result"),
                next(r for r in rec_task["spec"]["results"] if r["name"] == "summary"),
                {"name": "event", "description": "Mode auto: the fix round to start ({id, url, title, base, round, max}), sent by send-event"},
            ],
            "volumes": [
                {
                    "name": "config",
                    "projected": {
                        "sources": [
                            {"configMap": {"name": n}}
                            for n in (
                                "agent-config",
                                "agent-config-runtime",
                                "agent-config-ops",
                                "agent-config-guards",
                                "agent-config-review",
                                "agent-config-verify",
                                "agent-config-repo-mesh-manager",
                            )
                        ]
                    },
                },
                {"name": "code-review-skill", "configMap": {"name": "code-review-skill"}},
                {
                    "name": "anthropic-wif-token",
                    "projected": {
                        "sources": [{
                            "serviceAccountToken": {
                                "path": "token",
                                "audience": "https://api.anthropic.com",
                                "expirationSeconds": 600,
                            }
                        }]
                    },
                },
                {"name": "work", "emptyDir": {"sizeLimit": "3Gi"}},
                # Writable only in `load`: the agent and the code of the pull request cannot change the factory configuration
                {"name": "trusted", "emptyDir": {"sizeLimit": "64Mi"}},
            ],
            "steps": [s_load, s_prepare, s_review, s_publish, s_record, s_debug, s_verdict],
        },
    }

    report = copy.deepcopy(finals["report-failure"])
    report.pop("workspaces")

    send = {
        "name": "send-event",
        # Only after a task that succeeded (publish ran and cleared what the agent may have written), only in mode auto
        "when": [
            {"input": "$(tasks.review.status)", "operator": "in", "values": ["Succeeded"]},
            {"input": "$(params.mode)", "operator": "in", "values": ["auto"]},
            {"input": "$(tasks.review.results.event)", "operator": "notin", "values": [""]},
        ],
        "params": [
            {"name": "event", "value": "$(tasks.review.results.event)"},
            {"name": "repo-full-name", "value": "$(params.repo-full-name)"},
            {"name": "pr-number", "value": "$(params.pr-number)"},
        ],
        "taskSpec": {
            "params": [{"name": n, "type": "string"} for n in ("event", "repo-full-name", "pr-number")],
            "volumes": [{
                "name": "config",
                "projected": {
                    "sources": [
                        {"configMap": {"name": "agent-config"}},
                        {"configMap": {"name": "agent-config-ops"}},
                        {"configMap": {"name": "agent-config-review"}},
                    ]
                },
            }],
            "steps": [{
                "name": "send",
                "image": "ghcr.io/majowka/factory-agent:latest",
                "volumeMounts": [{"name": "config", "mountPath": "/config", "readOnly": True}],
                "computeResources": {"requests": {"cpu": "10m", "memory": "32Mi"}},
                "env": [
                    {"name": n, "valueFrom": {"secretKeyRef": {"name": "github-app", "key": k}}}
                    for n, k in (("GITHUB_APP_ID", "app-id"), ("GITHUB_APP_INSTALLATION_ID", "installation-id"),
                                 ("GITHUB_APP_PRIVATE_KEY", "private-key.pem"))
                ] + [
                    {"name": "FACTORY_WEBHOOK_SECRET", "valueFrom": {"secretKeyRef": {"name": "github-webhook-secret", "key": "secret", "optional": True}}},
                    {"name": "EVENT", "value": "$(params.event)"},
                    {"name": "REPO_FULL_NAME", "value": "$(params.repo-full-name)"},
                    {"name": "PR_NUMBER", "value": "$(params.pr-number)"},
                    {"name": "HOME", "value": "/tmp"},
                ],
                "script": (
                    "#!/usr/bin/env bash\n"
                    "set -uo pipefail\n"
                    ". /config/factory-event.sh\n"
                    'if [ "$(jq -r \'.kind // ""\' <<<"$EVENT")" = after-free ]; then\n'
                    '  factory_send_after_free "$EVENT" && exit 0\n'
                    '  GH_TOKEN="$(bash /config/gh-app-token.sh)" && export GH_TOKEN && gh pr comment "$PR_NUMBER" --repo "$REPO_FULL_NAME" \\\n'
                    '    --body "The review by a paid engine could not be queued behind the review by the free model. Comment \\`@ai review\\` after the limits reset." >/dev/null\n'
                    '  gh api -X POST "repos/${REPO_FULL_NAME}/issues/${PR_NUMBER}/labels" -f "labels[]=ai:needs-human" >/dev/null 2>&1 || true\n'
                    '  exit 0\n'
                    'fi\n'
                    'factory_send_review_fix "$EVENT" && exit 0\n'
                    'GH_TOKEN="$(bash /config/gh-app-token.sh)" && export GH_TOKEN && gh pr comment "$PR_NUMBER" --repo "$REPO_FULL_NAME" \\\n'
                    '  --body "The automatic fix round for the independent review could not be started. Comment \\`@ai\\` with what to fix, or fix it by hand." >/dev/null\n'
                    "exit 0\n"
                ),
            }],
        },
    }

    return {
        "apiVersion": pipeline["apiVersion"],
        "kind": "Pipeline",
        "metadata": {"name": "pr-review-agent", "namespace": pipeline["metadata"]["namespace"]},
        "spec": {
            "description": pipeline["spec"]["description"],
            "params": pipeline["spec"]["params"],
            "workspaces": [],  # runs that still bind `work` (triggers, resumes) are accepted and the claim stays unused
            "tasks": [tasks["authorize"], review_task],
            "finally": [report, send],
        },
    }


class Dumper(yaml.SafeDumper):
    def ignore_aliases(self, data):
        return True


Dumper.add_representer(str, lambda d, s: d.represent_scalar("tag:yaml.org,2002:str", s, style="|" if "\n" in s else None))


def main():
    text = ("# Generated by tekton/gen-stateless-review.py: do not edit. pr-review-agent in one pod (stateless run, P1).\n"
            + yaml.dump(build(), Dumper=Dumper, sort_keys=False, width=100000, allow_unicode=True))
    if "--check" in sys.argv:
        if not OUT.exists() or OUT.read_text(encoding="utf-8").replace("\r\n", "\n") != text:
            raise SystemExit("tekton/components/stateless-review/pipeline.yaml is stale: run tekton/gen-stateless-review.py")
        return
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(text, encoding="utf-8", newline="\n")
    print(f"wrote {OUT}")


if __name__ == "__main__":
    main()
