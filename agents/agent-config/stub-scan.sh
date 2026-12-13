stub_scan() {
  local out="${1:-${VERIFY_OUT:-/workspace/out}/stub-scan.md}" mode="${STUB_SCAN:-}"
  if [ -z "$mode" ] && [ -f /config/factory-config.env ]; then
    mode="$(sed -n 's/^[[:space:]]*STUB_SCAN=["'"'"']\{0,1\}\([a-z]\{1,8\}\).*/\1/p' /config/factory-config.env | tail -n 1)"
  fi
  rm -f "$out"
  [ "${mode:-observe}" = off ] && return 0
  local list; list="$(mktemp)" || return 0
  {
    git diff HEAD -U0 --no-color --no-ext-diff -- . ':(exclude)**/target/**' 2>/dev/null | awk '
      /^\+\+\+ / { f = substr($0, 5); sub(/\t.*$/, "", f); f = (f == "/dev/null") ? "" : substr(f, 3); next }
      /^@@ / { if (match($0, /\+[0-9]+/)) n = substr($0, RSTART + 1, RLENGTH - 1) + 0; next }
      /^\+/ { if (f != "") printf "%s\t%d\t%s\n", f, n, substr($0, 2); n++ }'
    git ls-files -o --exclude-standard -- . ':(exclude)**/target/**' 2>/dev/null | while IFS= read -r f; do
      if [ -f "$f" ] && [ "$(wc -c < "$f")" -le 1048576 ] && grep -qI . "$f" 2>/dev/null; then
        awk -v f="$f" '{ printf "%s\t%d\t%s\n", f, NR, $0 }' "$f"
      fi
    done
  } 2>/dev/null | awk -F'\t' '
    function skip(p,   b) {
      b = p; sub(/.*\//, "", b)
      if (p !~ /\.(go|py|ts|tsx|js|jsx|mjs|cjs)$/) return 1
      if (b ~ /(_test\.go|_test\.py|\.test\.[a-z]+|\.spec\.[a-z]+)$/ || b ~ /^(test_.*|conftest)\.py$/) return 1
      if (p ~ /(^|\/)(tests?|__tests__|testdata|fixtures?|mocks?|__mocks__|e2e|testing|node_modules|vendor|docs?|examples?)\//) return 1
      return 0
    }
    function kind(t,   l) {
      l = tolower(t)
      if (t ~ /NotImplementedError/) return "NotImplementedError"
      if (l ~ /(panic|throw|raise|errors\.new|fmt\.errorf|new error|error\().*(not[ _-]?(yet )?implemented|unimplemented)/) return "not implemented"
      if (t ~ /(^|[^A-Za-z_])(todo|unimplemented)!\(/) return "todo!/unimplemented!"
      if (t ~ /(TODO|FIXME|XXX).*([Ii]mplement|[Ss]tub)/) return "TODO implement"
      if (t ~ /^[ \t]*(pass|\.\.\.)[ \t]*#[ \t]*(TODO|FIXME|stub|implement)/) return "pass # TODO"
      if (t ~ /(\/\/|#|\/\*)[ \t]*(stub|placeholder|dummy|temporary stub)([ \t.:,;*]|$)/) return "stub comment"
      if (t ~ /(unittest\.mock|import mock|from mock import|MagicMock|AsyncMock|jest\.fn\(|vi\.fn\(|sinon\.stub|gomock|testify\/mock)/) return "mock in production code"
      return ""
    }
    !skip($1) { k = kind($3); if (k != "") { rows++; if (rows <= 20) { t = $3; gsub(/^[ \t]+|[ \t]+$/, "", t); gsub(/\|/, "\\|", t); if (length(t) > 100) t = substr(t, 1, 100) "..."; printf "| `%s:%s` | %s | `%s` |\n", $1, $2, k, t } } }
    END { if (rows > 20) printf "| ... | %d more | |\n", rows - 20 }' > "$list"
  if [ -s "$list" ]; then
    { echo "| Where (added line) | Kind | Line |"; echo "|---|---|---|"; cat "$list"; } > "$out"
  fi
  rm -f "$list"
  return 0
}
