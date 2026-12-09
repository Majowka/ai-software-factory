---
name: kustomize-gitops
description: "Change a GitOps repository of Kubernetes manifests safely. Use when you edit kustomize overlays, ArgoCD Applications or pinned refs: render with kustomize before and after, keep pins as they are unless asked, and never commit secrets."
---

# Kustomize and GitOps changes

1. **Render, do not guess.** After a change run `kubectl kustomize <dir>` (or the repo's documented test, usually in its
   `AGENTS.md`/`README`) for every directory you touched, and read the diff of the output against the output before your
   change (`kubectl kustomize` on the base branch version, saved to a file). The rendered diff is what the cluster will see.
2. **Pins are decisions.** Image tags and digests, `?ref=` of remote bases and chart versions are pinned on purpose. Change
   one only when the task asks for it; never switch a pin to `latest` or a branch name, and never move two pins that must
   move together (for example a manifests ref and the image tag it expects) one without the other.
3. **No secrets in the repository.** It may be public: use the repo's secret mechanism (for example External Secrets) and
   reference secret names, never values, tokens or private keys.
4. **Small, reviewable diffs.** One concern per change; do not reorder or reformat unrelated YAML. Patches (`patches:`) beat
   copies of whole manifests; keep the namespace and labels consistent with the neighbours.
5. **ArgoCD syncs from the default branch**: a merged change is a deployment. Prefer changes that are safe to apply and to
   roll back; flag in the summary anything that deletes resources, changes a PVC, a selector (immutable) or a namespace.
6. Write a Conventional Commits PR title in `.agent-pr.txt` when the task asks for it (where `AGENTS.md` says so); the
   pipeline handles git commits.
