# Standing agents

A standing agent works without a person who typed `@ai` or set a label. It has two layers:

- a **detector**: a CronJob with plain code (no LLM), its own service account and the smallest rights it needs. It
  watches a source, decides whether there is something to do and, from the level `issue` up, creates or updates an issue
  with a marker and a key. It never edits code.
- the **executor**: the normal factory pipeline (triage, issue-agent, review) that works on the issue like on any other.

Nothing is stored outside GitHub and the Leases. The design and its reviews:
`standing-agents-design-v3.md` (project files, `ai-factory/`).

## State of the implementation

Step A0a (this directory): the skeleton. `agents/standing/standing-lib.sh` (switch, key, config, heartbeat Lease),
`agents/standing/standing-flaky.sh` (reads the switch and the config, logs what it would watch, writes the heartbeat),
`tekton/cronjob-standing-flaky.yaml` (every 6 hours). It makes no GitHub call, has no Secret and creates no run. The
detector that reads Actions follows in step A1.

## Switches and configuration

| Where | What |
|---|---|
| ConfigMap `standing-mode`, key `<agent>` | `off`, `observe`, `issue`, `triage`, `run`. A missing file or another value is `off`. Read on every pass, no restart. `observe` logs lines `observe: ...` and writes nothing to GitHub. Raise a level only after at least 3 clean passes, as a decision of the operator. |
| ConfigMap `standing-config`, key `<agent>.json` | the repositories the operator allows and the settings per repository (`max_level`, list of workflows). Not taken from a file of the repository (class O of `factory-yaml.md`). |
| Lease `standing-heartbeat-<agent>` | annotations `ai-factory/last-tick`, `last-ok`, `mode`, `tick-seconds`, counters. Monitoring alerts when `last-ok` is older than two passes. |

## Rules that hold for every standing agent

- The detector does not call an LLM. At the levels `observe` and `issue` it starts no PipelineRun: its service account has
  rights to its heartbeat Lease only.
- Text from outside (CI logs, pull request titles, release notes, host names) never goes into an issue. An issue holds a
  template, counters, names and links; the agent reads the data in its own step, marked as data.
- Only events of runs whose `head_repository` is the repository itself and whose `actor` has write (or is the App) count.
- Issues of an agent carry the label `standing:<agent>` and a marker; in repositories with an automation that dispatches
  issues (mesh-manager) also `no-auto-dispatch`.
- A pull request of a standing agent is never auto-merged by the agent itself.

Test: `agents/tests/standing-test.sh`.
