# AI Software Factory on Kubernetes

A self-hosted "software factory" that turns GitHub issues and comments into pull requests.
GitHub events are received by Tekton Triggers, executed as Tekton pipelines, and handled by a
coding agent. Three agent engines are available: [OpenCode](https://opencode.ai) with an
[OpenCode Go](https://opencode.ai/docs/go/) subscription, [Claude Code](https://code.claude.com)
with a Claude subscription, and Google's Antigravity CLI (`agy`) with an Antigravity account.
Engine routing is configured in ConfigMaps and can be overridden per issue or pull request with a
GitHub label.

It runs on any Kubernetes with Tekton: k3s or upstream Kubernetes (`deploy/k3s`) and OpenShift with
OpenShift Pipelines (`deploy/openshift`). No GPU is needed: the models are hosted APIs.

![AI Software Factory overview](docs/images/factory-overview.svg)
*The factory at a glance: GitHub, the webhook relay, Tekton on k3s with the run dispatcher, the agent pod, scheduled work and the engine routing (claude-api, OpenCode Go, OpenCode Free, agy).*

```
GitHub (issue, comment, review)
   │  webhook
   ▼
Ingress (k3s: Traefik) / Route (OpenShift) ──► EventListener (Tekton Triggers)
                      ├─ github interceptor  (HMAC signature check)
                      └─ cel interceptor     (who / what / which event is allowed)
                         │
                TriggerBinding ─► TriggerTemplate ─► PipelineRun
                                                        │
              ┌─────────────────────────────────────────┘
              ▼
   print-event ─► fetch-skills ─► prepare ─► plan ─► agent ─► verify ─► publish
                      │              │        │       │         │          │
                 image skills     clone,    plan as  engine    build,     commit, push,
                 and config       branch,   comment  per task  test, fix  PR, reply
                                  labels             (OpenCode / Claude / agy)
```

## What it does

| Pipeline | Triggered by | What happens |
|---|---|---|
| `issue-agent` | a new issue (`issues` / `opened`) | Posts a plan as an issue comment (a checklist and acceptance criteria, each with its test or `Not testable: <reason>`), implements the issue on a new branch, opens a pull request, asks for the independent review (which turns auto-merge on, section 6.14) and replies with a summary. When the issue cannot be built without guessing, it posts at most 3 questions instead and stops; an `@ai` reply with the answers starts the work (once per issue). |
| `issue-comment-agent` | an issue comment starting with `@ai` | Treats the comment as an instruction. A question gets an answer; a change request gets a plan, a branch and a pull request. |
| `pr-comment-agent` | a review on a factory pull request (not an approval, unless its summary mentions `@ai`); on any pull request of the repository (also human ones) a PR comment, review or inline review comment starting with `@ai`. One run per review, one active run per pull request | Reads the whole PR conversation and the failing CI logs of the head commit, pushes the requested change to the PR branch as a new commit of the bot (never a force push; or answers a question) and replies on the PR. `@ai fix` alone fixes the failing CI. Pull requests from forks are refused. |
| `pr-review-agent` | a PR comment starting with `@ai review`, on any open pull request of the repository | Read-only technical review (correctness, security, tests, match with the linked issue) with the `code-review` skill, posted as one PR review: remarks on diff lines as inline comments, **request changes** when there is a blocker, otherwise a comment. **Approve** only in repositories listed in `REVIEW_APPROVE_REPOS` (`review.env` in `agent-config`, empty by default), with no blocker or major remark and every check of the commit green when the review is posted. A new review supersedes the previous one of the factory (its verdict dismissed, its inline comments hidden as outdated). Every remark quotes the line it points to; one whose quote is not in the checkout cannot block. Never pushes. Text after `@ai review` sets the focus. Also started by the factory itself for each pull request it would put on auto-merge (mode `auto`, section 6.14). |
| `triage-agent` | an issue comment starting with `@ai triage` | Turns the issue (often business language) into a technical spec for the workers and writes no code: a comment of the bot `## Specyfikacja techniczna` (business goal, scope and out of scope, modules and files, acceptance criteria, dependencies, size S/M/L). Size L or several goals: label `requirements`. Unclear: at most 3 questions and label `ai:needs-human` (section 6.15). |
| `requirements-agent` | the hourly `requirements-scan` CronJob, for open issues labeled `requirements` | Compares the requirements with the code and creates the task issues in dependency order, at most 2 open at a time (section 6.9). Each task issue then runs through `issue-agent`. |

Scheduled operations also include webhook replay, run cleanup, run status comments, a flaky-test detector, CI fixes for
eligible dependency-update pull requests, weekly and daily run reports, failure-signature candidate reports, run scoring,
and a factory canary. The flaky detector is currently in `observe` mode: it reports candidate findings in its logs and
does not create GitHub issues. Their schedules and initial disabled or dry-run states are described in section 6.12.

Every pipeline starts with the `authorize` task, which goes on only when the author has `write`,
`maintain` or `admin` permission on the repository (read through the GitHub App API), or is the GitHub
App itself (the task issues that the requirements agent creates; such a task issue runs as the person who asked for
its requirements issue, see 6.9). The webhook's `author_association`
is not used: it says `NONE` for org members whose membership is private. A rejected run ends there
without commenting. New issues are skipped when labeled `manual` or `requirements`. Comment and review
triggers ignore bots. Forks and closed issues or pull requests are skipped, so an issue opened by a
stranger on a public repository does nothing.

## Why these technologies

| Technology | Why |
|---|---|
| **Kubernetes (k3s, OpenShift)** | One platform for pipelines and agents. Each agent run is an isolated pod, so many agents run in parallel and the scheduler places them. Secrets, RBAC and network policies come built in. k3s is enough; nothing needs OpenShift. |
| **Tekton** | Kubernetes-native CI. Tekton Triggers turn a GitHub webhook straight into a `PipelineRun`, with signature checks and CEL filters. Every run is a recorded object that can be retried, logged and timed. |
| **Three agent engines** | OpenCode with OpenCode Go gives access to hosted models; Claude Code gives Claude models; Antigravity CLI (`agy`) uses an Antigravity account. Routing per task and per issue lets the operator choose an engine and configure fallback behavior. |
| **OpenCode** | Open-source coding agent that works with many model providers. Permissions are declared in a config file. |
| **Claude Code** | Anthropic's coding agent, run non-interactively (`claude -p`) with the same permission rules. |
| **GitHub App** | Short-lived installation tokens instead of personal access tokens, with fine-grained permissions and its own bot identity. |
| **Skills in the agent image** | Skills are versioned with the code and ship in the image that gitops pins by digest, with no extra registry or pull. |

## Showcase

The approach described here is in use in a sample application repository:
[piomin/ai-software-factory-showcase](https://github.com/piomin/ai-software-factory-showcase).
The GitHub App from this guide is installed there, and the repository has an `AGENTS.md` with the
rules the agent follows. Browse its closed issues and merged pull requests to see the factory at
work: the plan comment on a new issue, the pull request opened by the bot, the human approval and
the auto-merge. The GitHub screenshots in this README come from that repository.

## Documentation

- [Documentation map and source-of-truth notes](docs/README.md)
- [Factory deployment and operations guide](README.md)
- [Per-repository `.factory/factory.yaml` format and implementation status](docs/factory-yaml.md)
- [Standing agents: implementation, switches and safety rules](docs/standing-agents.md)
- [k3s / upstream Kubernetes deployment notes](deploy/k3s/README.md)
- [Archived k3s migration checklist](docs/k3s-migration-todo.md)
- [ROSA test-cluster plan and historical run log](install/README.md)

## Event flows

Each diagram follows one event from GitHub through the cluster (relay, EventListener, run-dispatcher, PipelineRun in the `ai-factory`
namespace) to the coding agent and the engines, and back to GitHub. The numbers show the order of the main interactions (a dot runs along each
arrow in that order when the SVG is opened directly); orange-framed steps are where an LLM engine runs. They reflect the checked-in defaults
(`tekton/`, `agents/agent-config/routing.env`, `review.env`); a deployment's ConfigMaps may differ. The diagrams are generated by
`docs/diagrams/generate.py`: change the data there and run it after routing, engines or pipeline steps change.

### Scenario 1: new issue

![Scenario 1: new issue](docs/diagrams/new-issue.svg)

### Scenario 2: comment on an issue

![Scenario 2: comment on an issue](docs/diagrams/issue-comment.svg)

### Scenario 3: independent review of a pull request

![Scenario 3: independent review of a pull request](docs/diagrams/pr-review.svg)

### Scenario 4: fix and ci-fix on a pull request

![Scenario 4: fix and ci-fix](docs/diagrams/pr-fix.svg)

### Scenario 5: pull request that conflicts with its base

![Scenario 5: conflict](docs/diagrams/pr-conflict.svg)

### Scenario 6: independent review and auto-merge

![Scenario 6: independent review and auto-merge](docs/diagrams/auto-merge.svg)

## Repository layout

```
.
├── agents/                              the agent: image and shared configuration
│   ├── Dockerfile                       OpenCode, Claude Code, Antigravity CLI, gh, Java/Maven, Go, Python, Skaffold and kubectl
│   ├── configmap-agent-config.yaml      engine routing, permissions, GitHub App helpers, review, requirements and run helpers
│   ├── factory-config/                  loader and schema enforcement for .factory/factory.yaml
│   ├── approve-gate/                    independent pull request approval policy
│   ├── reconcile/                       run queue, issue/PR state mirror, project sync and review commands
│   ├── standing/                        scheduled detectors (currently flaky test runs)
│   ├── learner/                         run-log reports and run scoring
│   ├── ci-sweep/                         scheduled CI remediation for dependency-update and factory PRs
│   ├── canary/                           end-to-end factory smoke run and rollout status
│   ├── run-status/                      issue/PR status comments
│   ├── webhook-replay/                  recovery for failed webhook deliveries
│   └── skills/                          core, selectable packs, learned skills and pipeline skill ConfigMaps
├── tekton/                              pipelines and everything that triggers them (common to all platforms)
│   ├── kustomization.yaml               all common manifests
│   ├── pipeline-*.yaml                  issue, comment, PR, triage and requirements pipelines
│   ├── task-*.yaml                      shared tasks: fetch-skills, verify-build, report-failure, record-run, create-issues
│   ├── triggerbinding-*.yaml            map webhook payloads to pipeline parameters
│   ├── triggertemplate-*.yaml           create the PipelineRuns
│   ├── eventlistener-new-issue.yaml     EventListener and event filters
│   ├── cronjob-requirements-scan.yaml   hourly scan of `requirements` issues (section 6.9)
│   ├── cronjob-standing-flaky.yaml      scheduled flaky-test detector
│   ├── cronjob-webhook-replay.yaml      retries eligible failed App deliveries
│   ├── cronjob-run-learner*.yaml        run-log reports and candidate scans
│   ├── cronjob-run-scorer.yaml          scheduled run scoring (dry-run by default)
│   ├── cronjob-ci-sweep.yaml            scheduled CI remediation (live by default)
│   ├── cronjob-run-pruner.yaml          writes finished runs to the run log (R2), deletes them with their pods and PVCs (section 6.11)
│   ├── deployment-run-dispatcher.yaml   starts waiting runs (FIFO), resumes, stops runs of closed issues / PRs (section 6.12)
│   ├── deployment-run-status.yaml       keeps the status comment of each issue / PR up to date (section 6.13)
│   ├── deployment-verify-postgres.yaml  shared PostgreSQL test service for database verification gates
│   ├── networkpolicy-pr-review-agent.yaml limits PR-review egress
│   ├── priorityclass-ai-factory.yaml    scheduling priority for factory workloads
│   ├── resourcequota-agents.yaml        optional cap on parallel runs
│   ├── serviceaccount-*, role*-*        service accounts and RBAC for controllers and jobs
│   ├── components/stateless-review/      generated one-pod PR review pipeline
│   └── lease-guard/                     optional cluster-scoped admission policy; deployed separately
├── deploy/
│   ├── k3s/                             namespace, `pipeline` service account, Traefik Ingress, install notes
│   └── openshift/                       the Route
├── secrets/                             secret skeletons with placeholders only (never commit real values)
├── install/README.md                    ROSA cluster setup notes and historical run log
├── .github/workflows/agent-image.yml    builds and pushes the agent image to GHCR
└── docs/
    ├── factory-yaml.md                   per-repository factory configuration format
    ├── standing-agents.md                standing detector design and current implementation
    ├── k3s-migration-todo.md              k3s migration notes
    ├── diagrams/                        event-flow SVGs and generate.py that builds them
    └── images/                          overview diagram and screenshots used in this README
```

Namespace used: `ai-factory`, for pipelines, triggers and agent runs.

## 1. Prerequisites

### 1.1 Cluster

- A Kubernetes cluster: **k3s** or upstream Kubernetes, or **OpenShift** (the factory was first built on ROSA).
- A default `StorageClass` that supports `ReadWriteOnce`. Every `PipelineRun` creates two small volumes.
  k3s ships `local-path`, which works.
- An ingress controller that GitHub can reach from the internet. k3s ships Traefik; the entry point still
  has to be published (public IP, reverse proxy, port forward or tunnel). OpenShift uses a Route.
- Outbound HTTPS from the `ai-factory` namespace to `github.com`, `api.github.com`, the image registries
  (`ghcr.io`, `registry.access.redhat.com`), `opencode.ai`, `api.ipify.org` (the Free egress check) and `api.anthropic.com`; `agy` additionally needs its
  Antigravity service endpoints reachable.

### 1.2 Tekton

**k3s / upstream Kubernetes.** Install Tekton Pipelines, Tekton Triggers and the Triggers interceptors
from the upstream releases (or with Helm / Argo CD). Pin versions that work together:

```bash
kubectl apply -f https://storage.googleapis.com/tekton-releases/pipeline/latest/release.yaml
kubectl apply -f https://storage.googleapis.com/tekton-releases/triggers/latest/release.yaml
kubectl apply -f https://storage.googleapis.com/tekton-releases/triggers/latest/interceptors.yaml
kubectl get pods -n tekton-pipelines
kubectl get clusterinterceptors          # github and cel must be listed
```

**OpenShift.** Install **Red Hat OpenShift Pipelines** from OperatorHub. It provides Tekton Pipelines,
Tekton Triggers, the `github` and `cel` cluster interceptors and a `pipeline` service account in
every namespace.

**Turn the affinity assistant off (both platforms).** The pipelines give one task two volumes (`skills`
and `work`). By default Tekton schedules such pods with an affinity assistant that refuses more than one
volume per task: the run fails with `TaskRunValidationFailed: more than one PersistentVolumeClaim is bound`.
With the assistant off, each task waits for its volume to move between pods, usually well under a minute:

```bash
# k3s / upstream
kubectl patch cm feature-flags -n tekton-pipelines --type merge -p '{"data":{"coschedule":"disabled"}}'
# OpenShift Pipelines (the operator owns feature-flags, so patch its TektonConfig)
oc patch tektonconfig config --type merge -p '{"spec":{"pipeline":{"coschedule":"disabled"}}}'
```

### 1.3 Local tools

`kubectl` (on OpenShift `oc` works the same), optionally `tkn` and `gh`. `podman` is only
needed if you build your own agent image (section 4). To create
the Claude Code token you need the `claude` CLI once on your own machine (section 3).

### 1.4 Namespace

`deploy/k3s` creates the `ai-factory` namespace. On OpenShift create it first: `oc new-project ai-factory`.

## 2. GitHub

### 2.1 Create the GitHub App

Create a GitHub App (Settings, Developer settings, GitHub Apps) with:

- **Repository permissions**: Contents *read and write*, Pull requests *read and write*,
  Issues *read and write*, Metadata *read-only*. For CI logs (section 6.10): Checks *read-only*,
  Actions *read-only* and Commit statuses *read-only*.
- **Subscribe to events**: Issues, Issue comment, Pull request review, Pull request review comment.
  Optional: Check suite, for the automatic CI fix (section 6.10).
- **Webhook**: leave it for later (section 7); you need the public URL of the listener first. Set a
  webhook secret now (you will store it as `github-webhook-secret`). Use a long random value, for
  example `openssl rand -hex 32`.

![GitHub App repository permissions](docs/images/github-app-permissions.png)
*Repository permissions of the GitHub App: Contents, Pull requests and Issues set to read and write.*

![GitHub App event subscriptions](docs/images/github-app-events.png)
*Events the app subscribes to: Issues, Issue comment, Pull request review and Pull request review comment.*

The app acts as its own bot user. The pipelines authenticate as the app by minting short-lived
installation tokens, so no personal access token is needed.

### 2.2 Install the app and collect identifiers

1. Install the app on the repository (or repositories) the factory should work on.
2. Collect:
   - **App ID**: shown on the app's settings page.
   - **Installation ID**: the number at the end of
     `https://github.com/settings/installations/<ID>` after you open the installation.
   - **Private key**: generate one on the app's settings page and keep the `.pem` file.

![GitHub App settings page](docs/images/github-app-installation.png)
*The app's settings page: the App ID is shown under About.*

### 2.3 Repository settings

- Enable **Allow auto-merge** in the repository settings. The pipelines call
  `gh pr merge --auto`. Auto-merge only waits for something if branch protection requires
  reviews or checks, so configure branch protection on the default branch. Without it a pull
  request is merged right away.

![Branch protection and auto-merge settings](docs/images/github-branch-protection.png)
*Repository settings: Allow auto-merge enabled and a branch protection rule requiring a review and status checks.*

- Put an `AGENTS.md` in each target repository. Both engines are told to follow it. Typical content:
  coding conventions, "do not edit `target/`", how to build and test the project, and an instruction
  to run the tests and report the result honestly. `verify` builds and tests the result (section 6.7),
  but these rules are still the main quality gate.
- Create the engine labels if you want to route single issues (section 6.1):

  ```bash
  for l in engine:claude engine:opencode; do gh label create "$l" --repo <owner>/<repo> --color 0e8a16; done
  ```

### 2.4 Commit identity

The pipelines set the commit author to our GitHub App, `klaudiuszai[bot]`, with the email
`290278935+klaudiuszai[bot]@users.noreply.github.com`. The `new-issue` CEL filter also accepts issues
opened by this bot. For another app, replace the name and the number in the `GIT_AUTHOR_*` and
`GIT_COMMITTER_*` variables of the `publish` steps and the login in `tekton/eventlistener-new-issue.yaml`
with your app's slug and bot user id:

```bash
gh api "/users/<app-slug>%5Bbot%5D" --jq .id
```

## 3. Secrets

The `secrets/` directory holds secret **skeletons** with placeholders only. Never commit real
values: fill in a local copy, or create the secrets with `kubectl create secret` as shown below.

| Secret | Keys | Used by |
|---|---|---|
| `github-app` | `app-id`, `installation-id`, `private-key.pem` | `prepare`, `publish`, `create-issues`, `report-failure` and the scan: mint installation tokens |
| `github-webhook-secret` | `secret` | the EventListener: verifies every delivery; same value as in the GitHub App. The publish steps sign the factory's own events with it (section 6.14) |
| `opencode-go` | `api-key` | the `opencode` engine, as `OPENCODE_API_KEY` |
| `claude-code-oauth` | `token` | the `claude` engine, as `CLAUDE_CODE_OAUTH_TOKEN` |

```bash
kubectl create secret generic github-app -n ai-factory \
  --from-literal=app-id=<APP_ID> \
  --from-literal=installation-id=<INSTALLATION_ID> \
  --from-file=private-key.pem=./<app-private-key>.pem
kubectl create secret generic github-webhook-secret -n ai-factory --from-literal=secret=<WEBHOOK_SECRET>
kubectl create secret generic opencode-go -n ai-factory --from-literal=api-key=<OPENCODE_GO_API_KEY>
kubectl create secret generic claude-code-oauth -n ai-factory --from-literal=token=<CLAUDE_CODE_OAUTH_TOKEN>
# antigravity-auth: create it only after the agy login (see "agy login" below), not before
```

Create the model secret of every engine you route tasks to; the keys are optional in the pods, so an
engine without its secret only fails when a task is actually sent to it.

- **OpenCode Go key**: from the OpenCode console, with an active Go subscription. List the models it gives
  you with `curl -H "Authorization: Bearer <key>" https://opencode.ai/inference/go/v1/models`.
- **Claude Code token**: run `claude setup-token` on your own machine and approve it in the browser. It
  prints a token that is valid for one year and uses your Claude subscription (Pro, Max, Team or
  Enterprise); it is not stored anywhere else. The token shares the usage limits of that subscription,
  so parallel agent runs count against your own Claude usage. For heavy use an API key
  (`ANTHROPIC_API_KEY`) is the alternative. Put a reminder in your calendar before the token expires.
- **agy login (optional, last resort)**: on a Linux machine (WSL works) install Antigravity CLI
  (`curl -fsSL https://antigravity.google/cli/install.sh | bash`), run `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=true agy`
  and sign in with the Google account of your Google AI Pro plan. The login is then a file under
  `~/.gemini/antigravity-cli/antigravity-oauth-token`. Create the secret after the login, from that file alone
  (the rest of the directory is not needed; checked with agy 1.5.25 in an empty home):
  `f=~/.gemini/antigravity-cli/antigravity-oauth-token; test -s "$f" && kubectl create secret generic antigravity-auth -n ai-factory --from-literal=auth.tgz.b64="$(tar czf - -C ~ .gemini/antigravity-cli/antigravity-oauth-token | base64 -w0)"`.
  On Windows and macOS agy keeps the login in the system keyring, which cannot be copied.
  agy uses the Antigravity quota of that account (refreshed every 5 hours within a weekly limit, shared with
  your own Antigravity use); using it from a server may break Google's terms, so it is off unless you set it up.

**Private images.** If the agent image is private, create a pull secret and
attach it to the `pipeline` service account:

```bash
kubectl create secret docker-registry ghcr-pull -n ai-factory \
  --docker-server=ghcr.io --docker-username=<user> --docker-password=<token with read:packages>
kubectl patch serviceaccount pipeline -n ai-factory -p '{"imagePullSecrets":[{"name":"ghcr-pull"}]}'
```

## 4. Container images and skills

### 4.1 Agent image

The pipelines use `ghcr.io/majowka/factory-agent:latest`, built from [`agents/Dockerfile`](agents/Dockerfile)
by the `agent-image` GitHub Actions workflow. Every build is tagged with its commit SHA; `latest` is
only pushed from `master`. The image runs in the `prepare`, `plan`, `agent`, `verify` and `publish`
steps and contains all three engines (OpenCode, Claude Code and Antigravity CLI), the GitHub CLI, Java, Maven,
`skaffold` and `kubectl`.

To test a branch before it is merged, point the pipelines at the SHA tag of its build:

```bash
sed -i 's#ghcr.io/majowka/factory-agent:latest#ghcr.io/majowka/factory-agent:<sha>#g' tekton/*.yaml
```

**Only if you need a different configuration** (another JDK, extra CLIs, another toolchain), adapt
the Dockerfile, build and push your own image, and point the pipelines at it:

```bash
podman build -f agents/Dockerfile -t <registry>/<org>/factory-agent:<tag> agents/
podman push <registry>/<org>/factory-agent:<tag>
sed -i 's#ghcr.io/majowka/factory-agent:latest#<registry>/<org>/factory-agent:<tag>#g' tekton/*.yaml
```

`skaffold` and `kubectl` are in the image so that an agent can deploy an application to
Kubernetes. They do nothing by default: the agent pods have no kubeconfig or RBAC. Granting that
is a separate and security-sensitive step, and `skaffold` also needs a builder (Jib, buildpacks
or Kaniko) and a registry to push to.

### 4.2 Skills

The factory's own skills are in the repository (`agents/skills/packs/<pack>/<skill>/SKILL.md`) and are copied into the
agent image (`/opt/factory/skills`), so their version is the image digest that gitops pins and no run pulls them from
outside. The `prepare` step (`agent-home.sh`) installs the pack `core` for both engines: into `~/.claude/skills` and
`~/.config/opencode/skills` (the `SKILL.md` format is the same). `triage-agent` installs none (`agent-home.sh --none`).
The pipelines `pr-review-agent` and `requirements-agent` copy their one skill from a ConfigMap (`code-review-skill`,
`requirements-skill`).

Learned skills (learning-skills-design-v2) are a separate, optional layer: `agents/skills/learned/<skill>/SKILL.md`, published as the
ConfigMap `learned-skills` (`kubectl apply -k agents/skills/learned`; no image build). `FACTORY_LEARNED_MODE` in `skills.env`:
`off` (default), `shadow` (logs what would be installed) or `on` (installs them for `FACTORY_LEARNED_RATE` percent of the runs, chosen by a
hash of the run uid; the other runs are the control arm). The arm and the names reach the run log as `skills`. A revert is a `kubectl apply`.

The `core` pack currently contains `diagnose-bug`, `factory-plan`, `verify-before-done`, `review-triage`,
`work-with-factory-ci` and `navigate-code`; selectable packs provide Python, Go, GitOps, TypeScript, shell and
mesh-manager skills. A repository gets no skills
of another language or stack unless operator allowlists enable that pack: there is no shared artifact any more (the
former default, a Java/Spring Boot artifact, put those skills into the runs of every repository). The `fetch-skills`
task only binds the `skills` volume to a node. A change under `agents/skills/**` builds a new image (`agent-image`
workflow); gitops must pin the manifests and the image tag together, because `agent-home.sh` only warns when the image
has no `core`, and the prompt of `pr-comment-agent` expects `review-triage`.
OpenCode subagents are not provided; the built-in `general` one serves the `task` tool.

## 5. The AI models

The factory runs no model of its own. Agent tasks go to one of three hosted engines:

| Engine | Models | Authentication | Secret |
|---|---|---|---|
| `opencode` | OpenCode Go models, `opencode-go/<model-id>` (default `opencode-go/deepseek-v4.1-flash`) | API key | `opencode-go` |
| `claude` | Claude models, an alias such as `sonnet` or `opus`, or a full model id | OAuth token from `claude setup-token` | `claude-code-oauth` |
| `agy` | Antigravity models selected by the CLI | Antigravity CLI login archive | `antigravity-auth` |

Which engine and model handle which task is set in `routing.env` (section 6.1). Providers enforce usage
limits (OpenCode Go has 5-hour, weekly and monthly allowances; Claude and Antigravity use their account limits).
Code and issue text are sent to the provider of the engine that runs the task. When `ROUTER=on`, routing can
select among available engines; the configured fallback rules still apply. Antigravity can also serve as a
last-resort engine when enabled. Runtime labels support all three engines. The repository-side `engines` keys in
`.factory/factory.yaml` currently allow only OpenCode and Claude, subject to the operator's model allowlists.

For Claude Code and OpenCode, project configuration of the checkout is never loaded in any task (`agent-run.sh`,
`AGENT_ISOLATED`, on by default; only `AGENT_ISOLATED=0` turns it off): Claude Code runs with
`--setting-sources user --strict-mcp-config` (no project settings or hooks, no `.mcp.json`, no project skills) and
OpenCode with `OPENCODE_DISABLE_PROJECT_CONFIG=true` (no `opencode.json`, `.opencode`) plus
`OPENCODE_DISABLE_EXTERNAL_SKILLS=true` (OpenCode scans `.claude/skills` and `.agents/skills` of the checkout even
without project config; `skills.paths` in `opencode.json` lists the user-level skills again). `agy` is excluded from
this `AGENT_ISOLATED` guarantee on non-review tasks: `agent-run.sh` passes only `--settings /config/agy-settings.json`,
so checkout-controlled hooks, instructions, skills, MCP servers, or plugins may still load from the workspace. The
checkout may be a pull request branch written by anyone with write access, and the engines run with the factory's
secrets. Skills and settings of the user level (`~/.claude`, `~/.config/opencode`, from the agent image and
`fetch-skills`) are still read. For Claude Code and OpenCode, `CLAUDE.md` and `AGENTS.md` of the repository root are not
taken from the branch the agent works on: `agent-run.sh` puts their text from the default branch (`origin/HEAD` of the
clone) in front of the task prompt, for both engines.
The `pr-review-agent` review task is the exception (including for `agy`): it runs from `/workspace/review`, outside the
clone, and its prepare step strips every instruction file and agent configuration from the checkout, so nothing is
injected there. The self-review in `verify-build` runs in the clone and does get the default-branch `CLAUDE.md` and
`AGENTS.md`. This holds only while isolation is on: with `AGENT_ISOLATED=0`, or when the clone has no `origin/HEAD` or
`origin/<branch>` ref, nothing is injected, and each injected file is cut at 20,000 bytes. Instruction files in
subdirectories of the checkout (`src/AGENTS.md`) are plain text that an engine may still load when the agent reads a
file there; they cannot run code, but a pull request branch can steer the model through them, like through any file it
reads.

## 6. Tekton: pipelines, triggers and the listener

### 6.1 Agent configuration (ConfigMap)

[`agents/configmap-agent-config.yaml`](agents/configmap-agent-config.yaml) is shared by all pipelines and
mounted at `/config`:

| Key | Purpose |
|---|---|
| `routing.env` | Which engine (`opencode`, `claude` or `agy`) runs which task, and the model and fallback rules. |
| `agent-run.sh` | Runs one task with the chosen engine: `agent-run.sh <task> <timeout> <log> <prompt>`. Every agent call in the pipelines goes through it. |
| `agent-home.sh` | Installs the fetched skills for OpenCode and Claude Code. |
| `opencode.json` | OpenCode permissions and the OpenCode Go provider (key from `OPENCODE_API_KEY`). |
| `claude-settings.json` | Claude Code permissions, the same rules as `opencode.json`. |
| `agy-settings.json` | agy permissions: commands and files allowed, web, browser and MCP denied. The command denials (`git commit`, `git push`, `gh`) match only the start of the command line, so `git -c k=v commit` or `sh -c '...'` still run: defense in depth, not a guard. The real guard is that the agent step holds no push credentials. |
| `gh-app-token.sh` | Mints a GitHub App installation token (valid 1h). |
| `ci-failures.sh` | Failed checks of a commit with their log tails, as Markdown (section 6.10). |
| `requirements-lib.sh` | Helpers of the requirements scan and the requirements agent. |

**Routing.** Every agent call names its task:

| Task | Where | Default engine |
|---|---|---|
| `PLAN` | `plan` step of the three event pipelines | `claude` (`sonnet`; `opus` only for size L, `CLAUDE_MODEL_PLAN_L`) |
| `IMPLEMENT` | `agent` step of the three event pipelines | `opencode`; `claude` (`sonnet`) for bug issues |
| `FIX` | build-fix attempts and self-review fixes in `verify-build` | `opencode` |
| `CI_FIX` | `agent` step of `pr-comment-agent` started by a failed CI check (section 6.10) | `opencode` |
| `REQUIREMENTS` | `analyze` step of the requirements agent | `opencode` |
| `REVIEW` | `pr-review-agent` and the self-review in `verify-build` | `opencode` |

```bash
AGENT_ENGINE_DEFAULT=opencode
AGENT_ENGINE_PLAN=claude
AGENT_ENGINE_IMPLEMENT=opencode
AGENT_ENGINE_IMPLEMENT_BUG=claude       # bug issues (labels as in regression-test.sh): <VAR>_<TASK>_BUG first
OPENCODE_MODEL=opencode-go/deepseek-v4.1-flash # per task: OPENCODE_MODEL_<TASK>
CLAUDE_MODEL=sonnet                     # per task: CLAUDE_MODEL_<TASK>
CLAUDE_MODEL_PLAN=sonnet                # no size: Sonnet; CLAUDE_MODEL_PLAN_L=opus for size L
```

**Fallback.** A task routed to `claude` runs on OpenCode instead when the `claude-code-oauth` secret is missing, or
when Claude Code fails on the subscription's usage or rate limit, an overloaded API or a refused token (several runs
share one subscription). The log then shows `falling back to OpenCode` and a second header
`=== IMPLEMENT: opencode ... (fallback from claude) ===`. A timeout or any other error does not fall back.

To move a task to the other engine, change its line and `kubectl apply -k agents`; the next run uses it.

**Per issue or pull request: labels.** A label overrides `routing.env` for that issue or PR only:

| Label | Effect |
|---|---|
| `engine:claude` / `engine:opencode` / `engine:agy` | every task of this issue or PR runs on that engine |
| `engine:opencode-free` | implement, fix and ci-fix only: DeepSeek V4.1 Flash Free (OpenCode Zen, no key); a quota response blocks only the measured egress IP for 1 h, and the current task falls back to Claude Haiku |
| `engine-<task>:<engine>` | one task only, e.g. `engine-implement:opencode`, `engine-plan:claude`, `engine-ci-fix:opencode` |

The task-specific label wins over `engine:...`, and both win over `routing.env`. `pr-review-agent` is the exception: it
ignores PR labels and selects its engine from the run parameter or `routing.env` (passed as `AGENT_ENGINE_FIXED`). The
`prepare` steps read the labels when the run starts, so a label added later applies to the next run (the next comment).
Tasks created by the requirements agent inherit the `engine...` labels of their requirements issue. The log of each
agent call starts with the engine and model it used (`=== IMPLEMENT: claude sonnet ===`).

**OpenCode Free egress.** Before starting a PipelineRun (one that may use Free: an annotated run, the last-resort mode, and every `issue-agent` / `issue-comment-agent` / `pr-comment-agent` run of `FREE_DEFAULT_REPOS`, where Free is the default engine of S/M steps), `run-dispatcher` assigns its TaskRun pods to a preferred, least-loaded
measured egress IP whose one-hour Free quota block is inactive. All TaskRuns in that PipelineRun share the selected node
group, which also keeps its local workspace PVC usable. The cluster ConfigMap `opencode-free-egress` (key `routes.json`)
maps measured public IPs to node selectors; create it from the schema in
[`opencode-free-egress.example.json`](docs/opencode-free-egress.example.json), and refresh it when NAT,
node pools or node names change. Keep the live IP values in the cluster ConfigMap, not in git. The agent checks its actual
public egress IP against the dispatcher's assignment and skips Free to Haiku if they differ. A quota response writes an
IP-specific report immediately; dispatcher selection and agent checks honor that report before reconcile mirrors it to
the corresponding `llm-block-opencode-free-<ip>` Lease.

Provision the cluster-specific route table before syncing this change (the live file contains real IPs and is kept out of
git):

```bash
kubectl create configmap opencode-free-egress -n ai-factory --from-file=routes.json=/path/to/routes.json
```

**Permissions.** In both engines the agent may read and edit files and run shell commands, but
`git commit`, `git push`, `gh` and web access are denied. In non-interactive mode anything that is not
allowed is refused instead of prompting. No agent step has GitHub credentials: the `plan` steps write
`/workspace/out/plan.md` and the script posts it; the `publish` steps commit and open the pull request.

### 6.2 Install

Everything except the secrets is applied with kustomize. The common manifests are in `agents/` and
`tekton/`; the overlay adds what differs per platform:

| | k3s / upstream (`deploy/k3s`) | OpenShift (`deploy/openshift`) |
|---|---|---|
| Namespace `ai-factory` | created by the overlay | `oc new-project ai-factory` |
| `pipeline` service account | created by the overlay | created by OpenShift Pipelines |
| Public endpoint of the listener | Traefik `Ingress`: set the host and TLS in `deploy/k3s/ingress-new-issue.yaml` | `Route`, host generated by OpenShift |

```bash
kubectl apply -k deploy/k3s          # or: oc apply -k deploy/openshift
```

Then create the secrets (section 3). [`deploy/k3s/README.md`](deploy/k3s/README.md) has the k3s steps in one place.

The EventListener runs under its own service account `issue-agent-listener`, bound to the cluster roles
that Tekton Triggers provides for listeners: `tekton-triggers-eventlistener-roles` (RoleBinding) and
`tekton-triggers-eventlistener-clusterroles` (ClusterRoleBinding). The second one is needed because the
listener reads the cluster-scoped `ClusterInterceptor` objects; without it the listener pod crash-loops
with `cannot list resource "clusterinterceptors"`.

### 6.3 Pipelines

All three event pipelines have the same shape: `print-event` in parallel with `load-factory-config`, one long task
(`prepare`, `plan` and `agent` steps), `verify` and `publish`. A `finally` task, `report-failure`,
comments on the issue or pull request when the run fails. The steps that are the same in every
pipeline are shared `Task` resources (`tekton/task-*.yaml`), referenced with `taskRef`:

| Task | Used for |
|---|---|
| `load-factory-config` | loads `.factory/factory.yaml` and the labels; as the first pod with both volumes it binds `work` and `skills` to one node (the former `fetch-skills`; skills come from the image) |
| `verify-build` | builds and tests the result, the agent fixes a red build, then reviews and fixes its own change |
| `report-failure` | comments on the issue or pull request when the run failed |

The pipelines keep only what differs: the event parameters and the `prepare`, `plan`, `agent` and
`publish` logic. Two optional parameters control `verify`: `verify-command` (default:
`mvn -B -ntp verify` when there is a `pom.xml`, `skip` disables it) and `max-fix-attempts`
(default `3`); the task's `self-review-rounds` (default `2`, `0` disables it) caps the self-review fixes. Two workspaces are volumes that every `PipelineRun` creates for itself: `skills`
(the unpacked skills) and `work` (the clone, the plan, the labels and the summary, shared by all tasks
after `load-factory-config`). Every `PipelineRun` runs under the `pipeline` service account.

The heart of `tekton/pipeline-issue-agent.yaml` (shortened):

```yaml
- name: prepare                        # holds the GitHub App key
  script: |
    bash /config/agent-home.sh /skills/opencode            # skills for both engines
    GH_TOKEN="$(bash /config/gh-app-token.sh)"; export GH_TOKEN
    gh issue view "$ISSUE_NUMBER" --json labels -q '.labels[].name' > /workspace/agent-labels
    ( umask 077; printf '%s' "$GH_TOKEN" > /workspace/gh-token )   # for the plan step's script only
    git clone --branch "$BASE_BRANCH" -- "$REPO_URL" /workspace/repo
    git switch -c "issue-${ISSUE_NUMBER}-${SLUG}"

- name: plan                           # the agent gets no token; the script posts the plan
  env: [OPENCODE_API_KEY, CLAUDE_CODE_OAUTH_TOKEN]          # from the secrets, both optional
  script: |
    PLAN_GH_TOKEN="$(cat /workspace/gh-token)"; rm -f /workspace/gh-token
    bash /config/agent-run.sh plan 15m /workspace/plan.log "Write the plan to /workspace/out/plan.md ..."
    [ -s /workspace/out/plan.md ] && GH_TOKEN="$PLAN_GH_TOKEN" gh issue comment "$ISSUE_NUMBER" --body-file /workspace/out/plan.md
    git reset -q --hard && git clean -qfd                    # planning must not leave changes behind

- name: agent                          # no GitHub credentials at all
  script: |
    AGENT_DEADLINE="$(cat /workspace/task-deadline)"; export AGENT_DEADLINE   # written by prepare
    bash /config/agent-run.sh implement 65m /workspace/agent.log "Implement this GitHub issue ... $(cat /workspace/issue.txt)"
    # the agent writes a short summary to .agent-summary.md; it is moved out of the repository
```

**Time limits.** A run has 3 hours for all its tasks (`timeouts.tasks` in the trigger templates). The task that
plans and implements (`implement-and-create-pr`, `handle-issue-comment`, `handle-pr-comment`) has a timeout of 1h25m
and `verify` 1h20m; a task without its own timeout would get Tekton's default of 1 hour. `prepare` writes a deadline
65 minutes after its start to `/workspace/task-deadline`, and `agent-run.sh` cuts every engine call to what is left
before `AGENT_DEADLINE` (and starts none with under a minute left). The agent therefore stops on its own (exit 124)
before Tekton would kill the pod, and what it changed so far still goes through verify into a draft pull request.
Waiting for an LLM slot counts against the deadline. Test: `agents/tests/agent-deadline-test.sh`.

`publish` then mints a fresh token, commits, pushes, opens the pull request (`Resolves #<issue>`),
enables auto-merge and posts the summary on the issue. The commit message and the PR title come from
`.agent-pr.txt`: the agent proposes a Conventional Commits header there (`title: feat(scope): subject`),
`/config/pr-meta.sh` validates it and falls back to `feat: implement issue #<n>`. When the agent adds
`scope: partial`, or the self-review of verify marks an acceptance criterion as not met (`- [ ] N.` in its `Acceptance criteria:` list)
(`criteria_gap` in pr-meta.sh, `CRITERIA_GATE=observe` turns that off), the body says `Refs #<issue>` and carries
`<!-- factory:partial -->`: the issue stays open and, once the PR merges, the mirror labels it `ai:needs-human` ("częściowo"), not `ai:done`. For this label the mirror also reads the description: its first reference (in the part before the first heading, else the whole text) being `Refs #N` with no closing keyword for the same issue counts as partial even without the marker (a person or tool edited it). The auto-merge gate of the review still looks only at the `factory:no-auto-merge` marker.
Issues labelled `no-auto-dispatch` start no run on opening (EventListener new-issue). Tooling often adds the label a second after the
`opened` event, so `authorize-author` also reads the labels when a webhook-started run begins (`started-by` param, default `webhook`) and
refuses the run (fail closed; the issue is parked as `ai:backlog`). A parked issue is started with `ai:queued` or `@ai`: lifting the
label alone does not start it, because the refused run keeps the fixed name `issue-agent-<id>` until the pruner removes it.

The PR description comes from `/config/pr-body.sh`: the issue link, the agent's `.agent-summary.md`
(sections *What changed and why*, *Testing*, *Known limitations*), the verify result with the
regression-test check, the self-review verdict, the plan and the engines that ran each task
(`/workspace/out/engines.txt`, written by `agent-run.sh`). Each part is capped so the body stays under
GitHub's 65536-character limit; if building it fails, the body falls back to `Resolves #<issue>` (`Refs #<issue>` plus the partial marker for a partial change).

The other two pipelines differ in what they read and where they write:

- `tekton/pipeline-issue-comment-agent.yaml`: `prepare` fetches the whole issue thread through the
  API and creates a branch per comment (`issue-<n>-<slug>-c<comment id>`). `plan` posts a plan
  only when the comment asks for a code change. `publish` opens a pull request only if files
  changed, and always replies on the issue.
- `tekton/pipeline-pr-comment-agent.yaml`: `prepare` checks that the PR is open and not from a
  fork, collects the description, comments, reviews and inline comments, adds the failed CI checks of
  the head commit (section 6.10), and clones the PR branch. `publish` pushes to that branch and replies
  on the pull request.

![Pipelines in the OpenShift console](docs/images/pipelines-in-console.png)
*PipelineRuns of the three pipelines in the `ai-factory` namespace (OpenShift Pipelines console; on k3s use `tkn` or the Tekton Dashboard).*

**Why the scripts `cd /workspace/repo` instead of using `workingDir`.** A step with
`workingDir: /workspace/repo` makes Tekton create that directory in an init container, which can run
as root. The `prepare` step runs as a normal user and then cannot clone into the root-owned directory
(`/workspace/repo/.git: Permission denied`). The steps therefore use `workingDir: /workspace` and
change into the repository themselves, so `git clone` creates the directory.

### 6.4 Trigger bindings and templates

A **TriggerBinding** copies fields from the GitHub webhook payload into parameters. The one for new
issues (`tekton/triggerbinding-new-issue.yaml`) reads `body.repository.clone_url`, `full_name` and
`default_branch`, and `body.issue.number`, `title`, `body`, `id` and `user.login`. The binding for issue
comments adds the event type (`$(header.X-Github-Event)`) and the comment (`body.comment.id`,
`user.login`, `body`). The two pull request bindings read `body.pull_request.number`, `title` and
`head.ref`, and take the author and text from `body.comment` (review comment) or `body.review` (review). Both name the
run after the review (`pr-comment-agent-r<review id>`, from `body.comment.pull_request_review_id` for an inline comment), so
one review with several inline comments starts one run. A review without a summary gets a placeholder text from a CEL
overlay (`extensions.review_body`).

A **TriggerTemplate** turns those parameters into a `PipelineRun` with a fixed name, the global
timeouts, `taskRunTemplate.serviceAccountName: pipeline` and two `volumeClaimTemplate` workspaces
(1 GiB `skills`, 10 GiB `work`).

### 6.5 EventListener and public endpoint

The **EventListener** (`tekton/eventlistener-new-issue.yaml`) is the single entry point. Every
trigger first verifies the webhook signature (`github` interceptor with `github-webhook-secret`) and
then filters with CEL (`cel` interceptor). Only events that pass both reach a binding and a template.
Tekton Triggers creates the service `el-new-issue` (port `http-listener`) for it.

That service is published over HTTPS by `deploy/k3s/ingress-new-issue.yaml` (Traefik) or
`deploy/openshift/route-new-issue.yaml` (Route). Its URL is the payload URL of the GitHub webhook
(section 7).

### 6.6 How events become pipeline runs

The `new-issue` EventListener has eight triggers (plus two internal events of the factory). Each verifies the webhook signature with the
`github-webhook-secret` secret, filters with CEL, and then maps the payload with a binding.

| Trigger | GitHub event | CEL filter (all conditions) | Template, pipeline |
|---|---|---|---|
| `new-issue` | `issues` | action `opened`, issue **without** the `manual` or `requirements` label, repository on the automatic list (`Majowka/ai-software-factory`, `Majowka/mesh-manager`, `Majowka/infrastructure`; other repositories start runs with `@ai` comments only) | `new-issue`, `issue-agent` |
| `issue-comment` | `issue_comment` | action `created`, issue open, **not a pull request**, not a bot, **body starts with `@ai`, but not `@ai triage`** | `issue-comment`, `issue-comment-agent` |
| `issue-triage` | `issue_comment` | action `created`, issue open, **not a pull request**, not a bot, **body is `@ai triage` (optionally followed by answers or instructions)** | `triage`, `triage-agent` |
| `pr-review-comment` | `pull_request_review_comment` | action `created`, PR open, not a bot, **body starts with `@ai`** (other inline comments reach the agent through their review) | `pr-comment`, `pr-comment-agent` |
| `pr-review` | `pull_request_review` | action `submitted`, PR open, not a bot, **body starts with `@ai`**, or **PR opened by the factory** (author is a bot, branch `issue-*`) and the review is **not an approval** (an approval only when its body mentions `@ai`); a review without a summary counts | `pr-comment`, `pr-comment-agent` |
| `pr-conversation-comment` | `issue_comment` | action `created`, open **pull request** (any author), not a bot, **body starts with `@ai`, but not `@ai review`** | `pr-comment`, `pr-comment-agent` |
| `pr-review-request` | `issue_comment` | action `created`, open **pull request** (any author, also humans), not a bot, **body is `@ai review` (optionally followed by a focus)** | `pr-review`, `pr-review-agent` |
| `pr-auto-review` | `pull_request` | action `opened`, `ready_for_review` or `synchronize`, PR open and **not a draft**, author is a person (not a bot), head in the **same repository** (no fork), base is the default branch. Only repositories in `REVIEW_AUTO_REPOS` (relay variable and `review.env`, empty in the code; `review.env` lists `Majowka/infrastructure` since 2026-11-30 (observation)). Mode `observe`; the review is **posted** when `REVIEW_AUTO_PUBLISH=1` (`review.env`, on since 2026-11-30), else only logged | `pr-review`, `pr-review-agent` (mode `observe`) |
| `ci-failure` | `check_suite` | action `completed`, conclusion `failure`, `timed_out` or `startup_failure`, belongs to a pull request of the same repository, branch `issue-*`, `renovate/*` or `dependabot/*` (PR author: factory bot, `renovate[bot]` or `dependabot[bot]`; the attempt limit is checked in `prepare`) | `ci-fix`, `pr-comment-agent` (mode `ci-fix`) |

**Automatic review, observation (`pr-auto-review`).** The webhook relay (`REVIEW_AUTO_REPOS` in `workers/github-openbot-relay`) forwards these `pull_request` events only for the listed repositories, and `prepare` checks `REVIEW_AUTO_REPOS` of `review.env` again (`Majowka/infrastructure`). The run is named `pr-review-agent-obs-<repo id>-<pr>-<head 12>`: a redelivery or a second event for the same commit (`opened`, then `ready_for_review`) is the same run. The author of the pull request must pass `authorize-author` (write access). Mode `observe` reviews like `@ai review`, but with `REVIEW_AUTO_PUBLISH!=1` it writes **nothing** to GitHub: no review, comment, reaction, advice comment, approval, auto-merge, fix round or failure comment. `review-publish.sh` prints one `observe:` line (verdict, blockers, majors, findings, approve-gate class, what it would have posted) into the log of the run and the same facts into the field `observe` of the run log entry (result `observe` of the publish task). Observe runs are invisible to reconcile, run-status and the task claim of run-dispatcher: no label, card, status comment, Lease or outcome comes from them. One exception: `report-failure` runs for them too, without a comment, and decides a resume only for an infrastructure failure (`pod-start`, `evicted`, `image-pull`, `network`; 30 s after a pod start) of a pull request that is still open and still at the reviewed head (the head 12 characters in the run name, `run_head12`; checked by `report-failure` and again by `resume.sh` when it creates the resume, an unreadable pull request is not an open one); the review of a gate-verified pin approves into auto-merge (asf#848), so one lost to a pod that could not start must be repeated. Other classes (the model's limits, a failed review) are not resumed. Repositories of `FACTORY_REPO_IDS` (ai-software-factory, mesh-manager) reach the factory through the relay route `handleFactory` instead (since 2026-12-09 for pull requests of people in `REVIEW_AUTO_REPOS`; diffs over `REVIEW_AUTO_MAX_LINES` = 5000 are skipped). The runs count as automatic reviews of run-dispatcher (switch `review`: newest per pull request, 3 per day, debounce, low priority). With `REVIEW_AUTO_PUBLISH=1` (`review.env`) `review-publish.sh` posts the review like `@ai review` does (comment, **request changes** for a blocker, class B advice comment, older reviews of the factory superseded) under the header "Automatic review of this pull request"; it never changes auto-merge and starts no fix round, and approves only where `REVIEW_APPROVE_REPOS` allows (empty). Without it nothing is posted. Approving is a separate step and stays off. `agents/tests/trigger-filter-test.sh` and `review-gate-test.sh` cover the filter and the mode.

Each `PipelineRun` gets its own volumes (`volumeClaimTemplate`): 1 GiB for the skills workspace and
10 GiB for the work workspace (the clone and the Maven cache). The only Tekton timeouts are
global, set in the TriggerTemplates: 3 hours for all tasks together and 15 minutes reserved for
`finally`, so the failure comment can still be posted. The steps bound themselves with timeouts passed
to `agent-run.sh` (agent 3 h, planning 15 min, each fix 15 min) and in their scripts (each build 20 min,
and a 45 minute budget for the whole fix loop).

The name of a `PipelineRun` is fixed and built from the event: `issue-agent-<issue id>`,
`issue-comment-agent-<comment id>` and `pr-comment-agent-<c|r><comment or review id>`. GitHub
redelivers a webhook after a timeout or on request, and Tekton refuses a second run with the same
name, so one event never produces two pull requests. To run an event again on purpose, delete the
old `PipelineRun` and redeliver the webhook.

To limit how many runs work at the same time, apply `tekton/resourcequota-agents.yaml` (optional; it is
commented out in `tekton/kustomization.yaml`). It caps the pods in the `ai-factory` namespace, and Tekton
keeps the extra TaskRuns waiting instead of failing them. The waiting time counts against the timeout.
With hosted models this also caps how much of your subscription limits parallel runs can use.

### 6.7 What a run does

1. **`print-event`**: prints the key facts of the event to the log.
2. **`load-factory-config`** (in parallel with `print-event`): loads the factory configuration and binds the `skills` and `work` volumes to one node; pulls nothing. In `pr-comment-agent` the clone in `prepare` runs in the background while the CI logs and the conversation are fetched.
3. **`prepare`**: mints a GitHub App installation token, saves the labels of the issue or PR (they can
   choose the engine), fetches the issue or PR conversation, installs the skills for both engines,
   clones the repository and creates the working branch. This is the only step besides `publish` that
   holds the GitHub App private key.
4. **`plan`**: the agent (task `PLAN`) decides whether code changes are needed. If so, it writes a
   checklist (`- [ ] ...`) to `/workspace/out/plan.md`, and the script posts it as a comment on the issue
   or pull request. Questions are not planned (`issue-agent` always plans, because a new issue is always
   a task). In `pr-comment-agent` review remarks are not taken blindly: both steps load the
   `review-triage` skill from the image, each remark is checked against the code and the plan
   has a `Not doing` section with the reasons for rejected or partly accepted points. The `agent` step
   implements only the checklist and its summary says, point by point, what was and was not done.
5. **`agent`**: the agent (task `IMPLEMENT`) implements the change, following the plan and the
   repository's `AGENTS.md`. It writes a short summary to `.agent-summary.md`. It has 3 hours.
6. **`verify`** (its own task): builds and tests the result (the script is in the `verify-build` Task). If
   the build fails, the agent (task `FIX`) gets the end of the log and fixes the code, up to
   `max-fix-attempts` times. A green build then gets a **self-review** (task `REVIEW`, at most 6 minutes and 15 tool calls, no test runs): the agent reads
   its own diff against the task, looking for a symptom fixed instead of the root cause, broken error or
   rollback paths and tests that would pass with the bug. Only numbered remarks marked `[blocker]` or `[major]`, each tied to a concrete failing case, count; style and other minor points go under `Notes:` and do not trigger a fix. Remarks that need a change go back to the agent
   (task `FIX`) and the build and review run again, up to `self-review-rounds` (2) fix rounds, then a last review that only reports; all of it
   within 50 minutes (no new phase starts later; every agent call stops 65 minutes after the start of verify, 15 minutes
   before the 1h20m timeout of the task). The step never fails: it leaves a note with the result, and a blocker the last
   review still reports keeps the pull request a draft. A self-review cut off without a verdict turns auto-merge off.
   **Bug issues** (label `bug`, `type: bug`, `kind/bug`, `defect` or `regression`, see `regression-test.sh` in
   `agent-config`): the plan and the agent are told to find the root cause and write a regression test first, and
   name the command that runs it in `.agent-regression-test.txt`. On a green build `verify` runs that command with
   the change (must pass) and on the base commit with only the new test files copied in (must fail), with the verify script's Python virtualenv (`~/.cache/verify-venv/<repo>`) first on `PATH`. Otherwise the
   agent gets up to two rounds to fix the test; a bug fix without a valid regression test is opened as a draft.
   `pr-comment-agent` turns the check off (`regression-test: off`).
   **CI gates** (`verify--majowka--mesh-manager.sh`): the verify script of Majowka/mesh-manager is a small copy of its CI.
   Each gate runs only when the change touches its paths: `base-sync` (a new migration: the change moves onto the
   newest base branch and the Alembic heads are counted, so a `down_revision` fork shows up here), `guards` (always:
   shard coverage guard, root guard tests with the generated-docs drift check), `go` (`bridge-go/`: go vet, golangci-lint,
   `go test -race` and the openwrt tag), `bridge` (`bridge/`: flake8, Bandit, bridge unit tests), `alembic`
   (migrations or models: `upgrade head` + `alembic check` on the shared `verify-postgres` TimescaleDB) and `backend`
   (`backend/`: API contract and the four unit shards). The table of results (`/workspace/out/ci-gates.md`) goes to
   the self-review prompt and to the pull request description. Integration shards, MQTT, QEMU, image builds and smoke
   stay in their CI. Known failures of their CI that a change cannot fix (`ci-known--<owner>--<repo>.txt`) are marked
   as such in the CI failure report. For every repository, `stub-scan.sh` (`STUB_SCAN=observe`, never fails) scans the added
   lines of Go, Python and TypeScript files outside tests for leftover stubs (`TODO: implement`, "not implemented" thrown,
   `NotImplementedError`, `pass  # TODO`, mock libraries in production code) in seconds; the findings go to the self-review
   prompt and to the verify note (`/workspace/out/stub-scan.md`).
7. **`publish`** (its own task): mints a fresh token, commits and pushes. The issue pipelines also open a
   pull request and ask for the independent review, which enables auto-merge (section 6.14); `pr-comment-agent` pushes to the existing PR branch. The agent's
   summary is then posted as a comment, preceded by the verification result. If the build stays
   red, the pull request is opened as a **draft**, auto-merge is not enabled and the comment
   contains the end of the build log.
8. **`report-failure`** (`finally`): only when the run failed or timed out. Comments on the issue
   or pull request with the name of the `PipelineRun` and how to read its logs, so a failure is
   not silent. When the cause looks transient, it says that the run will be
   resumed by itself (see "Auto-resume" in 6.12).

![A PipelineRun in the OpenShift console](docs/images/pipelinerun-graph.png)
*A finished `issue-agent` run: `print-event`, `fetch-skills` and `implement-and-create-pr`.*

### 6.8 Security model

- No agent step has **GitHub credentials**. Committing, pushing, any `gh` command and web access are
  denied in `opencode.json` and `claude-settings.json`. The `plan` step's script holds a one-hour
  installation token (not the private key) only to post the plan after the agent has finished; the
  agent process never sees it.
- A fresh token is minted in `publish`, because an agent run can exceed the one-hour token lifetime.
- The agent steps hold the model credentials of the engines (`OPENCODE_API_KEY`,
  `CLAUDE_CODE_OAUTH_TOKEN`). The agent has a broad `bash` permission, so treat them as readable by the
  agent: a prompt injection in an issue could try to leak them. Keep them scoped to this use, watch the
  usage, and rotate them if in doubt.
- Only accounts with `write` permission or more on the repository (and the GitHub App, for the task
  issues of the requirements agent) get past the `authorize` task, and only they can set the `engine` labels. Bot events are
  ignored in the comment and review flows, and pull requests from forks are rejected. The App's own
  login is the `bot-login` parameter of `task-authorize-author.yaml`: change it if your App has another name.
- Issue and comment text is untrusted input that reaches the model, and with hosted engines code and
  issue text leave the cluster to the provider of the engine. Keep the pods free of cluster credentials,
  and consider a `NetworkPolicy` that limits egress to GitHub, the model providers and your Maven
  repositories.

### 6.9 Requirements agent (issues with the `requirements` label)

A requirements issue is turned into task issues by a scheduled scan, not by a webhook. The task issues then
run through the normal `issue-agent` flow. Nothing is stored outside GitHub.

```
CronJob requirements-scan (every hour, no AI)
   for each open issue labeled `requirements`:
      edited or never analyzed ........ analyze  (agent compares requirements and code, plans the missing tasks)
      a task became ready ............. release  (no agent, creates the task issues whose dependencies are done)
      every task done, not reviewed ... review   (agent looks for gaps; nothing missing: the issue is closed)
   └─► PipelineRun requirements-agent:  analyze (prepare + agent) ─► create-issues ─► finally report-failure
```

- **Who may ask (#76).** An issue form applies `requirements` without any permission, so the scan starts a run only
  when the person who applied the label last (issue timeline) has `write`; when the bot applied it (triage of a size L
  issue), the person is the `actor` in the bot's spec-meta comment. Otherwise the issue gets one comment and nothing
  runs. The run carries the actor (param `actor`, annotation `ai-factory/actor`); `create-issues` checks it again and
  writes `<!-- ai-factory:actor {"actor": "<login>", "from": "<repo>#<n>"} -->` into every task issue. The `authorize`
  task of a task issue's runs authorizes that actor instead of the bot; a marker in an issue the bot did not write is
  ignored.
- **State** is a comment of the bot on the requirements issue: a table with the status of every task, plus the plan
  (task text and dependencies) in a hidden marker together with a hash of the requirements text. Task issues carry the
  label `req-<number>` and a marker `<!-- requirements:<number>:<task id> -->`.
- **Order.** The agent writes tasks with `depends_on`. `create-issues` only creates a task when every dependency is
  closed (so the agent starts from a `master` that contains the result), and never more than `max-open` (default 2) task
  issues open at a time. Task issues are not labeled `manual`, so `new-issue` starts an agent for each of them.
- **Engine.** The analysis is task `REQUIREMENTS`. Task issues inherit the `engine...` labels of the requirements issue,
  so one label on the requirements issue routes all of its tasks.
- **No repeated analysis.** The PipelineRun name is derived from the state (mode, hash, task counts), so the same state
  never starts a second run. A failed run is therefore not retried by itself: delete the PipelineRun, or edit the
  requirements issue. The agent only plans what is missing: tasks already created are passed to it and are not repeated.
- **Skill.** `agents/skills/requirements/SKILL.md` is mounted from the ConfigMap `requirements-skill` and copied to the
  skills directories of both engines by the `prepare` step. The agent has no GitHub credentials; only `create-issues`
  holds the App key and validates `issues.json` (schema, unique ids, known dependencies, no cycles, at most 15 tasks)
  before anything is created.
- **First draft early.** The prompt tells the agent to write a first draft of `issues.json` within a few tool calls and
  to refine it afterwards, so a slow or cut-off answer still leaves a valid file.
- **The scan needs no `kubectl`.** The CronJob creates the `PipelineRun` with `curl` against the Kubernetes API using its
  service account token. Set `REPOS` in `tekton/cronjob-requirements-scan.yaml` first (default: the showcase repository).
- **Running it on demand or pausing it.** `kubectl create job --from=cronjob/requirements-scan scan-now -n ai-factory` runs a
  scan immediately (delete the job before the next one). Set `suspend: true` on the CronJob to stop the schedule; manual
  jobs still work while it is suspended.
- **Limits.** Editing a requirement adds tasks but does not change tasks that already exist. The state comment must
  stay under the 65536-character comment limit.

### 6.10 CI logs for the agent

**Logs on every PR run.** The `prepare` step of `pr-comment-agent` lists the check runs of the PR head
commit with `ci-failures.sh` and, for each failed one (the latest run per check name), writes the
annotations and the last 150 lines of the log to `/workspace/ci-failures.md`: the job log for GitHub
Actions, the check output for other apps, plus failed commit statuses. The report is appended to the PR
conversation the `plan` and `agent` steps see, so a review such as "fix the build" works without pasting
logs. Only `prepare` uses the GitHub App token; the agent sees the text, never the token. Without the
Checks / Actions / Commit statuses permissions the report is just shorter (the step does not fail).

**Automatic fix (optional).** The `ci-failure` trigger starts `pr-comment-agent` with `mode=ci-fix`
when a check suite of a pull request fails. `prepare` then does nothing unless the PR was opened by
`klaudiuszai[bot]`, the failed commit is still the PR head and fewer than `max-ci-fix-attempts` (2)
automatic attempts were made on the PR. It waits up to 15 minutes for the other checks of the commit,
skips the plan, runs the agent as task `CI_FIX` and `publish` posts the reply with the marker
`<!-- factory:ci-fix -->` that counts the attempts. After the last attempt the bot says once that it
stopped. One `PipelineRun` per commit (`pr-ci-fix-<sha>`), so several failed workflows of one commit do
not start several fixes. To turn it on, the GitHub App needs the permissions above and the Check suite
event, and the webhook relay must forward `check_suite`.

### 6.11 Cleaning up finished runs

Every run gets its own `work` PVC (and `skills`, where used) from a `volumeClaimTemplate`. Tekton removes such a
PVC only together with its PipelineRun, and plain Tekton never deletes PipelineRuns, so without cleanup the runs and
their volumes pile up until the nodes run out of disk (on k3s, `local-path` keeps the data on the node's own disk
and does not enforce the requested size, so the `storage` request does not limit what a run writes).

The `run-pruner` CronJob (`tekton/cronjob-run-pruner.yaml`, every 15 minutes, no AI) deletes the runs that finished
more than `RUN_KEEP_HOURS` (3) ago (succeeded runs: `RUN_KEEP_SUCCEEDED_MINUTES`, 30, they are never resumed), except the `KEEP_LAST` (10) newest finished ones, with background propagation, so
their TaskRuns, pods, logs and PVCs go too. Deleting only the PVCs is not enough: the pods of the finished TaskRuns
still name them, so the `kubernetes.io/pvc-protection` finalizer keeps them (and the data on the node) in
`Terminating` until the pods are gone.

A finished run whose pod is still `Running` or `Pending` after `RUN_STUCK_POD_MINUTES` (60, above `RUN_RESUME_MAX_WAIT` plus a reconcile tick, so a failed run still gets its auto-resume, which copies the original run) is deleted without waiting for `RUN_KEEP_HOURS` or the
`KEEP_LAST` window, once it is in the run log and reconciled (the log grace stays the normal one). Reason: Tekton 1.6 marks a TaskRun with
`CreateContainerConfigError` Failed at once and never stops its pod, whose last step waits for the ready annotation for ever (mm 8729:
`record-run` pod Running 69 min). Such a run holds no lease, the dispatcher reads `completionTime`.

The API server may throttle the pruner (HTTP 429), most of all when the nodes are under pressure, so every call
is retried with backoff (honouring `Retry-After`), the run list is read in pages of 20 and deletes are spaced out.

Runs still in progress (no `completionTime`) are never touched. `DRY_RUN=true` only prints what would be deleted.
Run it on demand with `kubectl create job --from=cronjob/run-pruner prune-now -n <namespace>`.

**Run log.** Deleting a run deletes its logs, so before that the pruner keeps one JSON object per finished run in an
S3 bucket (Cloudflare R2): `RUN_LOG_URL` (`https://<account>.r2.cloudflarestorage.com/<bucket>`, empty = no log),
object `runs/<yyyy>/<mm>/<dd>/<uid>.json` (UTC day the run finished), signed with the S3 key from the Secret
`factory-run-log` (`access-key-id`, `secret-access-key`; an R2 API token with Object Read & Write on that bucket only).
An entry holds the pipeline, repository, issue or PR number, author, times (`queued_s` waiting for the dispatcher,
`duration_s`), the result (`succeeded`, `skipped`, `failed`, `timeout`, `cancelled`, `unauthorized`), every task's
outcome and time, every agent task with the engine routing chose, the engines that actually ran (a fallback adds one),
the fallback reason, exit code and time, `claude` (tasks and seconds on the Claude subscription), and the pull request
opened or the commit pushed. The agents' side comes from `agent-run.sh` (`/workspace/out/agent-tasks.jsonl`) through
the `record-run` finally task of every pipeline (result `summary`); the rest from the PipelineRun and its TaskRuns.
The fields are described in `run-log.sh` in `agent-config`.

**Token usage.** `agent-run.sh` records the tokens of every agent task: Claude Code runs with `--output-format json` (its
`usage` and `total_cost_usd`; the answer still goes to the log), OpenCode's tokens are read from its session database
(`opencode db`, the assistant messages since the call started, sub-agents included). `tok` on the task's line in
`agent-tasks.jsonl` has `i` input, `o` output, `r` reasoning, `cr` cache read, `cw` cache write, `t` the sum of the five, `usd`
the cost the engine reports (for a Claude subscription a list price, not a bill). Every post of the factory ends with a
footer (`usage-footer.sh`): the plan comment (plan), the pull request description and the issue / PR reply (everything
since the plan), the review (review) and the questions of the plan step. The visible text of the pull request description lists
every phase of the run (plan included). The hidden `<!-- ai-factory:usage {...} -->` marker carries the sums of the tasks that
no earlier post reported (`t`, `usd`, `tasks`: a task counts once when markers are summed); in the publish post `run` has the
whole run (plan included), for tools that want the cost of the pull request. The run log entry has `tokens` for the whole run;
`run_log_usage <entries> [repo [issue]]` (run-log.sh) sums them per issue with its pull requests, reviews and fix rounds.
When a later run refreshes the description (`pr_body_refresh`), `usage_footer_total` (usage-footer-total.sh) rebuilds the footer
as the sum of all runs on the pull request, one entry per run; the marker then has `runs: [{id, t, s, usd, tasks}]` and `run`
with the totals. The status comment (render.jq) shows the wait before a stage ("waited 28 min for a pod or slot") and, in the
heading of an ended run, working and waiting time: working + waiting = the total.
The status comment of an issue / PR (run-status) ends with the running total of tokens of the task: every finished run adds its `tokens`, and the total lives in the comment (hidden `<!-- ai-factory:usage-total {...} -->`), so it survives restarts and the pruner. Tokens of a task whose engine was killed (timeout) are not known. The spec comment of `@ai triage` has no footer: the
workers parse it.

A run in the log gets the annotation `ai-factory/run-log` (its object key); a pass writes every finished run that is
not in it yet, so a run is in the log about 15 minutes after it ends. Writing a run again overwrites the same object.
With the log on, the pruner deletes only runs that are in the log, or `LOG_GRACE_HOURS` (2) after they would have been
deleted, so an outage of the bucket cannot fill the disks; such a run is reported in the job log. The log names
repositories, issues and authors: keep the bucket private.

### 6.12 Queues: runs and LLM calls

Two queues keep the factory from starting more work than the cluster and the model providers take.

**Runs.** The trigger templates and the requirements scan create every PipelineRun with `status: PipelineRunPending`.
Tekton does not start such a run: no pods, no PVCs, and its timeouts do not tick yet. The `run-dispatcher` Deployment
(`tekton/deployment-run-dispatcher.yaml`, no AI) checks every `POLL_SECONDS` (10) how many runs are active (started,
not finished) and starts the oldest waiting ones, until `MAX_ACTIVE` (9) are active. A newer waiting comment run of a
pull request that already has a waiting one is deleted (folded): the older one has not started yet and reads the whole
PR conversation when it starts. `@ai fix` requests and ci-fix runs are never folded.

**One run per task.** A task is an issue; a pull request belongs to the task of its issue (its branch `issue-<nr>-...`,
or the first `Closes / Fixes / Resolves #<nr>` of its description; only a pull request from the same repository, not a
fork, by a bot or an author with write access; the container `reconcile` maps it, a PR run waits up to `TASK_MAP_WAIT`
(180) seconds for that, then counts as its own task). Before it starts a run, the dispatcher takes
the task's Lease `task-<repo>-<nr>-<hash>` (`agents/reconcile/task-lease.sh`: create, or update at the read
`resourceVersion`, so a conflict means taken) with the run as `holderIdentity`, and gives it back when the run ended or
is gone. A waiting run of a held task stays waiting: a comment on the issue, a review of its PR, a ci-fix or a resume
never run next to another run of the same task. A holder whose run is missing from the listing keeps the task for
`TASK_LEASE_MISSING_SECONDS` (15 min) before it is given back, and a Lease held longer than the pipeline timeout + 15 min
(`TASK_LEASE_STALE_SECONDS`, 3h30m) is given back whatever its run shows. Runs that were already active when the Leases came take theirs in the
first round. The Lease also counts the task's automatic resumes (annotation `ai-factory/resumes`): at most
`RUN_RESUME_MAX` (2) over all its runs, each resumed run counted once (annotation `ai-factory/resumed-runs`) and taken
back when it could not be created. A resume after a used-up usage limit is not counted (see Auto-resume). A Lease without a holder and without runs is deleted after 30 days
(`TASK_LEASE_IDLE_SECONDS`) only when its task is `ai:done` or `ai:backlog` (annotation `ai-factory/mirror`), and its
resume count starts over; a task in `ai:needs-human`, `ai:review`, `ai:merge` or any other state keeps its Lease (outcome,
human move, accepted SHA, budget and resumes live there). A started run gets label `ai-factory/task` (the Lease
name) and annotation `ai-factory/task` (`<repo>#<nr>`). The switch `lease` (see below; `enforce` since 2026-11-30) in `observe` takes and counts the
Leases but starts runs by the old rule (one `pr-comment-agent` run per pull request) and only logs a resume over the
budget; `enforce` applies both.

**Limits of automatic reviews (switch `review`).** Of the automatic review runs (`pr-review-agent`, `mode=auto` or `observe`) of one pull request only the newest counts: run-dispatcher deletes an older waiting one and cancels an older active one (a push made its head commit old). A waiting one starts after `REVIEW_DEBOUNCE_SECONDS` (60 in the Deployment), never while an engine is used up (`llm-block`), and after every other waiting run. At most `REVIEW_MAX_PER_DAY` (3) of them start per pull request in `REVIEW_WINDOW_SECONDS` (24 h), counted in annotation `ai-factory/review-starts` of the Lease of the pull request; a run over the limit is deleted, so the pull request is left to a person (no auto-merge). `@ai review` by a person is counted but never limited or superseded.

**An automatic review waits for the finished CI (`REVIEW_WAIT_CI`, `on` in both containers of the Deployment; `off` = as before).** 2026-12-22: 81% of the automatic reviews of 24 h started while the CI of their commit was still running and 40% of the pull requests got a second or third review. The reconcile container (`review-ci.sh`, `review_ci_tick`) marks a waiting automatic review run `ai-factory/ci-state=ok` once the required checks of its head commit (`REVIEW_REQUIRED_CHECKS` of the repository; without a list: all checks and the combined status) are finished and not failed (a re-run that is queued counts as running), or after `REVIEW_CI_NONE_SECONDS` (180 s) when the commit has no CI at all; a repository outside the narrow token of reconcile (`FACTORY_REPOS`, gitops) is marked at once. run-dispatcher starts the run only when it carries the mark, or after `REVIEW_CI_WAIT_SECONDS` (1800 s) at the latest (a check that never ends cannot hold a review back for good). The review waits only for `REVIEW_WAIT_CHECKS` of the repository (a quick subset, `review.env`; mesh-manager: Detect Contract, Frontend, Smoke, Release; without a list the required checks), while a failed required check (`REVIEW_REQUIRED_CHECKS`, 35% of the CI runs of mesh-manager) marks the run `ai-factory/ci-state=red` (`REVIEW_CI_RED_SKIP=on`, log line `review-ci: <run>: CI of <sha> is red (<check>), the review is skipped ...`, one per skipped review: count them): such a review does not start at the 1800 s cap, because the ci-fix pushes a new commit and the newer review supersedes it; a re-run of the check on the same commit takes the red mark away: while it is queued or in progress the check no longer counts as failed, so the review starts when the checks it waits for (`REVIEW_WAIT_CHECKS`) are green (otherwise the ordinary 1800 s cap applies) and then runs on the CI as it is at that moment; a run that got an early ok (quick checks green, still waiting for a slot) is looked at again and turns red when a required check fails; switching `REVIEW_CI_RED_SKIP` off removes the red marks; after `REVIEW_CI_RED_HOLD_SECONDS` (21600) a red run starts anyway. A repository without a required list never gets red (a failed check there is an ordinary wait). `@ai review` by a person is never gated. The state of a commit is cached for 60 s and nothing is asked while the GitHub backoff runs.

**A person's request goes before an automatic review; a queued run says why.** A waiting `@ai fix`, ci-fix or conflict run (a `pr-comment-agent` run that is not a plain comment) takes precedence over an automatic review (`mode=auto` or `observe`) of the same pull request or task: run-dispatcher deletes the waiting review or cancels the active one (trace `preempted` in `ai-factory/review-dropped` of the Lease), because the fix pushes a new head and the review would hold the task Lease meanwhile (mm PR 8307: 20 min Pending). `@ai review` by a person is never stopped. A run that still waits 90 s after it was requested gets one comment with the reason (`queue-note.sh` in reconcile): behind which run, or for a free slot or model engine (annotation `ai-factory/queue-noted` of the Lease; `QUEUE_NOTE=0` turns it off).

**`@ai review` of a person: eyes within seconds, one request at a time.** `review-seen.sh` (reconcile, own 3 s loop, own state directory) reacts with `eyes` to the comment of a waiting or running `pr-review-agent-<comment id>` run as soon as the run exists, and marks it (annotation `ai-factory/seen`), so the sign no longer waits for the pod of the `prepare` step (before: median 62 s, p90 246 s, max 1865 s, 2026-12-27; the pipeline still reacts, GitHub answers 200 for a second reaction). A manual review that still waits 15 s (`REVIEW_QUEUE_NOTE_AFTER`) gets the queue note of `queue-note.sh` (scope `manual`; the main tick keeps the other runs, 90 s). When a person asks again before the earlier request has started, run-dispatcher deletes the waiting older run (never an active one) when the newer one is for the same pull request and the older focus text is empty or contained in the newer one (`@ai review check X` is kept unless the newer request contains it); reconcile says it once on the pull request (`review-drop.sh`, annotation `ai-factory/review-replaced-noted`). An older request that already runs is cancelled (`CancelledRunFinally`) only when a newer request of a person with write access waits for the same pull request, contains the older focus text, the older run has not started its `publish` task, and its `prepare` result `head-sha` is no longer the head of the pull request (`review_stale_tick`, only with the `review` switch on enforce, only in `REVIEW_STALE_REPOS`, default `FACTORY_REPOS`: gitops has the token for the reaction only; the requester is told, `review-drop.sh` kind `stale`; the one-pod `stateless-review` layout has no `prepare` task, so nothing is cancelled there; the same commit is never interrupted; infrastructure#2506 and #2458, 2026-12-28: 6 and 4 minutes of a review of old code). Switches: `REVIEW_SEEN=0`, `MANUAL_REVIEW_SUPERSEDE=off`, `REVIEW_DROP_NOTE=0`, `REVIEW_STALE_CANCEL=off`; the dispatcher honours the `review` switch (observe only logs). A manual review of a repository that only has the token for the reaction (`REVIEW_SEEN_REPOS` without `FACTORY_REPOS`, ans_playbooks) is cancelled when its pull request is closed (`review_closed_tick`, one GitHub read per run at most every `REVIEW_CLOSED_EVERY` (60 s), only with the `cancel` switch on enforce, `REVIEW_CLOSED_CANCEL=off` turns it off; the main tick does not look at these repositories; ans_playbooks#501 and #502, 2026-12-28: 17 and 32 minutes of review after the close). Indicator: first sign p90 under 15 s, request to end p90 under 6 min on manual reviews of 24 h.

**Switches, heartbeat, write budget.** ConfigMap `reconcile-mode` (`agents/reconcile/reconcile-mode.yaml`, mounted
into both containers, read on every tick, so a change needs no restart) has one switch per feature of the task
reconciler: `cancel` (stop runs of closed tasks, default `enforce`), `lease` (one run per task, `enforce`), `mirror`,
`input`, `wake` and `sync` (`enforce` since 2026-11-30), `review` (automatic review runs, see the next paragraph). Each is `off`, `observe` (logs the decision of `enforce`, writes nothing) or
`enforce`; rollback of a step = its switch to `off`. Every tick `reconcile` updates Lease `reconcile-heartbeat`:
`ai-factory/last-tick`, `last-ok` (the last complete tick), `rate-remaining`, `writes-last-hour`, `tick-seconds` and
the switches. Every GitHub write of the reconciler goes through one budget (`agents/reconcile/gh-budget.sh`, counter on
the shared volume): 300 an hour (of 400 for the factory; 100 stay for the agents' own writes, which it cannot see) and
70 a minute, 1 s apart, none while GitHub asked to wait (403 / 429, `Retry-After`) or while fewer than 500 rate limit
points remain.

**State labels (mirror).** With the switch `mirror` (`enforce` in `agents/reconcile/reconcile-mode.yaml`) `reconcile` keeps exactly one state label on
every task's issue and its pull request (`agents/reconcile/mirror.sh`): `ai:working` (a released run works), `ai:queued` (a run waits: PipelineRunPending without a free slot,
`not-before`, a resume is due, or an engine's used-up limit), `ai:review` (open pull request), `ai:merge`
(auto-merge on, or a clean factory review waiting for a person to merge, Powód "czeka na merge człowieka"), `ai:done` (closed as completed or merged; not planned / duplicate: "anulowane"), `ai:needs-human`
(questions, a failure without a resume, a cancelled run, or the pull request closed without a merge; entering it posts
a new comment with a transition marker and assigns `NEEDS_HUMAN_ASSIGNEE`, and once a day a digest of these tasks is a NEW issue "Daily Digest <date>"
(in the repository of `NEEDS_HUMAN_DIGEST_ISSUE`, which seeds the first previous digest; the number of the last one is kept on the
heartbeat Lease): tasks still waiting from the previous digest are marked, the previous digest gets a pointer and is closed; the list is split into "Wymaga człowieka" and "Błędy fabryki" (a failed run, a review with changes no run works on), and a person is mentioned only when the first is not empty). People own `ai:backlog`, `ai:triage` and `ai:queued`: a state a person set (input,
below) wins until a run of the task is requested after it, and a description changed after `ai:queued` accepted it
sends the task back to `ai:triage` ("opis zmieniony"). A transition is written only when the wanted label held for 30 s
(`ai:backlog` and `ai:done` at once), as one GraphQL request with
all its label mutations, within the write budget, after the intent went to the task Lease and the issue's labels were
read again; its writes go to `/shared/mirror-echo.log` (for the input step). New tasks are adopted 20 a tick. `observe`
logs each transition it would write.

**Wake-ups.** Trigger `wake` of the EventListener turns `issues` / `pull_request` events that may change a task
(closed, reopened, labeled, unlabeled, auto-merge) into a ConfigMap `wake-<delivery id>`
(TriggerTemplate `wake`, one per signed delivery, only the listener's service account may create them) carrying only the
delivery id. With the switch `wake` on, `reconcile` checks them every 5 s and reads each delivery from
the App's webhook deliveries (`/app/hook/deliveries`, App JWT): event, task and actor come from GitHub only, so a forged
wake-up changes nothing. A wake-up is deleted once GitHub answered for it (no answer: kept and asked again). `enforce` starts the next tick at once; `observe` only logs. Wake-ups older than 10 minutes are
deleted whatever the switch; the 60 s tick (conditional REST requests) covers anything missed.

**State label as input.** With the switch `input` (`enforce` in this checkout; needs `wake` on) `reconcile` acts on the `labeled`
deliveries the wake-ups logged (`agents/reconcile/input.sh`), so the actor is GitHub's, never a ConfigMap's; a change
seen only by polling starts nothing. People own `ai:backlog`, `ai:triage` and `ai:queued` (and closing):
- `ai:queued` by someone with write on the task's repository: one waiting `issue-agent` run from TriggerTemplate
  `new-issue` (the same run a new issue starts, `issue-author` = the actor, annotation `ai-factory/actor`), unless a run of
  the task waits or works; the title and description hash is recorded as accepted (`ai-factory/accepted-sha`).
- `ai:triage` by someone with write: one `triage-agent` run (TriggerTemplate `triage`, `event-type` `label`).
- `ai:backlog` by someone with write: stop at once, no debounce: the task counts as closed at that moment (waiting runs
  deleted, active ones cancelled, none started or resumed); a run requested later works again.
- A bot-owned state set by a person is taken off again with a comment "ten stan ustawia fabryka"; someone without write:
  taken off again with a comment. Bots and the factory's own writes (`/shared/mirror-echo.log`) are ignored.
The person's state goes to the task Lease (`ai-factory/human`). `observe` logs each decision.

**Commands in comments (`@ai size`).** `agents/reconcile/reserved-command.sh` is the one source of the reserved prefix: `@ai size ...` and the exact forms of `go` (`go`, `go <hex7>`, `go!`, `go ahead|on|now`); `@ai go through the logs` stays an instruction. `tekton/gen-reserved-command.py` writes it into the CEL filters of the EventListener (excluded in `issue-comment` and `pr-conversation-comment`, included in the filter of trigger `wake` with `issue_comment created`); comments in reviews and inline are not reserved. With the switch `commands` (`observe` first) `reconcile` (`agents/reconcile/commands.sh`) scans `GET issues/comments?since=` of every repository of `FACTORY_REPOS` every 5 ticks and at once after such a wake-up. `@ai size s|m|l` by a person with write sets `ai-factory/size` on the task Lease, the bot writes the label `size:*` and reacts `+1`; no write: `-1` only; a malformed command: `confused` and one help comment (`<!-- ai-factory:cmd-reply <id> -->`, one per task and author in 10 minutes). `cmd-scan-at` and the handled `(comment id, updated_at)` live in annotations of Lease `reconcile-heartbeat`. Test: `agents/tests/commands-test.sh` (real RE2).

**Size in the bundle and routing.** `load-factory-config` (`--number`) also reads the annotations `ai-factory/size`, `history` and `plan` of the task's Lease (a pull request is resolved to its issue: branch `issue-<nr>-...`, else `Closes / Fixes / Resolves #<nr>`, else its own key) into the digested bundle: `size` (`<s|m|l> <human|plan|triage>`), `history.json`, `approved-plan.json`; an unreadable Lease is fail-open. `agent-run.sh` then looks a setting up as `<VAR>_<TASK>_BUG`, `<VAR>_<TASK>_<SIZE>`, `<VAR>_<TASK>`, `<VAR>` (`CLAUDE_MODEL_PLAN_S=sonnet`, `CLAUDE_MODEL_TRIAGE=haiku` in `routing.env`); without a size routing is as before, and in `enforce` the repository's `.factory/factory.yaml` still wins. The run log gets `size` and `size_src` (enums), the weekly report a size table. Tests: `agents/tests/factory_config_test.py`, `size-routing-test.sh`.

**Plan gate (`PLAN_GATE`, planning flow D2).** `factory-config.env` has `PLAN_GATE=off|observe|enforce` (default `observe`) and `PLAN_GATE_REPOS` (`*` or a list, the format of `FACTORY_AUTO_RUN_REPOS`); the plan step of `issue-agent` and `issue-comment-agent` (`plan_gate_check` in `plan-spec.sh`) and reconcile (`agents/reconcile/plan-state.sh`) read it from the same ConfigMap. The size that counts is a person's (`@ai size`), else the plan's own (`plan.json`), else the triage's. In `enforce` a size L plan is posted (the plan, the `<!-- ai-factory:plan-end -->` marker, the footer), the run ends without implementing (`/workspace/skip`, record-run `awaiting_go`, run log result `awaiting_go`, no fail class, not a failure for the learner) and the mirror shows `ai:needs-human` "plan do zatwierdzenia" with its own text, without `@who` or an assignment (only the daily digest pings). `observe` only logs "would hold" and the run goes on. The plan of the task is the Lease annotation `ai-factory/plan` `{sha, comment_id, at, state, returns, gate_mode, run}`, written only by reconcile (`outcomes_tick`): `awaiting` only for a run that ended with `awaiting_go`, `executed` for a plan that went on, `consumed`/`stale` by the `@ai go` step; a new plan replaces the old one and resets the counter. Tests: `agents/tests/plan-gate-test.sh`. A person's size L without a plan file (`plan.md`) also holds in `enforce` ("plan nieopublikowany", nothing to approve, not `awaiting_go`), and a hold without a plan comment makes the plan that waited before it `stale`. **TODO before `enforce` is switched on:** the plan does not yet go stale when the issue description changes after the plan was written (a `desc_sha` of the issue text kept in `ai-factory/plan` and compared by `@ai go`, as in the v5 design); today only an edited or deleted plan comment, a newer plan or a failed approval make it stale.

**`@ai go` (planning flow D2b).** A person with write access approves the plan that waits (`awaiting`) with a comment that is only `@ai go` (also `go!`, `go ahead|on|now`, or `go <sha7>` of the plan; a hex7 that is not the plan's sha is "nieaktualny"). `commands.sh` checks the plan comment by its id (the bot's own comment on this issue, its text before the marker has the sha of the Lease), creates the run `issue-go-<issue id>-<sha7>` (`-r<returns>` after a return) from the TriggerTemplate `issue-comment` with the parameter `approved-plan` (the sha7; not `mode`, so the run log's mode is untouched; 201 and 409 both mean "the run exists") and only then writes `consumed {by: <run name>}`; a crash in between is repaired by the next try (409, then `consumed`). A go while a run of the task is not finished and reconciled is kept in `ai-factory/cmd-pending` for 10 minutes, then the person gets "try again". `@ai go` with no waiting plan gets "no plan to approve"; `@ai go <more text>` is an ordinary instruction (a new plan) and, for a waiting plan, one reply "this is not an approval". The go run (pipeline parameter `approved-plan` non-empty): the prepare step runs `plan_go_prepare` (`factory_config.py plan-approval`: the live Lease says `consumed` by this run or the run it resumes, the plan comment still has the sha), restores `plan.md`, the plan step is skipped and the agent prompt does not contain the comment. A failed go run (also a resume of it) that opened no pull request and pushed nothing returns the plan to `awaiting` (`returns` + 1, at most 2, then `stale`: "plan wymaga nowego planowania", no ping). Tests: `agents/tests/go-test.sh`.

**Why a person must act, conflicts and budgets.** A run that leaves the task to a person says why (record-run
`needs_human`, the outcome, label `ai:needs-human` with that Powód): CI still red after the ci-fix attempts ("CI"), the
independent review's blockers after the fix rounds ("bloker recenzji"); a gate check waiting for a person on the open
pull request (`MIRROR_GATE_CHECKS`, "Maintainer Gate") does the same, and a person turning auto-merge on wins. A factory
pull request that conflicts with its base (`agents/reconcile/conflict.sh`, none while a gate waits) is first merged by
GitHub itself (`update-branch`, a merge commit, no LLM); a real conflict gets one `pr-comment-agent` run that merges the
base with git and resolves it (`CONFLICT_RUNS_MAX` 1 per task; a new conflict on a new head after the base branch moved on gets another run, up to `CONFLICT_RUNS_HARD` 3 in all, `CONFLICT_RUNS_HARD=1` = one per task), the next one goes to a person ("konflikt"). `update-branch`
needs Contents:write, which the narrowed reconcile token lacks (it answered 403 every time in production, 2026-11-30):
with `CONFLICT_JIT_TOKEN=1` the call uses a token minted for that call only (contents + pull requests write on that one
repository, `GH_APP_TOKEN_STRICT=1` so a refused scope never falls back to the full token) and revoked right after it;
`CONFLICT_JIT_PRS` ("owner/repo#nr ...") limits it to listed pull requests for the first use. Any other answer is logged
with GitHub's message and counted per head; the second failure on a head is handled like a real conflict. Each task has
a budget on its Lease: opus plans (`TASK_MAX_OPUS_PLANS` 3) and Claude seconds (`TASK_MAX_CLAUDE_SECONDS` 7200; per
repository `TASK_BUDGETS`), counted once per run; over it the task waits for a person ("budżet") and is not resumed
automatically. Runs of pull requests (fix, ci-fix, conflict) take the free slots before new claims.

**Project board "Fabryka".** With the switch `sync` (`enforce` in `agents/reconcile/reconcile-mode.yaml`) `reconcile` keeps the org project
`SYNC_PROJECT_ID` in step with the state labels (`agents/reconcile/sync.sh`). Columns: Backlog, Triage, W kolejce,
W pracy, Recenzja, Merge, Done, Potrzebny człowiek (one per `ai:*` label); fields Powód, Etap (the last agent task),
Silnik (the engines that ran), Porażka (the failure class), PR (the pull request), Wznowienia. The label stays the truth: a transition writes the card's column and Powód in
the same GraphQL request as the label swap (and puts the issue on the board), and every 5 minutes one full read puts a
card back in its label's column (re-read first: a card a person moved meanwhile is left alone, and so is a card moved
(A run that only waits between steps goes from `ai:working` to a waiting `ai:queued` after `MIRROR_QUEUE_DWELL`, 120 s: fewer budget writes for flips.) in the last `MIRROR_DEBOUNCE` + 60 s or whose task has a person's move the label has not followed yet; a card with no
Status and no `ai:*` label — GitHub's default when the item is only added to the project — is put in Backlog; Etap, Silnik, Porażka and PR
each only when it changed (an empty one cleared) and under 70 % of the write budget). Order of work: runs start oldest request first (FIFO by the
time the run was created), not by a card's position in a column. A task waiting for a free slot is W kolejce
(`ai:queued`, Powód "w kolejce"), W pracy only once the run is released; W kolejce also holds a task between a person's move
and its run, and while its run waits for an engine's used-up limit (Powód "czeka na limit do X"). A person's card move arrives as a `projects_v2_item` `edited`
delivery (Worker `FACTORY_PROJECT_IDS`, EventListener trigger `wake`) and is the same move as the label: Backlog,
Triage and W kolejce by someone with write on the item's repository; anything else is taken back. The column
**Zrob review** (added to the board by hand) orders a review: a pull request card gets the run `@ai review` starts, an
issue card gets a triage assessment of its description; the card then moves on with the task's state. Draft issues, bots
and other projects are ignored.
While a run works, **Etap** says what it is doing now (`▶ start`, `▶ plan`, `▶ kod`, `▶ testy`, `▶ PR`, `▶ review`,
`▶ analiza`), updated every tick on the card of the task and of its pull request, only when it changes and under 70 % of
the write budget; after the run it is the last agent task again (or empty).
Setup (enforce, once): the title, the eight columns and the fields are created when missing. Views (board,
"Do mnie" = Potrzebny człowiek assigned to me, by repository), the project's base role (No access, write only for named
people) and auto-archive of Done after 7 days are set by hand: GitHub has no API for them.

**Who writes the state Leases.** Task Leases (`task-*`) and used-up limits (`llm-block-*`) are written only by
run-dispatcher (its `dispatch` and `reconcile` containers, through `task-lease.sh` and the shared `llm-block.sh`); the
standing flaky detector's heartbeat (`standing-heartbeat-flaky`) only by `standing-detector`; agent steps only read
`llm-block-*` and report a used-up limit on their run note. `tekton/lease-guard` (ValidatingAdmissionPolicies,
Kubernetes 1.30+, deployed separately after `kubectl api-resources --api-group=admissionregistration.k8s.io` lists
them, and only in the namespace labelled `ai-factory/lease-guard=true`) refuses any other service account of the
namespace (such as `pipeline`, which keeps its own `llm-slot-*` and `run-note-*` Leases) and refuses
`run-dispatcher` deleting ConfigMaps other than `wake-*`. Check on the cluster:
`kubectl -n <ns> delete lease <a task-* Lease> --dry-run=server --as=system:serviceaccount:<ns>:pipeline` is refused.
The reconcile container mints a narrower token (`GH_APP_TOKEN_REPOSITORY_IDS` = the factory's repositories,
`GH_APP_TOKEN_PERMISSIONS` = issues, pull requests, checks read, statuses read, metadata, organization projects); if GitHub refuses
that scope, the full token is used and the refusal is logged.
A task of a repository outside `FACTORY_REPOS` (a `FACTORY_ALL_REPOS` run, e.g. `@ai review` on another repository of the
installation) is not read by reconcile (that token cannot): it is its own task, not `unknown`, so its waiting run is
started like any other instead of staying `PipelineRunPending` for ever; the run itself uses the full installation token.

**Router (`ROUTER=on`).** For a task without an `engine` label, a fixed engine (reviews) or a `.factory/factory.yaml` engine,
`agent-run.sh` scores every engine that has credentials, and the best one runs the task (the fallbacks stay). The score is
`llm_engine_score` (llm-slot.sh, the same one the review router reads): 0 while the engine's Lease `llm-block-<engine>` holds; OpenCode Go
and claude-api by their pace (`engine_pace.py`: Go from the Lease `llm-block-pace-opencode`, 0.5 when it is not readable; claude-api from today's
spend against the daily share of the credit, a candidate only for `CLAUDE_API_TASKS`); Claude Max 0.4 under the soft block
(Lease `llm-block-claude-soft`, from `CLAUDE_MIX_5H_PCT` / `CLAUDE_MIX_7D_PCT`), else 1. agy is read from `agy -p /usage` (no tokens; 0 under
the `AGY_MIN_*` reserve) and counts 0.6 on plan, implement, fix and ci-fix, because agy's plan on mesh-manager takes 150-310 s. A tie goes to
the first of opencode, claude-api, claude, agy. The decision and its reason are in the task log (`Router: ...`) and in
the run log (`route`). `ROUTER=off` (the default without routing.env) routes as before.
Tests: `agents/tests/router-test.sh`.

**Router for the independent review (`ROUTER_REVIEW=on`).** `review_request` (review-gate.sh) picks the reviewer as the best engine
other than the implementing one by the engines' Leases (`llm_engine_score`: a block = 0, Go and claude-api by their pace, Claude 0.4 above
its mix threshold, else 1); each score is multiplied by `ROUTER_REVIEW_SPEED_<ENGINE>` (agy 1.2: the review does not count to the run time, so agy reviews while its window is free, above the `AGY_MIN_*` reserve, and Claude keeps the weekly limit; Claude is the fallback when an agy review cannot run). `ROUTER_REVIEW_SPEED_AGY=0.8` switches back: agy reviews only when Claude is above its mix threshold (0.4) or the others are out. agy can review (Kamil, 2026-12-07):
the `pr-review-agent` review step gets `AGY_AUTH`, the review skill is appended to agy's prompt file (agy has no skill tool), and the
review has no silent fallback inside agent-run.sh (`AGENT_NO_FALLBACK`), but an agy review that cannot run (usage below the reserve, no login) is retried at once on the next engine by the review step (see "A lost review is a factory bug", #391). An empty review is a lost review too: a `review.json` with no remark and none of the changed files in `checked` (the skeleton the skill writes first, asf#743: "code inspection in progress") is dropped by the review step (`review-complete.sh`, `review_read_none`), the review runs again on the next engine (or once more on the same one), and when it is still empty the step fails and nothing is posted. The changed files come from the `diff --git` headers; a quoted path in a header makes no claim.
`AUTO_REVIEW_ENGINE_FOR_AGY=claude` is the default when agy implemented. `ROUTER_REVIEW=off`: the `AUTO_REVIEW_ENGINE_FOR_*` mapping as before.

**Manual `@ai review` (plan R step 1, asf#917).** A review asked for by a person has no `REVIEW_ENGINE`, so the prepare step of `pr-review-agent` asks the same `review_engine_route` (only with `ROUTER=on` and `ROUTER_REVIEW=on`) instead of taking `AGENT_ENGINE_REVIEW` (OpenCode Go). It also answers a repeated manual request: when the head commit already has a published factory review (a bot review with `<!-- factory:review -->`), no new review runs (the run starts, the prepare step posts a comment pointing to that review and skips); `@ai review again` at the start of the comment repeats it on purpose. The repeat check fails open on API errors and applies to manual requests only; auto starts are not touched by either change, and observe starts (also without `REVIEW_ENGINE`) are routed the same way but never suppressed. Tests: `agents/tests/manual-review-route-test.sh`, `agents/tests/review-once-per-commit-test.sh`.

**A lost review is a factory bug.** If the review step of `pr-review-agent` ends with a limit, a missing login or a missing token (exit 75, 2, 126, 127) and wrote no `review.md`, it retries at once on the next engine (order agy, OpenCode, Claude) that is not the implementer, not yet tried, has credentials and no `llm-block` Lease. When no independent engine is left, the implementing engine reviews as the last resort (publish says the review is less independent). The engine that really reviewed is the `engine` result of the review task, and publish takes it from there. Tests: `agents/tests/review-retry-test.sh`.

**Claude usage threshold.** The Claude Max subscription is shared with people: when Claude Code warns that the 5-hour
window is at `CLAUDE_MAX_5H_PCT` (50) % or the week at `CLAUDE_MAX_7D_PCT` (70) % (routing.env), `agent-run.sh` reports
the engine used up until the reset (`llm-block-claude`), and no task calls Claude before it: its tasks go to OpenCode,
the run status shows "Claude czeka na limit do <reset>". A run waits for an LLM slot only inside a started run whose
engines can work (the dispatcher's gate above); the wait for a slot does not count against the engine's timeout.

**Outcomes and reported limits.** `reconcile` writes the outcome of every finished run (status, pull request,
questions, failure class, resume) to its task's Lease (annotation `ai-factory/outcome`) and then marks the run
`ai-factory/reconciled`; `run-pruner` deletes a run only after that (or `LOG_GRACE_HOURS` later, reported). Agents do not
write `llm-block-*`: an agent that hits a used-up usage limit reports it on its run note (`ai-factory/quota-<engine>`,
`llm_block_set` in `llm-slot.sh`) and `reconcile` writes Lease `llm-block-<engine>` from it within a minute (a reset in
the past is ignored, one more than 8 days ahead is cut to 8 days); the reporting container remembers the block itself until then.

**Used-up usage limits.** A run starts (and takes its task) only when its engines can work: while the default engine is
blocked (Lease `llm-block-<engine>`, see below) its tasks run on `LLM_QUOTA_FALLBACK`, so at most `LLM_SLOTS_<FALLBACK>`
runs are active; with no usable fallback nothing starts and the runs wait. Without the dispatcher, new runs
stay pending; to start one by hand: `kubectl patch pipelinerun <name> -n <namespace> --type merge -p '{"spec":{"status":null}}'`.

**LLM calls.** Every agent task goes through `agent-run.sh`, which first takes a slot of its engine (`llm-slot.sh`):
at most `LLM_SLOTS_OPENCODE` (8) tasks talk to OpenCode and `LLM_SLOTS_CLAUDE` (3) to Claude Code at the same time,
across all runs. The others wait in arrival order (FIFO) and say so in their log every minute. Slots and the queue
are `Lease` objects in the namespace (`llm-slot-<engine>-<i>`, `llm-q-<engine>-...`, Role `llm-slots` for the
`pipeline` service account); a step renews its lease every 20 s, so a slot of a pod that died comes free after 90 s;
every task that queues drops the holder of a slot (of any engine) not renewed for an hour, so it no longer shows as held.
Waiting does not count against the task's own time limit. When the API cannot be used, the task runs without a slot.
A Claude task that falls back to OpenCode gives its Claude slot back and queues for an OpenCode one.

OpenCode retries a 429 by itself (it shows only in `$HOME/.local/share/opencode/log/`), which made tasks of
busy runs spend half their time waiting. When OpenCode still exits on the provider's rate limit (HTTP 429, too many requests, overloaded), `agent-run.sh` runs
the task again up to `LLM_RATE_RETRIES` (4) times, waiting `LLM_RATE_BACKOFF` (30) seconds, doubled every time, plus
jitter, as long as the task's time limit allows. All these values are in `routing.env`.

**Liveness guard.** An engine that writes no output and changes no file (its session files under `$HOME`, the
repository) for `AGENT_STALL_MINUTES` (30) is stopped by `agent-run.sh`; the task ends as `stalled`.
OpenCode answers HTTP 429 and a used-up OpenCode Go limit by sleeping until the provider's `Retry-After`, hours if need
be, and prints nothing; only its own log (`~/.local/share/opencode/log`) shows it. The guard reads that log: a used-up
limit ("weekly usage limit reached. It will reset in 3 days 15 hours") stops the engine at once (class `quota`), a 429
with nothing else moving for `AGENT_RATE_QUIET_SECONDS` (180) stops it as `rate-limit`.

**Used-up usage limit.** The reset time of a used-up OpenCode limit is kept as Lease `llm-block-opencode` (annotation
`ai-factory/until`). Until then no task calls OpenCode: its tasks go to Claude Code (`LLM_QUOTA_FALLBACK=claude`, within
`LLM_SLOTS_CLAUDE`; `none` makes them fail as `quota`). When the message names no reset, one task tries OpenCode again
after `LLM_QUOTA_PROBE_SECONDS` (3600). `run-dispatcher` keeps the same Lease from OpenCode Go's free usage endpoint
(`GET https://opencode.ai/zen/go/v1/usage`, no model call, every `USAGE_POLL_SECONDS` = 300, key from the Secret
`opencode-go`): closed until the latest `resetsAt` when a window is not `ok`, so no task has to hit the limit first.
Two controllers write this Lease, both under the `run-dispatcher` account (the dispatcher from the usage endpoint,
`reconcile` from agents' reports), through one writer (`agents/reconcile/llm-block.sh`): one format, an update at the
read `resourceVersion`, and a block is never shortened (only a later `until` is written; it ends by itself when `until`
passes). To lift the block by hand: `kubectl delete lease llm-block-opencode -n <namespace>`.

**Last resort: agy.** With `LLM_LAST_RESORT=agy` (and the secret `antigravity-auth`), a task that neither OpenCode nor
Claude Code could take because of a usage limit runs once more with agy, one task at a time (`LLM_SLOTS_AGY`, 1).
agy has two independent usage pools (`agy -p /usage`: "Gemini Models" and "Claude and GPT models"), each with its own Lease
(`llm-block-agy-gemini`, `llm-block-agy-claude`) and model (`AGY_MODEL_GEMINI`, `AGY_MODEL_CLAUDE`, default `claude-sonnet-5-5-medium`);
the first pool of `AGY_POOLS` that is not closed and has more than the 10 % reserve left takes the task, the other one when it runs
out. `llm_block_until agy` is closed only when both pools are (or Lease `llm-block-agy`, e.g. no login). A used-up quota ("You have exhausted your quota on this model") closes the pool's Lease until the reset
time in the message, or for `LLM_QUOTA_PROBE_SECONDS`. Every agy task logs one line `agy: status …, N turns, T s, usage
{…}` and its tokens go to `agent-tasks.jsonl`, so the real capacity of the plan can be read from there. Empty
`LLM_LAST_RESORT` turns it off.
Tasks with a fixed engine and no fallback (`AGENT_NO_FALLBACK=1`, such as the independent PR review) never go to agy: they
fail on a usage limit. The login (`AGY_AUTH`) is given to the steps that run the implementing agent, not to the review or the
verify (build and test of repository code) steps, because a prompt-injected agent or a repository build can read it.

**Plan not possible.** When no engine can take the plan step (Claude, claude-api, OpenCode and agy all used up, exit 75) and
`PLAN_UNAVAILABLE_SKIP=on` (routing.env), a run of `issue-agent` / `issue-comment-agent` on a repository of `FREE_DEFAULT_REPOS`
and not of size L goes on without a plan (`plan_unavailable_skip`, plan-spec.sh) and the free model implements it as size S
(marker `plan-unavailable`). Elsewhere the step fails and the run is resumed after the reset, as before. `PLAN_UNAVAILABLE_SKIP=off` turns it off.
With every paid engine used up and OpenCode free the only one left, the run-dispatcher starts such issue runs on free too (they were held back before, because they needed a plan); a size L task fails its plan step and is resumed after the reset. Review and triage still wait. While OpenCode and Claude are used up and agy's Gemini pool has at least `AGY_WIDE_MIN_5H_PCT` / `AGY_WIDE_MIN_WEEKLY_PCT` % left, agy takes up to `LLM_SLOTS_AGY_WIDE` tasks instead of `LLM_SLOTS_AGY`.

**Auto-resume.** A run of `issue-agent`, `issue-comment-agent` or `pr-comment-agent` (`RUN_RESUME_PIPELINES`) that
failed on a cause that may pass is started again from the beginning, at most `RUN_RESUME_MAX` (2) times per request,
after `RUN_RESUME_BACKOFF` (300, then 1200 seconds); class `pod-start` (a Secret or ConfigMap cache of the kubelet timed out, the TaskRun is `CreateContainerConfigError`) after `RUN_RESUME_PODSTART_WAIT` (30 seconds), because nothing but the kubelet's own retry is awaited. A used-up usage limit (class `quota`) is a wait, not a failure:
these resumes are counted apart (label `ai-factory/resume-quota`, at most `RUN_RESUME_QUOTA_MAX` (10) per request),
use up neither `RUN_RESUME_MAX` nor the task's resumes, and stop only when the task is over its budget. Transient causes: the pod was evicted or preempted or its node went
away (DiskPressure), the image could not be pulled, the pod could not start its container (`pod-start`), and in the last agent task the provider's rate limit after all
retries, a provider outage (5xx, connection errors) or the liveness guard. Not transient: a timeout (another try ends
the same way), a cancel, a failed build or an agent that made no changes, and anything after a push or a pull request.
`report-failure` decides (`run-resume.sh` in `agent-config`; it reads the run's TaskRuns and pods with Role
`run-resume`), writes the decision as its result `resume` and says in its comment "resume 1 of 2" with the cause. The
`run-dispatcher` reads that result every `RESUME_EVERY` (6) rounds and, when the wait is over, creates
`<run>-resume<n>`: the same spec, waiting like any new run, labelled `ai-factory/resume-attempt` and
`ai-factory/failure-class`, annotated `ai-factory/resume-of`. When a person asked again in the meantime (a newer run of
the same issue or pull request exists), there is no resume. The settings are in `routing.env`; `RUN_RESUME_MAX=0` turns
it off. A run whose `finally` tasks cannot be scheduled (its node still under DiskPressure for 15 minutes) gets no
decision and no resume.

**Closed issues and pull requests.** The second container of `run-dispatcher`, `reconcile` (`agents/reconcile/reconcile.sh`,
ConfigMap `reconcile`, GitHub App token like `run-status`), reads every `RECONCILE_SECONDS` (60) the state of each issue
or pull request that has a waiting or active run, or a run that failed within the last hour (one REST call per task,
conditional with its ETag, so an unchanged issue costs no rate limit). When the issue is closed or the pull request merged
or closed, it deletes the waiting runs and cancels the active ones with `spec.status: CancelledRunFinally` (the
`finally` tasks still run; a cancel is never resumed), and lists the task in `/shared/closed-tasks.txt`, from which the
dispatcher starts no waiting run and resumes no failed run of it. `report-failure` posts nothing and plans no resume
for a closed issue or pull request. Only runs requested before the close count (a resume keeps the time of the original request, annotation
`ai-factory/requested-at`), and a waiting run is deleted only while unchanged: `@ai` on a closed issue still runs. A
GitHub error leaves the task as it was until the next round; a 403 / 429 ends the round and waits `Retry-After`. A
deleted (404) or transferred (301) issue counts as closed only while its repository still answers, so lost access stops
nothing. Fail-closed: `reconcile` writes `/shared/reconcile-ok` after every complete round, and while it is older than
`RECONCILE_MAX_AGE` (200 s) the dispatcher starts and resumes nothing (`0` turns this off); a livenessProbe restarts a
`reconcile` loop that stopped. Test: `agents/tests/reconcile-test.sh`.

**Lost webhook deliveries.** GitHub does not retry a failed delivery: while the EventListener or the tunnel is down, the
relay Worker answers 502 and the `@ai` command, review, `check_suite` or new issue is gone. The CronJob `webhook-replay`
(`agents/webhook-replay/webhook-replay.sh`, every 10 minutes, App JWT) lists the App's deliveries
(`GET /app/hook/deliveries`, at most 10 pages, only back to the start of its watch and at most `READ_HOURS` (6): the
App's webhook also serves the relay's other routes, so most deliveries are not the factory's) and replays (`POST /app/hook/deliveries/{id}/attempts`) the
deliveries of the factory route (repositories in `FACTORY_REPO_IDS`, the events and `pull_request` actions the Worker
forwards) whose every attempt failed with 5xx or no answer. Every run carries the delivery GUID (annotation
`ai-factory/delivery` from the TriggerBindings, kept by resumes); the job remembers the GUIDs of the runs it saw in its
ConfigMap `webhook-replay-state`, so a delivery that created a run despite the 502 is never replayed, even after the run
was pruned. Only deliveries newer than the start of its gap-free watch are replayed (a gap longer than
`SEEN_WINDOW_MINUTES`, below the run-pruner's keep time, restarts it). At most `MAX_REPLAYS` (5) per run, nothing while
the EventListener does not answer or the newest factory delivery failed in the last 15 minutes; after `MAX_ATTEMPTS` (3)
failures, for a lost delivery from before the watch, or one still lost after `READ_HOURS` minus 1 h, one `ALERT` log line and a failed Job (redeliver by hand in the
App settings). `DRY_RUN=true` (the default in the manifest) only logs `would replay`. Test:
`agents/tests/webhook-replay-test.sh`.

**Reports from the run log (learning loop).** The CronJob `run-learner` (`agents/learner/learner.py`,
Sunday 03:23 UTC) reads the last `WINDOW_DAYS` (28) of the run log with a key that can only read (Secret
`factory-run-log-read`; the pruner's key writes), counts per pipeline and repository (n, results, median and p90, queue,
fallbacks, tokens with the runs that have none; time metrics only for n >= `MIN_N` (10)), and lists the failure
signatures (pipeline, repository, `fail.cls`, `fail.gate`) seen in at least `MIN_TASKS` (3) different tasks (an issue with
its pull requests, as in `run_log_usage`; retries of one issue are one task). The report goes out as an issue in
`REPORT_REPO` (private) with the label `factory-report` and without a project, so it starts no run (a labelled issue is skipped by the repository's Auto-Triage, which otherwise marks an unlabelled one `auto-dispatch`/`status:available`). Nothing from a run's text is in it: the run log
holds enums, numbers and names, and every string is allowlisted. Runs on the job's own issues are left out through the
ConfigMap `run-learner-registry`, written before the issue is created. No LLM, no lessons yet. `DRY_RUN=true` only prints
the report. Run log fields it relies on: `fail {cls, gate}`, `image`, `origin`. Test: `agents/tests/learner_test.py`.

Two companion CronJobs use the same read-only log access and issue writer. `run-learner-daily` (05:07 UTC) compares
the last 24 hours with the previous 24 hours by pipeline, flags a median-time regression of at least 20% and 60 seconds,
and reports the largest time consumers. Its optional numbers-only Claude analysis is off in the manifest
(`LLM_ANALYSIS=0`). `run-learner-candidates` (Monday 05:17 UTC) lists failure signatures and pipeline volumes that may
qualify for a future learned skill; it does not create skills or call a model. Both start with `DRY_RUN=true` and post
only when enabled.

**Emergency-path tests (engines used up).** Paths that run only while several engines are blocked at once hid three bugs on 2026-12-19
(no OpenCode free fallback in the dispatcher #718, Tekton refusing the start of a Pending run with a changed spec #720, one agy Lease for two
models #719). Three layers, one model of the routing order (`agents/canary/engine-fallback-model.sh`: Go, Claude Max, claude-api, agy while one of
its pools works, OpenCode free for code-writing runs of `FREE_DEFAULT_REPOS`):
- `agents/tests/engine-block-matrix-test.sh` (in `tests.yml`): all 64 combinations of used-up engines against the production `routing.env`, the
  dispatch loop with a stubbed cluster; a code-writing run starts in the first round on the right engine within its slots, nothing starts with a
  logged reason when no engine is left, start patches are status-only (plus the egress pinning of free, with the fallback after HTTP 400).
- `.github/workflows/engine-fallback-e2e.yml`: the patches that test built, replayed with `kubectl patch --dry-run=server` on kind with Tekton of the
  production version (status-only accepted, a spec change refused as control; also weekly, to notice a Tekton upgrade).
- CronJob `engine-fallback-canary` (every 6 h, `agents/canary/engine-fallback-canary.sh`): the LIVE dispatch script of Deployment run-dispatcher
  against the isolated namespace `ai-factory-sim` (gitops `apps/ai-factory-sim`) with test `llm-block-*` Leases and Pending test runs, nine
  scenarios incl. "all but one" and "all"; each must start within 60 s on the expected engine or not start with the reason in the log. Nothing in
  `ai-factory` is touched (no production Lease, no Max threshold). Verdict line `{"suite":"engine-fallback","ok":...}`, alert
  `factory-engine-fallback-failed`.

**Factory canary.** `factory-canary` (`agents/canary/canary.sh`, 02:41 UTC) provisions a small task in a sandbox
repository, then checks that implementation and independent review succeed within the time budget, the size reaches the
run, LSP is used (not asked of an implement run done by agy), and there are no denied tools or wait calls. Cleanup of the issue and pull request is best-effort:
early failures after issue creation (for example, if posting `@ai implement` fails) exit before cleanup, and close
requests ignore errors, so operators should check for remaining sandbox issues and pull requests. When `DRY_RUN=false`,
it also writes a `factory/canary` commit status to the configured status repository. The manifest in this checkout has
`suspend: true` and `DRY_RUN=true`; it is not running on schedule and does not publish that status. After enabling it,
the same CronJob can be started manually against a pinned rollout to gate the next deployment.

**Dependency PR CI sweep.** `ci-sweep` (`agents/ci-sweep/ci-sweep.sh`, at minutes 13 and 43 each hour) catches red
Renovate and Dependabot pull requests whose checks are all finished, have stayed red for at least 30 minutes, and have
not received a factory response. It starts at most three `ci-fix` runs per tick and marks each commit to avoid duplicates.
The checked-in manifest (`tekton/cronjob-ci-sweep.yaml`) sets `DRY_RUN=false`, so each eligible pull request starts a
`pr-ci-fix` run and receives a comment. Set `DRY_RUN=true` to log candidates only.

**Run scoring.** `run-scorer` (`agents/learner/scorer.py`, at minutes 13 and 43 each hour) computes deterministic scores
from run-log fields and uses a tool-less model judge on a limited digest of eligible debug transcripts. The digest is sent
to the configured model provider; the judge cannot use tools or secrets. Scores do not affect reviews, merges or future
agent prompts. The manifest runs in dry-run mode and writes nothing. With scoring enabled, results are written to the
separate `factory-scores` object store, using its own write credentials; the transcript store remains read-only.

### 6.13 Status comment on the issue or pull request

While a run of `issue-agent`, `issue-comment-agent` or `pr-comment-agent` goes on, the issue or pull request has one
comment of the factory that says where the run is, edited in place instead of new comments:

| | Stage | Details |
|---|---|---|
| :white_check_mark: | Plan | claude opus · 4 min |
| :hourglass_flowing_sand: | Implementation | opencode deepseek-v4.1-flash (fallback from claude opus: usage limit or refused) · running 12 min · _implement: waiting for a free opencode slot (8/8 busy, 2 ahead)_ |
| :white_circle: | Verify | |
| :white_circle: | Pull request | |

The stages are Start, Plan, Implementation, Verify and Pull request (`pr-comment-agent`: Push and reply). For each one
the comment shows the engine of its agent tasks (with the fallback and how many fix attempts ran), how long it took,
what the step is doing right now (waiting for an LLM slot, a build attempt, the self-review, a rate-limit retry), the
result of the build verification and the link to the pull request. A failed run shows the stage where it stopped, the
reason Tekton gives (exit code, timeout, eviction) and the `tkn` command for its logs. The failure comment of
`report-failure` is still posted as before, so a failure still notifies.

Two parts, no AI:

- **Run notes.** The steps write what Tekton cannot know into a `Lease` per step pod, `run-note-<pod>`, as annotations
  (`run-note.sh` in `agent-config`, sourced by `agent-run.sh`, `llm-slot.sh`, `verify-build` and the publish steps;
  the `pipeline` service account may `patch` Leases for it). It never stops a run: without the API it does nothing.
  The agent steps still get no GitHub credentials.
- **The `run-status` Deployment** (`tekton/deployment-run-status.yaml`, script and renderer in the `run-status`
  ConfigMap built from `agents/run-status/`). Every `POLL_SECONDS` (20) it reads the PipelineRuns, TaskRuns and run
  notes, renders the comment of every issue / PR with a run (`render.jq`) and edits the comment of a bot that starts
  with `<!-- ai-factory:run-status -->`, or creates one. It writes only when a run moves to another stage (a
  running duration alone edits nothing: GitHub's content-write limits), shows a run only once its `authorize` task succeeded (a comment from someone without write
  access gets no answer), writes a finished run once more with its result, and creates no comment for a run that
  ended before it saw it. Several runs on one issue share the comment: every active run and the newest finished one.
  It deletes the notes of pods that are gone and restarts itself when its ConfigMap changes.
  `STATUS_PIPELINES` lists the pipelines that get the comment.
- **Auto-resume in the comment.** A failed run whose `report-failure` decided on a resume (its result `resume`) says
  when the factory resumes it and why it failed, or that it is not resumed (resumes used up, or a used-up quota that
  resets too late). A resumed run (labels `ai-factory/resume-attempt`, `ai-factory/failure-class`, annotations
  `ai-factory/resume-of`, `ai-factory/resume-max`) says "Resume n of max", the cause and the run it replaces.

`agents/tests/run-status-render-test.sh` checks the renderer on a fixed set of runs.

### 6.14 Independent review before auto-merge

The factory does not merge its own code on the word of the agent that wrote it. When `issue-agent` or
`issue-comment-agent` would enable auto-merge (green build, no self-review remark left, change not partial), the publish
step asks for a review instead (`auto_merge_gate` in `review-gate.sh`):

1. It sends the event `factory_review` to the EventListener inside the cluster (`factory-event.sh`), signed with the
   webhook secret like a GitHub delivery. GitHub never sends this type, and the triggers drop events of bots, so a bot
   comment could not do it. Trigger `factory-review` starts `pr-review-agent` in mode `auto`, one run per head commit.
2. The reviewer runs on **the other engine** than the `IMPLEMENT` task of the run (`AUTO_REVIEW_ENGINE_FOR_OPENCODE=claude`,
   `AUTO_REVIEW_ENGINE_FOR_CLAUDE=opencode` in `review.env`; an `engine-review:` label on the PR still wins). If that
   engine is not available (OpenCode's usage limit is used up and Claude is free, `LLM_QUOTA_FALLBACK[_REVIEW]=claude`) the
   review moves to the same one (Claude) and says so, instead of failing with 75 until the reset.
3. It works on a **fresh clone** of the pushed branch in its own workspace, with only the linked issue, the diff and the CI
   state: no PR description, plan, self-review or notes of the agent that wrote the code.
4. Every remark must **quote the line it points to** (`quote` in `review.json`). `review-cite.sh` looks for the quote on
   that line of the reviewed commit (±3 lines, whitespace ignored); a remark whose quote is not there is marked unverified,
   and an unverified blocker counts as major.
5. `review-publish.sh` posts the review and decides:
   - no remark of a severity in `AUTO_REVIEW_BLOCKING` (`blocker`): auto-merge on, pinned to the reviewed commit
     (`--match-head-commit`); new commits after the review keep it off;
   - a blocker: auto-merge off, and one fix round (`AUTO_REVIEW_FIX_ROUNDS`, 1): the event `factory_review_fix` starts
     `pr-comment-agent` with `@ai fix the blocker remarks of the independent review <link>`. After that round a person
     reviews and merges; the counter is the marker `<!-- factory:auto-review-fix -->` in the factory's reviews;
   - no valid `review.json`, or the fix rounds used up: auto-merge stays off, a person decides.
   - a verdict `request_changes` with a verified major remark, or with no remark at all (`noremark`; the review is a comment that says nothing was listed, reason in `needs-human`): auto-merge stays off, a person decides.

If the event cannot be sent, auto-merge stays off and the summary on the issue says so. `AUTO_REVIEW=0` in `review.env`
goes back to auto-merge right after the pull request is opened. `agents/tests/review-gate-test.sh` covers the citation
check, the decisions and the gate.

Auto-merge is an explicit opt-in per repository: only repositories listed in `AUTO_MERGE_REPOS` (`review.env`) get it, whatever
`AUTO_REVIEW` says and even after a clean review. Elsewhere (and when the variable is absent) the pull request waits for a person.
`.factory/factory.yaml` can only switch auto-merge off, never on.

**Factory configuration is merged by a person.** A pull request that changes `.factory/` (the per-repository
configuration the factory reads from the default branch) never gets auto-merge, in every repository and whatever
`AUTO_REVIEW` says (`factory-protected.sh`, file list from the GitHub API, fail-closed when it cannot be read):
`auto_merge_gate` asks for no review and leaves a comment, `review-publish.sh` in mode `auto` holds the merge (reason
`konfiguracja fabryki`), and `pr-comment-agent` turns auto-merge off after it pushes a commit to a pull request that
changes it.

### 6.15 Triage: technical spec before the work

`@ai triage` on an open issue starts `triage-agent` (only for a commenter with write access, checked by
`authorize-author`; later the Triage column of the factory board will start it too, epic #57). It runs on the cheap
engine (TRIAGE in `routing.env`: OpenCode, variant high) and writes no code. When OpenCode's usage limit is used up it
falls back to Claude Code like the other tasks (its 3 slots apply; `LLM_QUOTA_FALLBACK_TRIAGE=none` would make it wait);
a run that still fails on a transient cause is resumed like the other pipelines (`RUN_RESUME_PIPELINES`).

The agent reads the issue, its comments and the repository and writes `spec.md`; the `publish` step
(`triage_publish` in `triage-spec.sh`) posts it as a **comment of the factory bot**:

```
<!-- ai-factory:spec -->
<!-- ai-factory:spec-meta {"sha": "<title + description>", "size": "M", "goals": 1, "actor": "<who asked>", "at": ...} -->
## Specyfikacja techniczna
### Cel biznesowy      one sentence
### Zakres / ### Poza zakresem
### Moduły i pliki     paths checked in the repository, new ones marked (nowy)
### Kryteria akceptacji  same format as plan.md: — Test: ... / — Not testable: ...
### Zależności
### Rozmiar            S | M | L — reason
```

The description is never changed. Only a comment of `klaudiuszai[bot]` that starts with the marker counts as the spec
(`spec_fetch` in `plan-spec.sh`); the same marker in anybody else's text is ignored. A new `@ai triage` edits that
comment (and posts a one-line note, since an edit notifies nobody); the text after `@ai triage` goes to the agent,
e.g. answers or corrections. `sha` fingerprints the title and description the spec was written from, so a later edit
of the issue shows as a stale spec (the planner is told the current description wins; the board will use it to send an
accepted issue back to triage). Then:

- **Size L or more than one goal** (`triage.json`): label `requirements` on behalf of the person who asked (named in
  the spec), so `requirements-agent` splits the issue into task issues (the repository must be in the `REPOS` of
  `requirements-scan`).
- **S or M**: the spec asks a person to check it and queue the issue (today: comment `@ai`). Size S is never queued
  automatically: the size comes from a model reading untrusted text.
- **Unclear**: instead of a spec at most 3 questions (same mechanism and marker as the planner, once per issue) and
  label `ai:needs-human`; the answer is a comment `@ai triage <answers>`. A spec written later removes the label.
- An incomplete spec (a missing section or no size) fails the run and `report-failure` comments on the issue.

The planner of `issue-comment-agent` gets the spec (`plan_spec_rules`): its scope binds the plan and its acceptance
criteria become the plan's. Without a spec its prompt is unchanged. `agents/tests/triage-test.sh` covers the spec
comment, forged markers, the stale check, the size routing, the questions, the planner rule and the resume setting with
a stubbed engine.

## 7. Connect GitHub to the cluster

The public URL of the listener is the host of the Ingress (k3s) or the Route (OpenShift):

```bash
kubectl get ingress new-issue -n ai-factory -o jsonpath='https://{.spec.rules[0].host}{"\n"}'   # k3s
oc get route new-issue -n ai-factory -o jsonpath='https://{.spec.host}{"\n"}'                     # OpenShift
```

In the GitHub App settings (or as a repository webhook) set:

- **Payload URL**: the URL above
- **Content type**: `application/json`
- **Secret**: the value stored in `github-webhook-secret`
- **Events**: Issues, Issue comment, Pull request review, Pull request review comment

Check *Recent deliveries* on GitHub. A `202` means the listener accepted the event; a `4xx`
usually means a wrong secret, and a timeout means GitHub cannot reach the URL.

![Recent webhook deliveries on GitHub](docs/images/webhook-deliveries.png)
*Recent deliveries of the app webhook: a green tick means GitHub got a successful response.*

## 8. Try it

1. Open an issue in the repository as an owner or member (for example, "Add a `/health` endpoint").
2. Watch the run:

   ```bash
   kubectl get pipelinerun -n ai-factory
   tkn pipelinerun logs -f -n ai-factory --last
   ```

3. The issue gets a plan comment, then a pull request and a summary comment appear. The log of each
   agent step starts with the engine and model it used.

   ![Pull request opened by the bot](docs/images/pull-request-result.png)
   *The resulting pull request: opened by the GitHub App, approved by a human reviewer and then merged.*

4. Comment `@ai please also add a unit test` on the issue, or review the pull request with a
   comment, to trigger the follow-up pipelines.
5. Add the label `engine:opencode` (or `engine:claude`) to an issue and comment again to see the routing
   change for that issue only.

## 9. Troubleshooting

| Symptom | Check |
|---|---|
| No `PipelineRun` is created | Webhook deliveries on GitHub; `kubectl logs deployment/el-new-issue -n ai-factory`; the CEL filter. A run that stops at `authorize` shows the author's permission in that task's log. |
| GitHub shows a timeout for every delivery | The Ingress host is not reachable from the internet: DNS, the published Traefik entry point, TLS. |
| `fetch-skills` fails | the `skills` volume cannot be bound (see the node of the `work` volume); skills come from the image, not from a registry. |
| Pods fail with `ImagePullBackOff` | The agent image tag exists (only `master` builds push `latest`), and the GHCR package is public or the `pipeline` service account has a pull secret (section 3). |
| `prepare` fails when minting a token | App ID, installation ID, key format of the `github-app` secret; the app must be installed on the repository. |
| An agent step ends at once with an authentication error | The secret of the engine the task was routed to (`opencode-go`, `claude-code-oauth` or `antigravity-auth`) exists and is valid; the Claude token expires after one year. The first log line names the engine. |
| An agent step fails with a usage or rate limit error | The account limits of that engine. Move the task to another available engine (`routing.env` or a label), or lower parallelism with the ResourceQuota. |
| `Unknown engine '...'` in the log | A typo in `routing.env`; valid values are `opencode`, `claude` and `agy`. |
| A task does not use the engine you expected | Labels win over `routing.env`, and a task label (`engine-implement:...`) wins over `engine:...`. The labels are read when the run starts. |
| `agent` hangs or loops | The 3 hour limit of the step, the model you chose, and the repository's `AGENTS.md` rules. |
| `publish` fails on push | App permissions (Contents write), branch protection rules, and that the branch does not already exist. |
| Auto-merge could not be enabled | Repository setting *Allow auto-merge* and branch protection on the base branch. |
| A factory pull request waits for the independent review that never comes | `kubectl get pipelinerun -l tekton.dev/pipeline=pr-review-agent`, the EventListener log (the `factory_review` event, its signature) and `FACTORY_WEBHOOK_SECRET` in the publish step. Comment `@ai review` for a review and merge by hand. |
| The pull request is a draft | `verify` could not make the build pass. The comment shows the end of the build log. Fix it by hand or comment on the pull request. |
| `verify` runs the wrong build | Set the `verify-command` parameter of the pipeline (for example `./gradlew build`), or `skip`. |
| `TaskRunValidationFailed: more than one PersistentVolumeClaim is bound` | Turn the affinity assistant off: `coschedule: disabled` (section 1.2). |
| `prepare` fails with `/workspace/repo/.git: Permission denied` | A step still has `workingDir: /workspace/repo`; use `/workspace` and `cd /workspace/repo` in the script (section 6.3). |
| The EventListener pod crash-loops with `cannot list resource "clusterinterceptors"` | The ClusterRoleBinding `issue-agent-listener` is missing (section 6.2). |
| `serviceaccount "pipeline" not found` | On k3s the overlay creates it; apply `deploy/k3s`, not only `tekton/`. |
| A rerun fails with `pvc ... not found` | You deleted a `PipelineRun` and redelivered the webhook at once. The volume names depend on the run name, so the new run picked up volumes that were then garbage-collected. Delete the run, wait until `kubectl get pvc -n ai-factory` no longer lists its volumes, then redeliver. |
| `requirements-agent` fails with "The agent did not write a JSON array" | The model ran out of output or time before writing `issues.json`. Check `kubectl logs <pod> -c step-analyze -n ai-factory`; try the other engine or a stronger model for `REQUIREMENTS`. |
| A webhook redelivery does nothing | The `PipelineRun` of that event already exists (`kubectl get pipelinerun -n ai-factory`). Delete it to run the event again. |

## 10. Known limitations

- `verify` only runs the build and tests of the repository (Maven by default). It does not replace
  required status checks and reviews through branch protection, and a repository without a
  recognised build is not verified.
- The agent step has a 3 hour limit, but the 3 hours of the whole run are shared with the clone,
  planning, `verify` and `publish`. A run that uses them up is cut off by Tekton before `publish`,
  and then no pull request is created. The `report-failure` comment tells you about it.
- All three engines depend on account usage limits. Many parallel runs can exhaust them; a run that hits
  a limit may fall back or resume according to routing, otherwise it reports the failure. The Claude token is personal and expires after one year.
- Code and issue text are sent to the model provider of each engine.
- No OpenCode subagents are provided (the built-in `general` one serves the `task` tool). Core skills are installed for
  OpenCode and Claude Code; Antigravity has no skill tool, so review guidance is appended to its prompt where needed.
- Comments on pull requests that start with `@ai` are not handled by `issue-comment-agent`
  (the trigger skips pull requests). `@ai review` starts `pr-review-agent` (read-only); any other
  `@ai ...` on a pull request starts `pr-comment-agent`, which pushes to the PR branch. On pull requests
  not opened by the factory nothing runs without an explicit `@ai` from someone with write access.
- A comment whose first line is `@ai fix` (or `@ai fix ci`) waits up to 15 minutes for running checks, then fixes the
  failed ones (further lines are notes for the agent); with no failed checks it only replies. The agent pushes a new commit of the bot and never
  force-pushes: when someone pushed to the branch during the run, the push is rejected and the reply says so.
- Pull requests from forks and pull requests whose head is the default branch are refused with a comment
  (the GitHub App cannot push to a fork).

## 11. Possible next steps

These are ideas that are not implemented as general factory capabilities yet. The factory already has an automatic PR
review gate, engine routing and fallbacks, plan approval, per-repository `.factory/factory.yaml`, run status comments,
reports and a canary; see sections 6.9–6.15.

- **Preview environments.** `skaffold` and `kubectl` are already in the agent image. An ephemeral
  namespace per pull request with end-to-end tests would be a much stronger check than the build
  alone. It needs a separate service account and RBAC for the agent pods, which is the
  security-sensitive part.
- **Evaluation set.** A set of reference issues in the showcase repository, with a measured share of
  runs that end in a green and merged pull request, per engine and model. Without it you cannot tell whether
  a new model, prompt, skill or `AGENTS.md` rule improves the results or breaks them.
- **Broader hardening and observability.** Expand the PR-review network policy, move remaining runtime image tags to
  immutable digests, centralize secrets, and add a dashboard for run outcomes, engine usage and merge quality.
