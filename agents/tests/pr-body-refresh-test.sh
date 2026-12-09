#!/usr/bin/env bash
# Test of pr_body_splice in agents/configmap-agent-config.yaml (pr-body.sh): the refreshed description gets the description, verification,
# plan and usage footer of the run that refreshes it, and nothing that a person added after the factory's footer is lost.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"
config="agents/configmap-agent-config.yaml"

script="$(awk '
  /^  pr-body\.sh: \|/ { inside = 1; next }
  inside && /^  [^ ]/ { inside = 0 }
  inside { sub(/^    /, ""); print }
' "$config")"
[ -n "$script" ] || { echo "could not extract pr-body.sh from $config" >&2; exit 1; }
# shellcheck disable=SC1090
source <(printf '%s\n' "$script")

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

[ "$fails" -eq 0 ] || { echo "$fails failed"; exit 1; }
echo "all passed"
