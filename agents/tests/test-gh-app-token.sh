#!/usr/bin/env bash
# Regression test for pem_normalize in gh-app-token.sh (agents/configmap-agent-config.yaml).
# Run from the repository root: bash agents/tests/test-gh-app-token.sh
set -uo pipefail
cm=agents/configmap-agent-config.yaml
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
# Extract the real pem_normalize function from the gh-app-token.sh block
sed -n '/^  gh-app-token.sh: |/,/^  [a-z-]*\.sh: |\|^  # /p' "$cm" | sed -n '/^    pem_normalize() {/,/^    }/p' | sed -E 's/^    //' > "$tmp/fn.sh"
[ -s "$tmp/fn.sh" ] || { echo "cannot extract pem_normalize"; exit 2; }
# shellcheck disable=SC1090
source "$tmp/fn.sh"

openssl genrsa -traditional -out "$tmp/p1.pem" 2048 2>/dev/null
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$tmp/p8.pem" 2>/dev/null
body() { grep -v -- '-----' "$1" | tr -d '\n'; }
fail=0
check() {
  if printf 'x' | openssl dgst -sha256 -sign <(pem_normalize "$2") >/dev/null 2>&1; then
    echo "ok   $1"
  else
    echo "FAIL $1"; fail=1
  fi
}
for t in p1 p8; do
  f="$tmp/$t.pem"
  check "$t multi-line PEM" "$(cat "$f")"
  check "$t one-line PEM with spaces" "$(tr '\n' ' ' < "$f")"
  check "$t one-line PEM with literal \\n" "$(awk '{printf "%s\\n",$0}' "$f")"
  check "$t body only" "$(body "$f")"
done
# Narrowed token (GH_APP_TOKEN_REPOSITORY_IDS / GH_APP_TOKEN_PERMISSIONS): the request body, and the full token when refused
awk '/^  gh-app-token.sh: \|/ { on = 1; next } on && /^  [^ ]/ { exit } on { sub(/^    /, ""); print }' "$cm" > "$tmp/tok.sh"
mkdir -p "$tmp/bin"
cat > "$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
data=""; while [ $# -gt 0 ]; do [ "$1" = --data ] && data="$2"; shift; done
echo "${data:-<none>}" >> "$CURL_LOG"
if [ -n "$data" ] && [ -n "${REFUSE:-}" ]; then echo 'curl: (22) The requested URL returned error: 422' >&2; exit 22; fi
if [ -n "$data" ]; then echo '{"token":"narrow"}'; else echo '{"token":"full"}'; fi
STUB
chmod +x "$tmp/bin/curl"
tok() { PATH="$tmp/bin:$PATH" CURL_LOG="$tmp/curl.log" GITHUB_APP_ID=1 GITHUB_APP_INSTALLATION_ID=2 GITHUB_APP_PRIVATE_KEY="$(cat "$tmp/p1.pem")" bash "$tmp/tok.sh" 2>"$tmp/err"; }
: > "$tmp/curl.log"
t1="$(GH_APP_TOKEN_REPOSITORY_IDS="1471545507, 1041602102" GH_APP_TOKEN_PERMISSIONS="issues=write,checks=read" tok)"
[ "$t1" = narrow ] && [ "$(head -n1 "$tmp/curl.log")" = '{"repository_ids":[1471545507,1041602102],"permissions":{"issues":"write","checks":"read"}}' ] \
  && echo "ok   narrowed token: repository ids and permissions in the request" || { echo "FAIL narrowed token: $t1 $(cat "$tmp/curl.log")"; fail=1; }
: > "$tmp/curl.log"
t2="$(REFUSE=1 GH_APP_TOKEN_PERMISSIONS="bogus=write" tok)"
[ "$t2" = full ] && grep -q "narrowed token .* was refused" "$tmp/err" && [ "$(sed -n 2p "$tmp/curl.log")" = "<none>" ] \
  && echo "ok   narrowed token refused: the full token, said on stderr" || { echo "FAIL refused: $t2 $(cat "$tmp/err" "$tmp/curl.log")"; fail=1; }
: > "$tmp/curl.log"
t3="$(tok)"; [ "$t3" = full ] && [ "$(cat "$tmp/curl.log")" = "<none>" ] && echo "ok   no narrowing: one request without a body" || { echo "FAIL plain: $t3"; fail=1; }
# Repository names, and the strict switch (just-in-time token of conflict.sh)
: > "$tmp/curl.log"
t4="$(GH_APP_TOKEN_REPOSITORIES="mesh-manager" GH_APP_TOKEN_PERMISSIONS="contents=write,pull_requests=write" tok)"
[ "$t4" = narrow ] && [ "$(head -n1 "$tmp/curl.log")" = '{"repositories":["mesh-manager"],"permissions":{"contents":"write","pull_requests":"write"}}' ] \
  && echo "ok   repository names in the request" || { echo "FAIL repository names: $t4 $(cat "$tmp/curl.log")"; fail=1; }
: > "$tmp/curl.log"
t5="$(REFUSE=1 GH_APP_TOKEN_STRICT=1 GH_APP_TOKEN_PERMISSIONS="contents=write" tok)"; rc5=$?
[ -z "$t5" ] && [ "$rc5" != 0 ] && grep -q "GH_APP_TOKEN_STRICT" "$tmp/err" && [ "$(wc -l < "$tmp/curl.log")" = 1 ] \
  && echo "ok   strict: a refused narrowed token is an error, the full token is never minted" || { echo "FAIL strict: [$t5] rc=$rc5 $(cat "$tmp/err" "$tmp/curl.log")"; fail=1; }
# GH_APP_TOKEN_STRICT_REPOS (review.env): a run on a listed repository gets a token narrowed to it and never the full one
mkdir -p "$tmp/cfg"; echo 'GH_APP_TOKEN_STRICT_REPOS="Majowka/gitops"' > "$tmp/cfg/review.env"
: > "$tmp/curl.log"
t6="$(AGENT_CONFIG_DIR="$tmp/cfg" REPO_FULL_NAME=Majowka/gitops tok)"
[ "$t6" = narrow ] && [ "$(head -n1 "$tmp/curl.log")" = '{"repositories":["gitops"]}' ] \
  && echo "ok   strict repo: token narrowed to the repository of the run" || { echo "FAIL strict repo: $t6 $(cat "$tmp/curl.log")"; fail=1; }
: > "$tmp/curl.log"
t7="$(REFUSE=1 AGENT_CONFIG_DIR="$tmp/cfg" REPO_FULL_NAME=Majowka/gitops tok)"; rc7=$?
[ -z "$t7" ] && [ "$rc7" != 0 ] && [ "$(wc -l < "$tmp/curl.log")" = 1 ] \
  && echo "ok   strict repo: narrowing refused = error, no full token" || { echo "FAIL strict repo refused: [$t7] rc=$rc7 $(cat "$tmp/curl.log")"; fail=1; }
: > "$tmp/curl.log"
t8="$(AGENT_CONFIG_DIR="$tmp/cfg" REPO_FULL_NAME=Majowka/infrastructure tok)"
[ "$t8" = full ] && [ "$(cat "$tmp/curl.log")" = "<none>" ] \
  && echo "ok   other repo: the full token as before" || { echo "FAIL other repo: $t8"; fail=1; }
exit $fail
