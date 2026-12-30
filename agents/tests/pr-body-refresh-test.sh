#!/usr/bin/env bash
# Test of pr_body_splice in agents/configmap-agent-config.yaml (pr-body.sh): the refreshed description gets the description, verification,
# plan and usage footer of the run that refreshes it, and nothing that a person added after the factory's footer is lost.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"
config="agents/agent-config/pr-body.sh"
[ -s "$config" ] || { echo "missing $config" >&2; exit 1; }
# shellcheck disable=SC1090
source "$config"

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
printf '### What changed and why\n- NEWDESC\n' > "$tmp/desc.md"
printf '### Verification (pipeline)\n\nNEWVERIFY\n' > "$tmp/verify.md"
printf '### Implementation plan\n- [ ] NEWPLAN\n' > "$tmp/plan.md"
printf '\n---\n<sub>AI factory: spent NEW</sub>\n<!-- ai-factory:usage {} -->\n' > "$tmp/usage.md"

fails=0
check() { # <name> <body> <expected substring...>; a leading ! means the text must not be there
  local name="$1" body="$2" out; shift 2
  out="$(printf '%s' "$body" | pr_body_splice "$tmp/desc.md" "$tmp/verify.md" "$tmp/plan.md" "$tmp/usage.md")" || { echo "FAIL $name: splice exited $?"; fails=$((fails + 1)); return; }
  for want in "$@"; do
    if [[ "$want" == '!'* ]]; then
      if [[ "$out" == *"${want:1}"* ]]; then echo "FAIL $name: has '${want:1}'"; fails=$((fails + 1)); fi
    else
      [[ "$out" == *"$want"* ]] || { echo "FAIL $name: lacks '$want'"; fails=$((fails + 1)); }
    fi
  done
  echo "ok   $name"
}

head_part=$'Closes #1\n\n### What changed and why\n- OLDDESC\n\n### Verification (pipeline)\n\nOLDVERIFY\n\n'
foot_part=$'---\n_Opened by the AI factory._\n\n---\n<sub>AI factory: spent OLD</sub>\n<!-- ai-factory:usage {} -->\n'

check "all parts, plain plan" "${head_part}<details><summary>Plan</summary>"$'\n\nOLDPLAN\n</details>\n\n'"$foot_part" \
  NEWDESC NEWVERIFY NEWPLAN "Plan of this run" '!OLDDESC' '!OLDVERIFY' '!OLDPLAN' '!spent OLD'
check "second refresh (plan label of an earlier one)" "${head_part}<details><summary>Plan of this run</summary>"$'\n\nOLDPLAN\n</details>\n\n'"$foot_part" \
  NEWPLAN '!OLDPLAN' '!spent OLD'
check "body without a plan gets the plan" "${head_part}${foot_part}" NEWPLAN "Plan of this run" '!OLDVERIFY' '!spent OLD'
check "text after the footer is kept as it is" "${head_part}${foot_part}"$'\nnote one\n\n---\n\nnote two\n' $'-->\n\nnote one' $'note one\n\n---\n\nnote two'

# Without the optional files the old sections stay, the plan is marked as the one of the first run
out="$(printf '%s' "${head_part}<details><summary>Plan</summary>"$'\n\nOLDPLAN\n</details>\n\n'"$foot_part" | pr_body_splice "$tmp/desc.md")"
for want in NEWDESC OLDVERIFY OLDPLAN "spent OLD"; do grep -qF -- "$want" <<<"$out" || { echo "FAIL no optional files: lacks '$want'"; fails=$((fails + 1)); }; done
echo "ok   no optional files"

# No new description (an empty first argument): the description stays, the pipeline parts are refreshed
out="$(printf '%s' "${head_part}<details><summary>Plan</summary>"$'\n\nOLDPLAN\n</details>\n\n'"$foot_part" | pr_body_splice "" "$tmp/verify.md" "$tmp/plan.md" "$tmp/usage.md")" || { echo "FAIL keep description: splice exited"; fails=$((fails + 1)); out=""; }
for want in OLDDESC NEWVERIFY NEWPLAN "Closes #1"; do [[ "$out" == *"$want"* ]] || { echo "FAIL keep description: lacks '$want'"; fails=$((fails + 1)); }; done
for no in OLDVERIFY OLDPLAN "spent OLD" "Description updated"; do [[ "$out" != *"$no"* ]] || { echo "FAIL keep description: has '$no'"; fails=$((fails + 1)); }; done
echo "ok   keep description"

