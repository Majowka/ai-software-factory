#!/usr/bin/env bash
# Every curl of the factory scripts starts with -q: HOME is on the run workspace (PVC), and a .curlrc planted there by code of
# the repository would otherwise steer a call that carries a token. -q must be the first argument (curl reads it only there).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
bad="$(grep -rnE '(^|[^A-Za-z0-9_./-])curl +-' agents tekton --include=*.sh --include=*.yaml \
  | grep -v '^agents/tests/' | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' | grep -vE 'curl +(-q|--disable)( |$)' || true)"
if [ -n "$bad" ]; then echo "FAIL curl without -q as the first argument:"; echo "$bad"; exit 1; fi
echo "ok   every curl call starts with -q"
