#!/usr/bin/env bash
# Majowka/mesh-manager: is frontend/openapi.json (and so api.generated.ts) fresh against the backend, and the way to refresh it.
#   bash /config/openapi-snapshot--majowka--mesh-manager.sh check   exit 1 when stale (the file is left as it was)
#   bash /config/openapi-snapshot--majowka--mesh-manager.sh write   regenerate frontend/openapi.json and frontend/src/types/api.generated.ts
# Run in the repository root. scripts/ci/dump-openapi.py imports the application, which refuses to start without these
# variables (database URLs, a SECRET_KEY with enough entropy, MQTT credentials); the values here are fake, no service is needed.
set -uo pipefail
mode="${1:-check}"
root="$(git rev-parse --show-toplevel)"
py="${backend_venv:-${HOME}/.cache/verify-venv/mesh-manager}/bin/python"
[ -x "$py" ] || py=python3
export DATABASE_URL="sqlite+aiosqlite:///:memory:" DATABASE_URL_SYNC="sqlite:///:memory:" ENVIRONMENT=ci \
  SECRET_KEY=f0e1d2c3b4a5968778695a4b3c2d1e0f MQTT_USERNAME=factory MQTT_PASSWORD=a1b2c3d4e5f60718293a4b5c6d7e8f90
snap="${root}/frontend/openapi.json"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
cp "$snap" "${tmp}/before.json"
if ! ( cd "$root" && PYTHONPATH=backend "$py" scripts/ci/dump-openapi.py ) >"${tmp}/dump.log" 2>&1; then
  tail -n 20 "${tmp}/dump.log"; cp "${tmp}/before.json" "$snap"; echo "dump-openapi.py failed"; exit 2
fi
if git diff --no-index --quiet -- "$snap" "${tmp}/before.json"; then echo "OpenAPI snapshot is fresh"; exit 0; fi
if [ "$mode" != write ]; then
  cp "${tmp}/before.json" "$snap"
  echo "STALE OpenAPI snapshot: the backend spec differs from frontend/openapi.json. Fix: bash /config/openapi-snapshot--majowka--mesh-manager.sh write (then commit frontend/openapi.json and frontend/src/types/api.generated.ts)"
  exit 1
fi
cd "${root}/frontend" && { [ -x node_modules/.bin/openapi-typescript ] || npm ci --ignore-scripts --no-audit --no-fund --silent; } && npm run gen:api --silent \
  && echo "OpenAPI snapshot and TypeScript API types regenerated"
