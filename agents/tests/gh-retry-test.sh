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
  s503) if [ "$c" -lt 2 ]; then echo "gh: Service Unavailable (HTTP 503)" >&2; exit 1; fi; echo ok; exit 0;;
  s503down) echo "gh: Bad Gateway (HTTP 502)" >&2; exit 1;;
  ok) echo ok; exit 0;;
  netdown) echo "Could not resolve host: api.github.com" >&2; exit 1;;
esac
G
chmod +x "$w/bin/gh"; export PATH="$w/bin:$PATH" GH_STATE="$w/n"
sleep() { :; }; export -f sleep
export GH_NET_MARKER="$w/out/net-error"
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
# HTTP 502/503/504 of GitHub: repeated for a call that only reads, never for one that writes (it may have been applied)
export GH_MODE=s503
for c in "api x" "api -X GET x" "api x -i" "api x --paginate --jq .a" "api -H a:b x" "pr view 7 --json state" "issue list"; do
  echo 0 > "$w/n"; out="$(gh $c 2>/dev/null)"; rc=$?
  [ "$rc" = 0 ] && [ "$out" = ok ] && [ "$(cat "$w/n")" = 3 ] || fail "read '$c' must be repeated on 503: rc=$rc calls=$(cat "$w/n")"
done
export GH_MODE=s503down
for c in "api -X POST x" "api x -f a=b" "api x -F a=b" "api x -iXPOST" "api x -if body=x" "api x --unknown" "api x -fa=b" "api x -Fbody=x" "api x -f=a=b" "api -XPOST x" "api --method PATCH x" "pr comment 7" "pr create" "issue edit 1"; do
  echo 0 > "$w/n"; gh $c 2>/dev/null; rc=$?
  [ "$rc" = 1 ] && [ "$(cat "$w/n")" = 1 ] || fail "write '$c' must not be repeated on 502: rc=$rc calls=$(cat "$w/n")"
done
echo 0 > "$w/n"; gh api x 2>/dev/null; [ "$(cat "$w/n")" = 3 ] || fail "read stays 502: 3 tries, calls=$(cat "$w/n")"
# A read that stays down after the 3 tries leaves out/net-error (class network, resumed); a write or a plain HTTP error does not
export GH_NET_MARKER="$w/out/net-error"
export GH_MODE=s503down; echo 0 > "$w/n"; rm -rf "$w/out"; gh pr view 7 2>/dev/null; [ -s "$GH_NET_MARKER" ] || fail "a read down after 3 tries must leave the net-error marker"
rm -rf "$w/out"; echo 0 > "$w/n"; gh api -X POST x 2>/dev/null; [ ! -e "$GH_NET_MARKER" ] || fail "a write must not leave the marker"
export GH_MODE=http; rm -rf "$w/out"; echo 0 > "$w/n"; gh api x 2>/dev/null; [ ! -e "$GH_NET_MARKER" ] || fail "an HTTP 404 must not leave the marker"
export GH_MODE=net; rm -rf "$w/out"; echo 0 > "$w/n"; gh api x >/dev/null 2>&1; [ ! -e "$GH_NET_MARKER" ] || fail "a read that recovered must not leave the marker"
# a later successful gh call clears the marker of an ignored read failure; a marker of another writer (git) stays
export GH_MODE=s503down; echo 0 > "$w/n"; rm -rf "$w/out"; gh pr view 7 2>/dev/null; [ -s "$GH_NET_MARKER" ] || fail "marker expected"
export GH_MODE=ok; gh api x >/dev/null 2>&1; [ ! -e "$GH_NET_MARKER" ] || fail "a later success must clear the gh marker"
export GH_MODE=s503down; gh pr view 7 2>/dev/null; export GH_MODE=http; gh api -X POST x 2>/dev/null; [ ! -e "$GH_NET_MARKER" ] || fail "a later failed gh call (HTTP error) must clear the gh marker too"
mkdir -p "$w/out"; echo "network: gh pr create" > "$GH_NET_MARKER"; gh api x >/dev/null 2>&1; [ -s "$GH_NET_MARKER" ] || fail "a marker of a pipeline writer (network: gh pr create) must stay"
echo "network: git clone" > "$GH_NET_MARKER"; gh api x >/dev/null 2>&1; [ -s "$GH_NET_MARKER" ] || fail "a git marker must stay"
unset GH_NET_MARKER
echo "gh-retry OK"
