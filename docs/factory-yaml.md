# `.factory/factory.yaml`: factory configuration in the repository

A repository describes selected behavior in `.factory/factory.yaml`: how to build and test it, which CI failures are
known, which paths are sensitive, how strict review should be, and which supported engine handles a task. The factory's
security and cost policy stays with the operator (`factory-config.env`, `review.env`, `routing.env` in the ConfigMap
`agent-config`, pinned in gitops). See the [README](../README.md) for the factory-wide engine and routing behavior.

**Implementation state in this repository:** the loader (`agents/factory-config/factory_config.py`, in the image as
`/opt/factory/factory_config.py`) and schema are present. The operator configuration in this repository sets
`FACTORY_CONFIG_MODE=observe`: the loader validates and reports the file, and repository values in sections gated by
`FACTORY_CONFIG_MODE` do not change a run. However, observe mode does not prevent repository `skills` effects:
`FACTORY_SKILLS_MODE=enforce` in the checked-in `skills.env` operates independently, so an allowed `skills.packs`
selection such as `shell` can still install that pack during a run. When an operator enables `enforce`, `verify` and
`ci` feed the verify step and `ci-failures.sh`; `protected_paths` and `auto_merge` can hold auto-merge; `engines`,
`review` and `triage` are consumed by `factory-overlay.sh`. A pull request that changes `.factory/` is held from
auto-merge (README, section 6.14).

The schema also accepts `issues`, `requirements` and `budgets`, and the loader validates and stores those sections in
the bundle. No runtime consumer currently applies those three sections, so setting them has no operational effect.
Treat them as reserved configuration until a consumer is implemented and documented here.

The factory runtime has OpenCode, Claude Code and Antigravity (`agy`), but this repository configuration format only
allows `opencode` and `claude` in `engines.default`, `engines.tasks`, `engines.models` and `engines.variants`. An `agy`
selection in this file is invalid. Antigravity remains available through operator routing or issue/PR engine labels,
subject to the operator's policy and credentials; the repository file cannot select it.

### Engines, review and triage (`factory-overlay.sh`)

- `engines` (agent-run.sh, every agent task): the engine of the task (`tasks.<task>`, for a bug `implement_bug` first,
  then `default`), the Claude and OpenCode models and the OpenCode variant (`<task>`, then `default`) replace
  `routing.env`. A `default` value is used for a task only when the operator's list for that task
  (`FACTORY_ALLOWED_MODELS_<ENGINE>_<TASK>`, `FACTORY_ALLOWED_VARIANTS_OPENCODE_<TASK>`) allows it too. Labels
  (`engine:*`, `engine-<task>:*`) and the review's fixed engine still win; a fallback to the other engine keeps working.