# A body that is not the factory's shape is left alone (exit 1, nothing printed)
if out="$(printf 'A description of a person\n' | pr_body_splice "$tmp/desc.md" "$tmp/verify.md" "$tmp/plan.md" "$tmp/usage.md")"; then
  echo "FAIL foreign body: spliced"; fails=$((fails + 1))
else [ -z "$out" ] || { echo "FAIL foreign body: printed text"; fails=$((fails + 1)); }; echo "ok   foreign body"; fi

# plan_tick: only the steps the agent reported are ticked; a step not done keeps its box and gets the reason
printf '1 done\n2 not done: needs a cluster\n3 not\n4\n' > "$tmp/done.txt"
printf '### Implementation plan\n\n- [ ] one\n- [ ] two\n- [ ] three\n- [ ] four\n  - [ ] nested\n\n### Acceptance criteria\n1. x - [ ] not a step\n' > "$tmp/pt.md"
out="$(plan_tick "$tmp/done.txt" < "$tmp/pt.md")"
exp=$'### Implementation plan\n\n- [x] one\n- [ ] two _(not done: needs a cluster)_\n- [ ] three\n- [x] four\n  - [ ] nested\n\n### Acceptance criteria\n1. x - [ ] not a step'
[ "$out" = "$exp" ] || { echo "FAIL plan_tick"; printf '%s\n' "$out"; fails=$((fails + 1)); }
[ "$(plan_tick "$tmp/missing" < "$tmp/pt.md")" = "$(cat "$tmp/pt.md")" ] || { echo "FAIL plan_tick without file"; fails=$((fails + 1)); }
echo "ok   plan_tick"

# pr_body_caution: a red verification puts a marked warning on top of the description; a refresh renews or removes it
export PR_BODY_OUT="$tmp/out"; mkdir -p "$PR_BODY_OUT"
[ -z "$(pr_body_caution)" ] && echo "ok   no caution without verify-failed" || { echo "FAIL caution without verify-failed"; fails=$((fails + 1)); }
touch "$PR_BODY_OUT/verify-failed"
c="$(pr_body_caution)"
[[ "$c" == *'[!CAUTION]'* && "$c" == *'ai:needs-human'* && "$c" == *'verify-red:start'* ]] && echo "ok   caution with verify-failed" || { echo "FAIL caution text"; fails=$((fails + 1)); }
# the warning names the cause from verify-reason
printf 'Build red after 2 fix attempt(s): gate go failed, first error: FAIL mesh-bridge/internal/config\n\n' > "$PR_BODY_OUT/verify-reason"
c="$(pr_body_caution)"
[[ "$c" == *'> - Build red after 2 fix attempt(s): gate go failed'* && "$c" == *'#verification-pipeline'* ]] && echo "ok   caution names the cause" || { echo "FAIL caution cause: $c"; fails=$((fails + 1)); }
# the mirror's cause marker: only a left self-review blocker (the real vreason sentence), never a red build
printf 'A self-review blocker is left after the fix rounds: 1. [blocker] x\n' > "$PR_BODY_OUT/verify-reason"
c="$(pr_body_caution)"
[[ "$c" == *'<!-- factory:verify-red:cause self-review -->'* ]] && echo "ok   self-review cause marker" || { echo "FAIL self-review cause marker"; fails=$((fails + 1)); }
printf 'Build red after 2 fix attempt(s): gate go failed\n' > "$PR_BODY_OUT/verify-reason"
c="$(pr_body_caution)"
[[ "$c" != *'verify-red:cause'* ]] && echo "ok   no cause marker for a red build" || { echo "FAIL cause marker on red build"; fails=$((fails + 1)); }
grep -qF '<!-- factory:verify-red:cause self-review -->' agents/reconcile/mirror.sh && echo "ok   mirror reads the same marker" || { echo "FAIL mirror marker differs"; fails=$((fails + 1)); }
rm -f "$PR_BODY_OUT/verify-reason"
rm -f "$PR_BODY_OUT/verify-failed"

