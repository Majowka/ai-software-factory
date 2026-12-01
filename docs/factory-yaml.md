# `.factory/factory.yaml`: factory configuration in the repository

A repository describes how the factory should work on it in `.factory/factory.yaml`: how to build and test it, which
CI failures are known, which paths are sensitive, how strict the review is, which engines do which task. What is the
factory's own security and cost policy stays with the operator (`factory-config.env`, `review.env`, `routing.env` in
the ConfigMap `agent-config`, pinned in gitops).

**State:** the loader (`agents/factory-config/factory_config.py`, in the image as `/opt/factory/factory_config.py`) and
the schema are in place, and a pull request that changes `.factory/` never gets auto-merge (README 6.14). The task
`load-factory-config` loads the file in `observe` mode (logged, nothing used yet), and the processes an agent leaves
behind are killed after each engine call (a condition of `enforce`). With `FACTORY_CONFIG_MODE=enforce` the sections
`verify` and `ci` are used (verify step, `ci-failures.sh`); the other sections follow (protected paths and auto-merge,
engines and review, then settings outside a run).

## Trust

- The file is read **only from the repository's default branch**, at the commit that branch points to when the run
  starts, through the GitHub API. Never from a checkout, a pull request branch or the base branch of a pull request. A
  pull request that changes `.factory/` changes nothing until a person merges it, and the factory never auto-merges it.
- Three classes of fields:
  - **R** the repository decides, within allowlists of the operator (verify command, known CI failures, engines);
  - **S** the repository can only make things stricter: the value is the stricter of the operator's and the file's
    (protected paths are added, `auto_merge: false`, blocking severities are a union, numbers are capped);
  - **O** only the operator: not in the schema. A key such as `approve`, `auto_review`, `slots`, `secrets` in the file is
    reported and ignored. No value in the file gives the factory more rights, less control or more cost than the
    operator's settings.