- `review` (review-publish.sh): `blocking` is the union with `AUTO_REVIEW_BLOCKING`, `fix_rounds` the lower of the two,
  `advice: true` adds the repository to `REVIEW_ADVICE_REPOS` (class B for protected paths, the approve-gate's checks for
  an approval; the advice comment then has no opinion of the agent unless the operator's list has the repository too).
  `focus` is added to the review context under "Focus of this repository".
- `triage.split_size: M`: an issue of size M also goes to the requirements agent.
- In `observe` each consumer logs what it would use. A bundle that cannot be read leaves the operator's values; in
  `enforce` the review then keeps auto-merge off. The reviewer image (pinned by digest in gitops) uses the review
  settings once its digest includes the loader; until then a run in `enforce` holds auto-merge (`factory_hold`).

### Skills packs (`skills`)

The factory's own skills are in its image (`agents/skills/packs`, README 4.2). `skills.packs` only names packs; the
content never comes from the repository. The operator decides in `skills.env` (`FACTORY_ALLOWED_SKILL_PACKS`: what a
repository may choose; `FACTORY_SKILL_PACKS_DEFAULT`: packs of every repository without an entry; `FACTORY_SKILL_PACKS`:
`owner/repo:pack[,pack]` entries separated by spaces). The selection is `core`, the operator's packs for the repository
and the packs of the file, the last two only from the allowlist; a key such as `allow` in the file is ignored with a
warning. With `FACTORY_SKILLS_AUTODETECT=on` the packs of the languages found in the repository are added (from the tree of the default
branch, read by the load task: `go.mod` gives `go`, `pyproject.toml`, `setup.py`, `pytest.ini` and the like give `python`, `package.json` and `tsconfig.json` give `typescript`, in a
subdirectory too, not under `vendor/` or `node_modules/`), only when the operator allows the pack. `FACTORY_SKILLS_MODE` in `skills.env`: `observe` only logs the selection in the `prepare` step
(`Skills selection (observe, not installed yet)`) and installs `core`; `enforce` also installs the selected packs
(`Skills installed (packs=..., enforce)`). A pack that the image lacks is skipped with a warning.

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

- `load --repo O/R --out DIR [--result F] [--operator F] [--labels F] [--number N]` — reads the file from the repository's
  default branch, writes the bundle to `DIR` and prints `sha:digest:status`; `--number N` also keeps the size, history
  and plan of that issue or PR's task in the bundle.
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
- `hold DIR --expect R [--any-mode] [--operator F]` — reads the changed paths on stdin (one per line) and prints why
  auto-merge stays off (`auto_merge: false` or a protected path); enforce mode only (`--any-mode` also in observe), exits 0 with reasons, 1 with no reason or when not
  enforce, and 3 when the bundle changed since it was loaded.

## Schema (version 1)

The structure is also described as JSON Schema (draft 2020-12): `agents/factory-config/factory.schema.json`; `version` is
its schema version. It checks shape only (types, enums, unknown keys, sizes); the limits of the operator stay in the loader.
`factory_config.py validate FILE --schema-strict` exits 1 on schema errors too. In a run (`load`) the check is log only:
`schema: ok | N error(s) | unavailable` and `schema error: ...` on stderr, `schema_errors` in config.json; it never changes
the status or the values. CI (`agents/tests/factory_schema_test.py`) requires this repository's file to fit and has negative cases.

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

gates:                           # S: the repository can only ADD a reason for a person to decide (observe first)
  - id: api-contract             # unique, lowercase, digits, '-', at most 40 characters
    when: { paths: ["openapi/**", "**/migrations/**"] }   # 1..20 globs; a change touching one fires the gate
    reason: "API contract / DB schema change"             # optional, one line, at most 200 bytes
  - id: dep-major
    when: { dependency_major: true }   # package.json, requirements*.txt, go.mod; lock files, pyproject.toml, Cargo.toml etc. are not judged (logged to stderr, the gate does not fire)
  # several conditions in one `when` = AND; an unknown condition drops the whole gate (error); a bad gate is dropped with an error (never "fired"); at most 30 gates; the only action is "a person decides"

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

skills:                          # R: which packs of skills (agents/skills/packs) the runs on this repository get
  packs: [python]                #    only names the operator allows (FACTORY_ALLOWED_SKILL_PACKS in skills.env); core is always there

# Reserved sections: accepted by the schema, not consumed by a runtime component yet:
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

- Modes: `VERIFY_MODE` is `full` (default, everything above), `prepare` or `describe`. A script that supports the other two
  says so in its first 30 lines (`# verify-modes: prepare describe`); one that does not is never called with them. Both exit
  before anything that touches git, the database or the tests. `prepare` installs the dependencies only and writes
  `$VERIFY_OUT/prepare.tsv` (`<name> <ok|fail|skip> <seconds>`); `describe` prints how to run single tests.

## Test environment of the agent

Before the engine of the implement step starts, `test-env.sh` (agent-config, called by the agent step of `issue-agent`, `issue-comment-agent` and `pr-comment-agent`;
`agents/tests/test-env-test.sh`) picks the verify script like the verify step does, runs it with `VERIFY_MODE=prepare` and
`describe` from memory, and adds a block to the prompt: status (`ready`, `partial`, `unavailable`), what is installed, how to
run single tests, and the rules (only the tests of the changed code; no full shards, which stay in verify; no installing
packages; no editing CI or verify scripts; say in "Testing" when the environment was not ready). It runs without the engines'
secrets and without `verify.env`, in a session of its own that is killed with its children after `TEST_ENV_TIMEOUT` seconds
(480), and only when the agent keeps at least 15 minutes of its deadline. Nothing is prepared (the prompt then says why: "not prepared by the pipeline (reason)") when the run's `verify-command` is
set (or `skip`), when the repository sets `verify.command`, when the script lacks the declaration, or when the plan step asked
questions. A failure never stops the run. The venvs live in `$HOME/.cache/verify-venv`, shared with the verify step: a venv that
no longer matches its recorded install (package added, `.pth` or `sitecustomize` planted) is recreated before use.
Maven repositories without a script get `mvn dependency:resolve`.

A gate that cannot build its environment for reasons of the infrastructure (permission denied, no network, no disk; the
verify script decides, `mesh-manager` uses exit 4 of a gate) is shown as `:construction: infrastructure, not run`, not as a
failure: no fix attempt is spent on it, the script still exits 0, and verify-build adds a note and keeps the pull request off
auto-merge. A broken dependency (a conflict the change caused) stays a failure.

- Processes: nothing the agent, the build or the regression check starts outlives its phase. Every engine call runs in
  a session of its own (`setsid`); when it returns, that session and every process of the step's container that is not
  a descendant of the step itself are killed (`proc-sweep.sh` in `agent-config`, `agents/tests/proc-sweep-test.sh`). The
  verify step does the same after each build and regression check and when it ends. A gate that needs a server starts
  and stops it within the script.

A change of any of these is a change of the contract and comes with a test in `agents/tests`.