# pr_body_refresh renews the warning: added when verify-failed exists, not duplicated by a second refresh, removed (with its blank line)
# once a fix made verification pass; the rest of the description (also doubled blank lines) is left alone
mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$*" in
  *"pr ready"*) echo "$*" >> "$GH_READY"; [ "${GH_READY_FAIL:-0}" = 0 ] ;;
  *"--jq .draft"*) [ "${GH_DRAFT_FAIL:-0}" = 0 ] || exit 1; echo "${GH_DRAFT:-true}" ;;
  *"-X PATCH"*) [ "${GH_PATCH_FAIL:-0}" = 0 ] || exit 1; for a in "$@"; do case "$a" in body=*) printf '%s' "${a#body=}" > "$GH_OUT" ;; esac; done ;;
  *) cat "$GH_IN" ;;
esac
GH
chmod +x "$tmp/bin/gh"; export GH_IN="$tmp/body_in.md" GH_OUT="$tmp/body_out.md" GH_READY="$tmp/ready.log"
printf 'Resolves #5\n\n### What changed and why\nold\n\n\nkept double blank\n\n### Verification (pipeline)\n\nold verify\n\n---\n_Opened by the AI factory._\n' > "$GH_IN"
printf '### What changed and why\nnewer\n' > "$tmp/desc2.md"
touch "$PR_BODY_OUT/verify-failed"
PATH="$tmp/bin:$PATH" pr_body_refresh o/r 1 "$tmp/desc2.md" >/dev/null
cp "$GH_OUT" "$GH_IN"; PATH="$tmp/bin:$PATH" pr_body_refresh o/r 1 "$tmp/desc2.md" >/dev/null
out="$(cat "$GH_OUT")"
[ "$(grep -c 'verify-red:start' <<<"$out")" = 1 ] && [ "$(sed -n 1p <<<"$out")" = "Resolves #5" ] && [ "$(sed -n 3p <<<"$out")" = "<!-- factory:verify-red:start -->" ] \
  && grep -q '^<!-- factory:verify-red:end -->$' <<<"$out" && grep -q '^### What changed and why$' <<<"$out" \
  && echo "ok   refresh adds the warning once, on top" || { echo "FAIL refresh adds the warning"; printf '%s\n' "$out"; fails=$((fails + 1)); }
rm -f "$PR_BODY_OUT/verify-failed"; cp "$GH_OUT" "$GH_IN"; echo note > "$PR_BODY_OUT/verify-note.md"
PATH="$tmp/bin:$PATH" pr_body_refresh o/r 1 "$tmp/desc2.md" >/dev/null
rm -f "$PR_BODY_OUT/verify-note.md"
out="$(cat "$GH_OUT")"
[ "$(grep -c 'verify-red' <<<"$out")" = 0 ] && [ "$(sed -n 1,3p <<<"$out" | paste -sd'|')" = "Resolves #5||### What changed and why" ] \
  && echo "ok   refresh removes the warning after a green verification" || { echo "FAIL refresh removes the warning"; printf '%s\n' "$out"; fails=$((fails + 1)); }

