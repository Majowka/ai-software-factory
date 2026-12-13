#!/usr/bin/env bash
[ "${FACTORY_TARGETED_TESTS:-}" = 1 ] || exit 0
in="$(cat)" || exit 0
cmd="$(jq -r '.tool_input.command // empty' <<<"$in" 2>/dev/null)" || exit 0
[ -n "$cmd" ] || exit 0
segs="$(printf '%s\n' "$cmd" | awk '
    tag != "" { l = $0; sub(/^\t+/, "", l); if (l == tag) tag = ""; next }
    { print }
    match($0, /(^|[^<])<<-?[[:space:]]*["'"'"']?[A-Za-z_][A-Za-z0-9_]*/) { t = substr($0, RSTART, RLENGTH); sub(/^[^<]?<<-?[[:space:]]*["'"'"']?/, "", t); tag = t }' \
  | sed -E 's/[0-9]*>&[0-9-]+//g; s#[0-9]*>>?[[:space:]]*/dev/null##g' | tr ';&|()`' '\n')" || exit 0
kind=""; hit=""; form=""
while IFS= read -r seg; do
  seg="${seg#"${seg%%[![:space:]]*}"}"
  # leading VAR=value, cd dir, timeout N, time, env
  while [[ "$seg" =~ ^([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*|timeout[[:space:]]+[^[:space:]]+|time|env|nice)[[:space:]]+(.*)$ ]]; do seg="${BASH_REMATCH[2]}"; done
  case "$seg" in
    "go test"*)
      [[ "$seg" =~ (^|[[:space:]])-(test\.)?run([=[:space:]]|$) ]] && continue
      kind=gotest; hit="$seg"; form="go test -run <TestName> ./<package> (add -race only with -run)"; break ;;
    "go vet"*|golangci-lint*|staticcheck*|"gofmt -l"*|"gofmt -d"*|"gofmt -s -l"*)
      kind=lint; hit="$seg"; form="nothing here: vet, lint and format checks are run by the verify step (gofmt -w <file> on the file you changed is fine)"; break ;;
    pytest*|"python -m pytest"*|"python3 -m pytest"*|"uv run pytest"*|"poetry run pytest"*)
      [[ "$seg" =~ (\.py|::|[[:space:]]-k[[:space:]=]) ]] && continue
      kind=pytest; hit="$seg"; form="pytest path/to/test_file.py::test_name (or -k <expr>)"; break ;;
    vitest*|jest*|"npx vitest"*|"npx jest"*|"npm test"*|"npm run test"*|"pnpm test"*|"pnpm run test"*|"pnpm vitest"*|"yarn test"*)
      [[ "$seg" =~ (\.(test|spec)\.[jt]sx?|[[:space:]]-t[[:space:]=]) ]] && continue
      kind=jstest; hit="$seg"; form="vitest run path/to/file.test.ts (or jest path/to/file.test.ts)"; break ;;
    "make test"*|"make check"*|"make lint"*|"make ci"*|"make verify"*|tox*|nox*)
      kind=make; hit="$seg"; form="the targeted test command of the plan (go test -run, vitest run <file>, pytest <file>::<test>)"; break ;;
  esac
done <<<"$segs"
[ -n "$kind" ] || exit 0
sid="$(jq -r '.session_id // empty' <<<"$in" 2>/dev/null)"
if [[ "$sid" =~ ^[A-Za-z0-9._-]{1,80}$ ]]; then
  dir="${FACTORY_LSP_GATE_DIR:-/tmp/factory-lsp-gate}/$sid"
  mkdir -p "$dir" 2>/dev/null || exit 0
  n="$(cat "$dir/suite-denied-$kind" 2>/dev/null || echo 0)"; [[ "$n" =~ ^[0-9]+$ ]] || n=0
  [ "$n" -lt 3 ] || exit 0
  echo $((n + 1)) > "$dir/suite-denied-$kind" 2>/dev/null || exit 0
else
  exit 0
fi
jq -cn --arg h "$(printf '%s' "$hit" | cut -c1-100)" --arg f "$form" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny",
  permissionDecisionReason: ("Not run: " + $h + ". Whole test suites and repository-wide checks are not run in this session: the verify step after you runs the complete checks (full tests, race detector, vet, lint). Run only the test that covers your change: " + $f + ". Nothing in this command ran; this is not allowed here, run it again with the targeted form (any other part of it is fine).")}}'
