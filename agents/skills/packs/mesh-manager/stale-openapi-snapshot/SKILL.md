---
name: stale-openapi-snapshot
description: "Refresh the stale OpenAPI snapshot in mesh-manager. Use when test_openapi_snapshot_fresh is red or frontend/openapi.json / api.generated.ts is out of date: merge the base, export dummy settings and run make gen-api-types."
---

# Stale OpenAPI snapshot (mesh-manager)

Red `backend/tests/unit/api/test_openapi_snapshot_fresh.py` means endpoints changed and `frontend/openapi.json` and
`api.generated.ts` were not regenerated. The fix is mechanical; do not give up with "cannot fix".

1. **Merge the base first**: `git merge origin/<base>` (usually `develop`). The test may exist only on the base branch; keep both sides of any conflict.
2. **Export fictitious settings** (`scripts/ci/dump-openapi.py` imports the app and validates settings; no database is needed):
   ```bash
   export DATABASE_URL="postgresql+asyncpg://u:p@localhost:5432/db"
   export DATABASE_URL_SYNC="postgresql://u:p@localhost:5432/db"
   export SECRET_KEY="$(openssl rand -hex 32)"   # entropy must be > 3.5 bit/char
   export MQTT_USERNAME=dummy
   export MQTT_PASSWORD=dummy
   ```
3. **Regenerate**: `make gen-api-types` (runs `scripts/ci/dump-openapi.py` and `npm run gen:api`).
4. **Verify**: `pytest backend/tests/unit/api/test_openapi_snapshot_fresh.py -q`.
5. Commit both generated files (`frontend/openapi.json`, `api.generated.ts`). Never hand-edit them.