# A green verification takes a draft that the red verification made out of the draft (mm#10133); never one that stays red, has a self-review
# remark left, was no draft of the factory (no warning block in the body), is no draft any more or comes from a run where verify did not run
red_body() { printf 'Resolves #5\n\n<!-- factory:verify-red:start -->\n> [!CAUTION]\n<!-- factory:verify-red:end -->\n\n### What changed and why\nold\n\n### Verification (pipeline)\n\nold verify\n\n---\n_Opened by the AI factory._\n'; }
plain_body() { printf 'Resolves #5\n\n### What changed and why\nold\n\n### Verification (pipeline)\n\nold verify\n\n---\n_Opened by the AI factory._\n'; }
undraft_case() { # <name> <body fn> <draft state> <files to create in PR_BODY_OUT> <expected ready calls>
  local name="$1" fn="$2" draft="$3" files="$4" want="$5" f n
  rm -f "$PR_BODY_OUT/verify-failed" "$PR_BODY_OUT/no-auto-merge" "$PR_BODY_OUT/verify-note.md" "$GH_READY"
  for f in $files; do : > "$PR_BODY_OUT/$f"; done
  [ -f "$PR_BODY_OUT/verify-note.md" ] && echo note > "$PR_BODY_OUT/verify-note.md"
  "$fn" > "$GH_IN"
  GH_DRAFT="$draft" PATH="$tmp/bin:$PATH" pr_body_refresh o/r 7 "$tmp/desc2.md" >/dev/null
  n="$( [ -f "$GH_READY" ] && grep -c 'pr ready 7 --repo o/r' "$GH_READY" || echo 0 )"
  [ "$n" = "$want" ] && echo "ok   $name" || { echo "FAIL $name: ready calls $n, want $want"; fails=$((fails + 1)); }
}
undraft_case "green after red: draft goes ready" red_body true "verify-note.md" 1
undraft_case "still red: stays draft" red_body true "verify-note.md verify-failed" 0
undraft_case "non-blocking self-review remark: still goes ready" red_body true "verify-note.md no-auto-merge" 1
undraft_case "no warning block (draft of a person): stays draft" plain_body true "verify-note.md" 0
undraft_case "already ready: no call" red_body false "verify-note.md" 0
undraft_case "verify did not run (no note): stays draft" red_body true "" 0
rm -f "$PR_BODY_OUT/verify-failed" "$PR_BODY_OUT/no-auto-merge" "$PR_BODY_OUT/verify-note.md"
# gh pr ready fails: the warning block stays in the description so the next green run retries
rm -f "$GH_READY"; echo note > "$PR_BODY_OUT/verify-note.md"; red_body > "$GH_IN"
GH_READY_FAIL=1 GH_DRAFT=true PATH="$tmp/bin:$PATH" pr_body_refresh o/r 7 "$tmp/desc2.md" >/dev/null
grep -q 'verify-red:start' "$GH_OUT" && echo "ok   failed undraft keeps the warning block (retry)" || { echo "FAIL failed undraft drops the warning block"; fails=$((fails + 1)); }
# no verification note / failed draft lookup: the block stays too (the draft is not settled in this run)
rm -f "$PR_BODY_OUT/verify-note.md"; red_body > "$GH_IN"
PATH="$tmp/bin:$PATH" pr_body_refresh o/r 7 "$tmp/desc2.md" >/dev/null
grep -q 'verify-red:start' "$GH_OUT" && echo "ok   no verification note keeps the warning block" || { echo "FAIL no note drops the warning block"; fails=$((fails + 1)); }
echo note > "$PR_BODY_OUT/verify-note.md"; red_body > "$GH_IN"
GH_DRAFT_FAIL=1 PATH="$tmp/bin:$PATH" pr_body_refresh o/r 7 "$tmp/desc2.md" >/dev/null
grep -q 'verify-red:start' "$GH_OUT" && echo "ok   failed draft lookup keeps the warning block" || { echo "FAIL failed lookup drops the warning block"; fails=$((fails + 1)); }
# a failed description PATCH is reported by the exit status
red_body > "$GH_IN"
if GH_PATCH_FAIL=1 PATH="$tmp/bin:$PATH" pr_body_refresh o/r 7 "$tmp/desc2.md" >/dev/null; then echo "FAIL failed PATCH reported as success"; fails=$((fails + 1)); else echo "ok   failed PATCH keeps its exit status"; fi
rm -f "$PR_BODY_OUT/verify-note.md"


# pr_workflow_note (workflow guard refusals of the run, out/workflow-denied): nothing without the file, a note naming the files with it, and it is in the description
wo="$(mktemp -d)"; trap 'rm -rf "$tmp" "$wo"' EXIT
[ -z "$(PR_BODY_OUT="$wo" pr_workflow_note)" ] && echo "ok   workflow note: none without a refusal" || { echo "FAIL workflow note without a refusal"; fails=$((fails + 1)); }
printf '%s\n' '/workspace/repo/.github/workflows/shared-security-scan.yml' 'this `command`' > "$wo/workflow-denied"
n="$(PR_BODY_OUT="$wo" pr_workflow_note)"
if [[ "$n" == *"shared-security-scan.yml"* && "$n" == *"a person has to make it"* && "$n" != *'`command`'* ]]; then echo "ok   workflow note: names the file, strips backticks"; else echo "FAIL workflow note: $n"; fails=$((fails + 1)); fi
# the description carries the note right after the Resolves line
out="$(PR_BODY_OUT="$wo" pr_body 7 2>/dev/null)" || true
[[ "$out" == *"shared-security-scan.yml"* ]] && echo "ok   workflow note: in the description" || { echo "FAIL workflow note not in pr_body"; fails=$((fails + 1)); }
[ "$fails" -eq 0 ] || { echo "$fails failed"; exit 1; }
echo "all passed"

