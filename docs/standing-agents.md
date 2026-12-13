# Standing agents

A standing agent works without a person who typed `@ai` or set a label. It has two layers:

- a **detector**: a CronJob with plain code (no LLM), its own service account and the smallest rights it needs. It
  watches a source, decides whether there is something to do and, from the level `issue` up, creates or updates an issue
  with a marker and a key. It never edits code.
- the **executor**: the normal factory pipeline (triage, issue-agent, review) that works on the issue like on any other.

State is stored in GitHub and Kubernetes Leases. The design history document is not checked into this repository;
the implementation and operator configuration described below are the source of truth here.

## State of the implementation

- A0a: the skeleton (switch, key, config, heartbeat Lease, CronJob).
- A1 (`flaky`): `agents/standing/flaky_scan.py`. Reads the Actions runs of the repositories of `standing-config` (window 14 days,
  only runs with `run_attempt > 1`, only workflows on the operator's list). A job that failed in attempt N-1 on a test step and
  passed in attempt N is an event; the failing test is read from the log of the failed job (pytest, go test, vitest/jest).
  Without a test name there is no key and no issue. A finding needs at least 3 events from at least 2 commits.
  Counted: head repository = the repository itself, event push / pull_request / workflow_dispatch / merge_group / schedule, actor
  a user or the factory's App (a rerun of the shepherd counts). Never a fork.
- Level `observe` logs `observe: flaky: would create an issue ...` and writes nothing. Level `issue` creates the issue: label
  `standing:flaky` and `no-auto-dispatch`, marker `<!-- ai-factory:standing {...} -->`, a template body (names, counters, links; no
  text of a log). Dedup by the marker in the bot's own issues (also when someone removed the label); a closed `not_planned`
  issue silences the key for 30 days, a closed `completed` one for 7; at most `max_open` (3) open and `max_new_per_day` (2) new.
- The token is narrowed to the repositories of the config (actions read, issues write, metadata read). The script checks
  `/installation/repositories` and refuses to run with a wider token (`gh-app-token.sh` falls back to the full token when GitHub
  refuses the narrow one). Each repository of the config needs a `repo_id`.
- Budget of the App installation (one limit of 5000 points/hour for the whole factory): a pass starts only if `GET /rate_limit` shows
  at least 2000 points left (`STANDING_RATE_RESERVE`), makes at most 150 requests (`STANDING_MAX_REQUESTS`, 3% of an hour, once per
  6 hours), stops at once when the remaining points fall below the reserve or GitHub answers 429 or a secondary limit, and never
  retries. A stopped pass is not an error: the heartbeat counter `budget_stop` is 1.
- Decision rule: after 14 days in `observe`, with no key over the threshold, the level stays `observe`; the threshold is not lowered.
  This is rollout guidance for the operator, not an automatic mode transition.

## Switches and configuration

| Where | What |
|---|---|
| ConfigMap `standing-mode`, key `<agent>` | The framework accepts `off`, `observe`, `issue`, `triage`, `run`. A missing file or another value is `off`. Read on every pass, no restart. `observe` logs lines `observe: ...` and writes nothing to GitHub. The current `flaky` switch is `observe`; its repository config caps it at `issue`. The detector supports issue creation, while `triage` and `run` are not implemented. |
| ConfigMap `standing-config`, key `<agent>.json` | the repositories the operator allows and the settings per repository (`max_level`, list of workflows). Not taken from a repository file (operator-only configuration; see [factory configuration](factory-yaml.md)). |
| Lease `standing-heartbeat-<agent>` | annotations `ai-factory/last-tick`, `last-ok`, `mode`, `tick-seconds`, counters. Monitoring alerts when `last-ok` is older than two passes. |

## Rules that hold for every standing agent

- The detector does not call an LLM. At the levels `observe` and `issue` it starts no PipelineRun: its service account has
  rights to its heartbeat Lease only; its only Secret is the App key (env), used to mint the narrowed token.
- Text from outside (CI logs, pull request titles, release notes, host names) never goes into an issue. An issue holds a
  template, counters, names and links; the agent reads the data in its own step, marked as data.
- Only events of runs whose `head_repository` is the repository itself and whose `actor` has write (or is the App) count.
- Issues of an agent carry the label `standing:<agent>` and a marker; in repositories with an automation that dispatches
  issues (mesh-manager) also `no-auto-dispatch`.
- A pull request of a standing agent is never auto-merged by the agent itself.

Tests: `agents/tests/standing-test.sh` (switch, heartbeat, token, script), `agents/tests/flaky_scan_test.py` (events, threshold, dedup, levels).