- The loaded bundle (`config.json`, `verify.sh`, `ci-known.txt`) is written by its own task, before any agent runs, and
  its sha256 goes on as a Tekton result. Every consumer checks it with the loader commands that take `--expect` (`get`,
  `export`, `hold`, `labels`; see [Loader commands](#loader-commands)) and clamps the values again with the operator's
  limits, so a bundle changed in the workspace cannot go past them.

## Errors

| Case | Result |
|---|---|
| no file (404) | `absent`: everything as before |
| GitHub API error | `error`: operator defaults, no auto-merge in that run |
| not YAML, `version` not 1, larger than 64 KB, YAML aliases or anchors, duplicate keys, non-standard tags | `invalid`: the whole file is ignored |
| a field of the wrong type, out of range, not allowed | `partial`: that field is dropped (numbers above a limit are capped) |
| unknown key, operator-only key | warning, ignored |
| `verify.script` missing, not a regular file (symlink, submodule), larger than 256 KB | `partial`: no repository script |

Check a file before merging it:

```bash
python3 agents/factory-config/factory_config.py validate .factory/factory.yaml --operator /dev/null
```

(`--operator /dev/null` uses the built-in operator defaults; pass the real `factory-config.env`, `review.env` and
`routing.env` to check against the deployed limits.) Exit 1 on errors; it prints the values the factory would use.

## Loader commands

`R` is the result of the `load-factory-config` task, `sha:digest:status`.

- `load --repo O/R --out DIR [--result F] [--operator F] [--labels F]` — reads the file from the repository's default
  branch, writes the bundle to `DIR` and prints `sha:digest:status`.
- `validate FILE [--repo O/R] [--operator F]` — checks a file without loading it, prints the values the factory would
  use and exits 1 on errors.
- `digest DIR` — prints the sha256 of the bundle.
- `get DIR FIELD [--expect R] [--operator F]` — prints one field of the configuration clamped again with the operator's
  limits (`null` unless the status is `ok` or `partial`); exits 3 when the bundle changed since it was loaded.
- `labels DIR --expect R` — prints the issue / PR labels kept in the bundle; exits 3 when the bundle changed since it
  was loaded.
- `export DIR --expect R [--operator F]` — reads the bundle once and prints JSON with the mode (the operator's, never
  the bundle's), status, sha, the configuration clamped again, the verify script and the known CI failures; exits 3 and
  prints nothing when the bundle changed since it was loaded.
- `hold DIR --expect R [--operator F]` — reads the changed paths on stdin (one per line) and prints why auto-merge stays
  off (`auto_merge: false` or a protected path); enforce mode only, exits 0 with reasons, 1 with no reason or when not
  enforce, and 3 when the bundle changed since it was loaded.

## Schema (version 1)

```yaml
version: 1                       # required

verify:
  script: .factory/verify.sh     # R: one file under .factory/, run with bash in the repository root; exit 0 = green
  # command: "make test"         # R: one line, at most 1 KB; script and command exclude each other
  build_timeout_minutes: 30      # S: 1 .. FACTORY_MAX_BUILD_MINUTES; still cut to the time the verify step has left
  max_fix_attempts: 3            # S: 0 .. FACTORY_MAX_FIX_ATTEMPTS; a build that stays red always gives a draft PR
  self_review_fix_rounds: 1      # S: 0 .. FACTORY_MAX_SELF_REVIEW_FIX_ROUNDS; the final self-review always runs
  regression_test: auto          # S: auto | always (also for issues that are not bugs); it cannot be turned off
  env:                           # R: only for the build subprocess, never for the verify step or the agent
    REPO_SHARDS: "4"             #    names REPO_<NAME> or VERIFY_GATES, at most 20, values one line <= 1 KB
  services: [postgres]           # informational in v1 (FACTORY_VERIFY_SERVICES): it neither grants nor removes access

ci:
  known_failures:                # R: failures of the repository's own CI; the CI fix tells the agent not to change code for them
    - pattern: 'mosquitto-ci.*(manifest unknown|not found)'   # extended regex, <= 512 bytes, at most 50 entries
      reason: "The mosquitto-ci image tag of this PR was never pushed."
  wait_seconds: 0                # R: 0 .. FACTORY_MAX_CI_WAIT_SECONDS; lengthens the wait for running checks, never shortens it

protected_paths:                 # S: added to the fixed list of the approve-gate; prefixes or globs (* ? **)
  - deploy/

auto_merge: false                # S: false turns auto-merge of factory pull requests off; true changes nothing

review:
  blocking: [blocker, major]     # S: union with AUTO_REVIEW_BLOCKING
  fix_rounds: 1                  # S: 0 .. AUTO_REVIEW_FIX_ROUNDS
  advice: true                   # S: true turns the advice mode on; false does not turn it off
  focus: |                       # R: added to the review prompt, at most 2 KB
    Check Alembic migrations and the API contract.

engines:                         # R; labels engine:* on the issue / PR and AGENT_ENGINE_FIXED still win
  default: opencode              # opencode | claude
  tasks: { plan: claude, implement_bug: claude }   # plan, implement, implement_bug, fix, ci_fix, review, triage, requirements
  models:                        # only from FACTORY_ALLOWED_MODELS_<ENGINE>[_<TASK>]
    claude: { default: sonnet, plan: opus }
  variants:                      # only from FACTORY_ALLOWED_VARIANTS_OPENCODE
    opencode: { plan: high }

triage:
  split_size: L                  # R: M | L, the size from which triage labels the issue `requirements`

# Read outside a run (later step):
issues:
  auto_run_new: false            # S: works only for repositories in FACTORY_AUTO_RUN_REPOS
requirements:
  enabled: false                 # S: the requirements scan still needs the operator's list of repositories
  max_open: 2                    # S: 1 .. FACTORY_MAX_REQUIREMENTS_OPEN
budgets:
  opus_plans_per_task: 3         # S: 0 .. FACTORY_MAX_OPUS_PLANS
  claude_seconds_per_task: 7200  # S: 0 .. FACTORY_MAX_CLAUDE_SECONDS
```

A missing field keeps the operator's value. `version: 1` alone is a valid file that changes nothing.

## Order of precedence

1. A parameter of the run (`verify-command`): the operator's emergency override.
2. Labels on the issue / pull request (`engine:*`, `engine-<task>:*`).
3. Operator limits and operator-only settings.
4. `.factory/factory.yaml` from the default branch.
5. Older per-repository keys in `agent-config` (`verify--<owner>--<repo>.sh`, `ci-known--<owner>--<repo>.txt`), kept
   while repositories move to the file; when both exist the file wins and the run says so. `FACTORY_CONFIG_IGNORE_SECTIONS`
   switches single sections of a file off.
6. Global defaults (`mvn -B -ntp verify` when there is a `pom.xml`, `routing.env`).

## Contract of the verify script

The factory reads the script once, before the first fix attempt, and runs it from memory (not from the working tree),
with bash, in the repository root. It may call the repository's own tools; the logic of its gates must be in this one
file, because other files of the working tree are under the agent's control like any test.

- Input: `REPO_FULL_NAME`, `HOME` (the workspace), `VERIFY_GATES` (`all` or a list of gate names), the variables of
  `verify.env`. `VERIFY_OUT` (`/workspace/out`) is where results go.
- Output: exit 0 green, 1 red, 3 green with a warning caused by the repository, not by the change. `$VERIFY_OUT/ci-gates.md`
  (a Markdown table of the gates) is read by the self-review and the pull request description. File descriptor 3 is the
  step's own output (progress lines that should not go to the build log).
- Caches: `$HOME/.cache/verify-gates` (gate logs), `$HOME/.cache/verify-venv/<repo>` (a Python venv the regression check
  reuses).

- Processes: nothing the agent, the build or the regression check starts outlives its phase. Every engine call runs in
  a session of its own (`setsid`); when it returns, that session and every process of the step's container that is not
  a descendant of the step itself are killed (`proc-sweep.sh` in `agent-config`, `agents/tests/proc-sweep-test.sh`). The
  verify step does the same after each build and regression check and when it ends. A gate that needs a server starts
  and stops it within the script.

A change of any of these is a change of the contract and comes with a test in `agents/tests`.
