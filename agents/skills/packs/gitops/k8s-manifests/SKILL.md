---
name: k8s-manifests
description: Write or review Kubernetes manifests. Use when you add or change Deployments, CronJobs, RBAC, Services or ConfigMaps: validate them, set resources and probes, keep permissions minimal and avoid immutable-field changes.
---

# Kubernetes manifests

- **Validate before you finish**: `kubectl apply --dry-run=client -f <file>` (or `kustomize build | kubectl apply
  --dry-run=client -f -`), and `kubeconform`/`kubectl --dry-run=server` when they are available. A dry run that needs a
  cluster you cannot reach is "not run", say so.
- **Workloads**: set `resources.requests` and `limits` like similar workloads in the repo; add `readinessProbe` and
  `livenessProbe` for long-running services; use `securityContext` as the neighbours do (non-root, no privilege escalation).
- **RBAC**: least privilege. A new Role lists exact resources and verbs; no `*` and no ClusterRole when a Role is enough.
- **Immutable or risky fields**: `spec.selector` of a Deployment/StatefulSet, a Job's pod template, a PVC's `storageClassName`
  and size, a Service's `clusterIP` cannot change in place; a change there means recreating the object, so say so in the
  summary instead of making it quietly.
- **ConfigMaps and scripts**: shell inside a ConfigMap runs under the strictness the repo uses (`set -euo pipefail`): check
  unset variables, quoting and failing pipes; keep a script change covered by the repo's test when there is one.
- **Names and labels** follow the existing ones (`app.kubernetes.io/*` when used); a new object goes in the namespace of its
  application, and `metadata.namespace` is explicit when the neighbours set it.
- **No values that belong to a secret store**: no tokens, passwords or keys, also not in `env:` literals or annotations.
