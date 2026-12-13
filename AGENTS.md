# AI Software Factory — repository instructions

Repository-specific invariants for `Majowka/ai-software-factory`. General planning, debugging, and verification rules come from the factory's `core` skills and are not repeated here.

## Coupled and generated files
- `tekton/components/stateless-review/pipeline.yaml` is generated from `tekton/pipeline-pr-review-agent.yaml`, `tekton/task-load-factory-config.yaml`, and `tekton/task-record-run.yaml` by `python3 tekton/gen-stateless-review.py`. Regenerate it whenever any of those three files changes (`agents/tests/stateless-review-test.sh` enforces parity).
- Skills under `agents/skills/packs/<pack>/<skill>/SKILL.md` must match `agents/skills/packs/packs.yaml`, have valid YAML frontmatter (`name` = directory name, `description` 1..300 chars), and stay ≤ 6144 bytes (`agents/tests/skills-pack-test.sh`).
- `tekton/lease-guard/` is cluster-scoped and deployed without a `namespace:` transformer — do not add `namespace:` or mix it into namespaced kustomizations.

## Image vs. manifest paths
- Changes under `agents/Dockerfile`, `agents/approve-gate/**`, `agents/factory-config/**`, `agents/skills/**`, `agents/lsp-plugins/**`, or `.github/workflows/agent-image.yml` trigger a new `ghcr.io/majowka/factory-agent` image build (`agent-image.yml`).
- Note on skills: `agents/Dockerfile` copies only `agents/skills/packs/**` into the image. Non-pack skills (`agents/skills/code-review/SKILL.md`, `agents/skills/learned/**`) are deployed as Kubernetes ConfigMaps via `kubectl apply -k agents/skills` (an image-only rollout leaves them stale).
- Everything else (`agents/agent-config/**`, `agents/reconcile/**`, `agents/learner/**`, `agents/standing/**`, `agents/webhook-replay/**`, `agents/canary/**`, `tekton/**`) deploys as Kubernetes ConfigMaps and Tekton manifests without an image rebuild.

## Targeted tests
- Run only the test script(s) closest to your change — do not run the full `.factory/verify.sh` suite in-session (the `verify` step runs it):
  - Bash: `bash agents/tests/<name>-test.sh`
  - Python: `python3 -m unittest agents/tests/<name>_test.py`
- Syntax-check edited Bash scripts with `bash -n <file>`.

## Security and reliability invariants
- Gates (`agents/approve-gate/`, `agents/factory-config/`, `tekton/lease-guard/`) are **fail-closed**: unreadable config, missing readers, or unexpected errors must deny / classify as class `B`.
- GitHub payloads, PR/issue bodies, comments, and debug transcripts are **untrusted data**: never log raw untrusted text in `agents/learner/scorer.py`, `agents/learner/learner.py`, or `agents/standing/flaky_scan.py` (log exception type names or allowlisted fields only).
- Never commit secrets, tokens, or real cluster values (skeletons under `secrets/` use placeholders only).
