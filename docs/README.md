# Documentation map

The repository's main [README](../README.md) is the end-to-end guide to the factory: architecture, prerequisites,
GitHub App setup, secrets, engine configuration, Tekton installation, event handling, security, scheduled jobs,
troubleshooting and known limitations.

## Current implementation references

| Document | Scope | Source files to check when behavior changes |
|---|---|---|
| [Factory README](../README.md) | End-to-end setup and behavior of the deployed factory | `agents/configmap-agent-config.yaml`, `tekton/`, `agents/` |
| [Per-repository configuration](factory-yaml.md) | `.factory/factory.yaml` schema, trust boundaries, enforcement state | `agents/factory-config/factory_config.py`, `agents/factory-config/factory.schema.json`, `tekton/task-load-factory-config.yaml` |
| [Standing agents](standing-agents.md) | Scheduled detectors, their switches, permissions and state | `agents/standing/`, `tekton/cronjob-standing-flaky.yaml` |
| [k3s deployment](../deploy/k3s/README.md) | Platform differences and k3s overlay installation | `deploy/k3s/`, `deploy/openshift/`, `tekton/kustomization.yaml` |

## Historical and supplementary notes

| Document | Status |
|---|---|
| [k3s migration checklist](k3s-migration-todo.md) | Archived snapshot from an earlier migration thread; checkboxes are not live cluster status. |
| [ROSA test-cluster plan](../install/README.md) | Planning notes and historical run log, not the current factory deployment procedure. |
| [New issue](diagrams/new-issue.svg), [issue comment](diagrams/issue-comment.svg), [PR review](diagrams/pr-review.svg) | Historical event-flow illustrations; they show OpenShift along with retired vLLM and OCI skills components. The README labels each diagram's limitations. |

## Keeping documentation accurate

For runtime behavior, Kubernetes manifests and scripts take precedence over prose. For repository configuration,
the JSON Schema and loader are authoritative. Operator-specific values such as allowed repositories, credentials,
engine limits and feature modes live in the deployed ConfigMaps and Secrets and may differ between installations;
this repository documents the checked-in defaults, not hidden cluster state.

When changing a feature, update its main README section and the focused document listed above, if one exists. Keep
explicitly marked migration notes and historical diagrams labeled as historical instead of presenting them as the
current deployment.
