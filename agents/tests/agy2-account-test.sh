#!/usr/bin/env bash
# Second agy account (unit gemini2 in AGY_POOLS, agent-run.sh): own Lease per account, pool Lease llm-block-agy-gemini only when BOTH accounts are closed.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
src="$repo_root/agents/agent-config/agent-run.sh"
pick() { local v="${!1:-}"; echo "${v:-$2}"; }
eval "$(sed -n '/^agy_pool_re() {/p;/^agy_has2() {/p;/^agy_unit_lease() {/,/^}/p;/^agy_gemini_sync() {/,/^}/p;/^agy_lease_set() {/p;/^agy_login() {/,/^}/p;/^agy_unit_account() {/p' "$src")"
d="$(mktemp -d)"; trap 'rm -rf "$d"' EXIT
log="$d/set.log"; : > "$log"
declare -A until_of
llm_block_set() { printf '%s %s\n' "$1" "$2" >> "$log"; until_of[$1]="$2"; }
llm_block_until() { echo "${until_of[$1]:-0}"; }
now="$(date +%s)"

# without gemini2 in AGY_POOLS nothing changes: the first account uses the pool Lease itself
unset AGY_POOLS
[ "$(agy_unit_lease gemini)" = agy-gemini ] && [ "$(agy_unit_lease claude)" = agy-claude ] && ok "one account: Leases as before" || fail "one account leases"
agy_lease_set gemini $((now + 600)) x
[ "$(cat "$log")" = "agy-gemini $((now + 600))" ] && ok "one account: pool Lease written directly" || fail "one account: $(cat "$log")"

# with gemini2: account Leases, pool Lease only when both are closed
: > "$log"; until_of=()
AGY_POOLS="gemini claude gemini2"
[ "$(agy_unit_lease gemini)" = agy-gemini-a1 ] && [ "$(agy_unit_lease gemini2)" = agy-gemini-a2 ] && ok "two accounts: own Lease per account" || fail "two account leases"
[ "$(agy_pool_re gemini2)" = Gemini ] && ok "gemini2 reads the Gemini group of its own usage reading" || fail "pool_re"
agy_lease_set gemini $((now + 600)) x
if grep -q '^agy-gemini ' "$log"; then fail "pool Lease too early"; else ok "account 1 closed alone: pool Lease not written (agy stays open for the dispatcher)"; fi
agy_lease_set gemini2 $((now + 9000)) x
grep -q "^agy-gemini $((now + 600))\$" "$log" && ok "both closed: pool Lease until the earlier reopening" || fail "both closed: $(cat "$log")"
# account 1 reopens (Lease expired), account 2 stays closed: the pool Lease is not extended
: > "$log"; until_of[agy-gemini-a1]=$((now - 5))
agy_gemini_sync
[ ! -s "$log" ] && ok "one account open: nothing written" || fail "sync wrote $(cat "$log")"
[ "$(agy_unit_account gemini2)" = 2 ] && [ "$(agy_unit_account gemini)" = 1 ] && ok "unit -> account" || fail account
# logins come from their own secrets
a="$d/a"; b="$d/b"; mkdir "$a" "$b" "$d/h1" "$d/h2"
echo one > "$a/f"; echo two > "$b/f"
AGY_AUTH="$(tar -czf - -C "$a" f | base64 -w0)"; AGY_AUTH_2="$(tar -czf - -C "$b" f | base64 -w0)"
agy_login 1 "$d/h1"; agy_login 2 "$d/h2"
[ "$(cat "$d/h1/f")" = one ] && [ "$(cat "$d/h2/f")" = two ] && ok "agy_login unpacks the login of the right account" || fail login
AGY_AUTH_2=""; if agy_login 2 "$d/h2"; then fail "empty login"; else ok "no second login: agy_login fails"; fi
# a broken archive must not overwrite the active login (staging)
echo keep > "$d/h2/f"; AGY_AUTH_2="$(tar -czf - -C "$b" f | base64 -w0 | head -c 40)"
if agy_login 2 "$d/h2"; then fail "broken archive accepted"; fi
[ "$(cat "$d/h2/f")" = keep ] && ok "a broken archive leaves the active login untouched" || fail "login overwritten by a broken archive"
echo "agy2-account-test: passed"
