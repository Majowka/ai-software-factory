#!/usr/bin/env bash
# Test of gh-retry.sh: a network fault is repeated, an HTTP error is not.
set -uo pipefail
d="$(cd "$(dirname "$0")/.." && pwd)"; w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir "$w/bin"; cat > "$w/bin/gh" <<'G'
#!/usr/bin/env bash
c="$(cat "$GH_STATE" 2>/dev/null || echo 0)"; echo $((c+1)) > "$GH_STATE"
case "$GH_MODE" in
  net) if [ "$c" -lt 2 ]; then echo "error connecting to api.github.com" >&2; exit 1; fi; echo ok; exit 0;;
  http) echo "gh: Not Found (HTTP 404)" >&2; exit 1;;
  netdown) echo "Could not resolve host: api.github.com" >&2; exit 1;;
esac
G
chmod +x "$w/bin/gh"; export PATH="$w/bin:$PATH" GH_STATE="$w/n"
sleep() { :; }; export -f sleep
source "$d/agent-config/gh-retry.sh"
export GH_MODE=net; echo 0 > "$w/n"; out="$(gh api x 2>/dev/null)"; rc=$?
[ "$rc" = 0 ] && [ "$out" = ok ] && [ "$(cat "$w/n")" = 3 ] || fail "network fault: rc=$rc out=$out calls=$(cat "$w/n")"
export GH_MODE=http; echo 0 > "$w/n"; gh api x 2>/dev/null; rc=$?
[ "$rc" = 1 ] && [ "$(cat "$w/n")" = 1 ] || fail "http error must not be repeated: rc=$rc calls=$(cat "$w/n")"
export GH_MODE=netdown; echo 0 > "$w/n"; gh api x 2>/dev/null; rc=$?
[ "$rc" = 1 ] && [ "$(cat "$w/n")" = 3 ] || fail "stays down: 3 tries: rc=$rc calls=$(cat "$w/n")"
bash -c 'gh --version >/dev/null 2>&1; type -t gh' | grep -q function || fail "function is exported"
bash -euo pipefail -c "source $d/agent-config/gh-retry.sh; sleep() { :; }; export GH_MODE=net; echo 0 > $w/n; gh api x >/dev/null 2>&1; echo survived-set-e" | grep -q survived-set-e || fail "set -e"
# stdin calls are not repeated, and partial output of a failed try is not printed
export GH_MODE=netdown; echo 0 > "$w/n"; echo x | gh api y --input - 2>/dev/null; [ "$(cat "$w/n")" = 1 ] || fail "--input - repeated"
echo 0 > "$w/n"; gh api y --body-file=- </dev/null 2>/dev/null; [ "$(cat "$w/n")" = 1 ] || fail "--body-file=- repeated"
echo "gh-retry OK"
