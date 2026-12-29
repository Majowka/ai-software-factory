#!/usr/bin/env bash
set -euo pipefail
b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
# Rebuild the PEM with 64-character lines: OpenSSL 3 rejects a key stored on one line (spaces or literal \n
# instead of line breaks), which is how a secret store may hand it over. A key without BEGIN/END lines is
# wrapped according to the detected format: PKCS#8 -> PRIVATE KEY, PKCS#1 -> RSA PRIVATE KEY (GitHub App keys).
pem_normalize() {
  local kind body
  kind="$(printf '%s' "$1" | sed -nE 's/.*-----BEGIN ([A-Z ]+)-----.*/\1/p' | head -n 1)"
  body="$(printf '%s' "$1" | sed -E 's/\\n/ /g; s/-----(BEGIN|END) [A-Z ]+-----//g' | tr -d ' \t\r\n')"
  if [ -z "$kind" ]; then
    if printf '%s' "$body" | openssl base64 -d -A 2>/dev/null | openssl asn1parse -inform DER 2>/dev/null \
      | sed -n 3p | grep -q 'SEQUENCE'; then kind="PRIVATE KEY"; else kind="RSA PRIVATE KEY"; fi
  fi
  printf -- '-----BEGIN %s-----\n%s\n-----END %s-----\n' "$kind" "$(printf '%s' "$body" | fold -w 64)" "$kind"
}
now="$(date +%s)"
header="$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)"
payload="$(printf '{"iat":%s,"exp":%s,"iss":"%s"}' "$((now - 60))" "$((now + 540))" "$GITHUB_APP_ID" | b64url)"
signature="$(printf '%s.%s' "$header" "$payload" | openssl dgst -sha256 -sign <(pem_normalize "$GITHUB_APP_PRIVATE_KEY") | b64url)"
# GH_APP_JWT_ONLY=1: print the App JWT itself (App endpoints such as /app/hook/deliveries, CronJob webhook-replay)
if [ -n "${GH_APP_JWT_ONLY:-}" ]; then printf '%s\n' "${header}.${payload}.${signature}"; exit 0; fi
# GH_APP_TOKEN_REPOSITORIES: repository names (no owner), like the ids. GH_APP_TOKEN_STRICT=1: a refused narrowed token is an
# error (exit 1), never the full token (the just-in-time token of conflict.sh).
# A narrower token (the reconcile container): GH_APP_TOKEN_REPOSITORY_IDS (ids, separated by commas or spaces) and
# GH_APP_TOKEN_PERMISSIONS ("issues=write,checks=read,..."). Refused by GitHub (a permission the App lacks, a
# repository outside the installation): said on stderr, and the full token is minted instead, so the caller keeps
# working (fail-open on scope, never on authentication).
# GH_APP_TOKEN_STRICT_REPOS (review.env): for a run on such a repository (REPO_FULL_NAME) without an explicit narrowing,
# mint a token for that repository only and never fall back to the full token (the full one reaches every repository of the
# installation, e.g. gitops that ArgoCD deploys from).
if [ -z "${GH_APP_TOKEN_REPOSITORY_IDS:-}${GH_APP_TOKEN_REPOSITORIES:-}${GH_APP_TOKEN_PERMISSIONS:-}" ] && [ -n "${REPO_FULL_NAME:-}" ]; then
  strict_repos="$( (set -a; . "${AGENT_CONFIG_DIR:-/config}/review.env" >/dev/null 2>&1; printf '%s' "${GH_APP_TOKEN_STRICT_REPOS:-}") 2>/dev/null || true)"
  if printf ' %s ' $strict_repos | grep -qiF " ${REPO_FULL_NAME} "; then
    GH_APP_TOKEN_REPOSITORIES="${REPO_FULL_NAME#*/}"; GH_APP_TOKEN_STRICT=1
  fi
fi
body=""
if [ -n "${GH_APP_TOKEN_REPOSITORY_IDS:-}${GH_APP_TOKEN_REPOSITORIES:-}${GH_APP_TOKEN_PERMISSIONS:-}" ]; then
  body="$(jq -cn --arg r "${GH_APP_TOKEN_REPOSITORY_IDS:-}" --arg n "${GH_APP_TOKEN_REPOSITORIES:-}" --arg p "${GH_APP_TOKEN_PERMISSIONS:-}" '
    (if $r != "" then {repository_ids: ($r | [splits("[ ,]+")] | map(select(. != "") | tonumber))} else {} end)
    + (if $n != "" then {repositories: ($n | [splits("[ ,]+")] | map(select(. != "")))} else {} end)
    + (if $p != "" then {permissions: ($p | [splits("[ ,]+")] | map(select(. != "") | split("=") | {key: .[0], value: .[1]}) | from_entries)} else {} end)')"
fi
mint() {
  # Retries: a GitHub 5xx while minting the token failed whole runs (2026-11-25)
  # the JWT goes in a 0600 temp file (-H @file), not in argv (visible in ps)
  local hf out rc=0; hf="$(umask 077; mktemp)" || return 1
  printf 'Authorization: Bearer %s.%s.%s\n' "$header" "$payload" "$signature" > "$hf" || { rm -f "$hf"; return 1; }
  out="$(curl -q -fsS --retry 4 --retry-all-errors --retry-delay 5 --connect-timeout 20 --max-time 60 -X POST \
    -H @"$hf" \
    -H "Accept: application/vnd.github+json" ${1:+--data "$1"} \
    "${GITHUB_API:-https://api.github.com}/app/installations/${GITHUB_APP_INSTALLATION_ID}/access_tokens")" || rc=$?
  rm -f "$hf"
  [ "$rc" = 0 ] || return "$rc"
  printf '%s' "$out" | jq -er .token
}
if [ -n "$body" ]; then
  mint "$body" && exit 0
  [ -z "${GH_APP_TOKEN_STRICT:-}" ] || { echo "gh-app-token: the narrowed token (${body}) was refused and GH_APP_TOKEN_STRICT is set" >&2; exit 1; }
  echo "gh-app-token: the narrowed token (${body}) was refused; minting the full token" >&2
fi
mint ""
