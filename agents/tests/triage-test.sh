#!/usr/bin/env bash
# Tests of the triage (triage-spec.sh and plan_spec_rules in agents/configmap-agent-config.yaml), with a stubbed engine
# (the files the agent writes are fixtures) and a stub gh that logs its calls:
#   - a business-only issue gets the section '## Specyfikacja techniczna' with every field, below the original text
#   - size L (or several goals) is labeled `requirements` for the requirements agent; S/M is not
#   - a second triage replaces the spec instead of adding another one
#   - questions instead of a spec: posted once, label ai:needs-human, the description untouched
#   - an incomplete spec fails the run
#   - the planner prompt: no spec section -> nothing added (works as today); with a spec -> plan from it
# Needs bash, jq, awk, python3 (PyYAML). Uses /workspace/out like the pipeline (files it creates there are removed).
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d)"
fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

export AGENT_CONFIG_DIR="$tmp/config"; mkdir -p "$AGENT_CONFIG_DIR"
python3 - "$repo_root/agents/configmap-agent-config.yaml" "$AGENT_CONFIG_DIR" <<'EOF'
import sys, yaml
data = yaml.safe_load(open(sys.argv[1]))["data"]
for key in ("plan-spec.sh", "triage-spec.sh", "triage.env"):
    open(f"{sys.argv[2]}/{key}", "w").write(data[key])
EOF

# plan_post_questions works in /workspace like the pipeline: keep whatever was there
mkdir -p /workspace/out
saved="$tmp/saved"; mkdir -p "$saved"
for f in /workspace/skip /workspace/issue.md /workspace/out/spec.md /workspace/out/triage.json /workspace/out/questions.md \
         /workspace/out/questions-comment.md /workspace/out/body.md /workspace/out/new-body.md /workspace/out/comment.md; do
  [ -e "$f" ] && cp "$f" "$saved/$(printf '%s' "$f" | tr / _)"
done
cleanup() {
  rm -f /workspace/skip /workspace/issue.md /workspace/out/{spec.md,triage.json,questions.md,questions-comment.md,body.md,new-body.md,comment.md}
  for s in "$saved"/*; do [ -e "$s" ] && cp "$s" "$(basename "$s" | tr _ /)"; done
  [ -n "${KEEP:-}" ] || rm -rf "$tmp"
}
trap cleanup EXIT

# Stub gh: GET of the issue answers $FIX/body.md, a PATCH stores the new body in $FIX/patched.json, the rest is logged
mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "gh $*" >> "$FIX/calls.log"
method=GET; input=""; jqx=""; args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[i]}" in
    -X) method="${args[i+1]}"; i=$((i + 1)) ;;
    --input) input="${args[i+1]}"; i=$((i + 1)) ;;
    --jq|-q) jqx="${args[i+1]}"; i=$((i + 1)) ;;
  esac
done
if [ "$1" = api ] && [ "$method" = GET ]; then
  jq -n --rawfile b "$FIX/body.md" '{body: $b}' | jq -r "${jqx:-.}"
elif [ "$1" = api ] && [ "$method" = PATCH ]; then
  cat > "$FIX/patched.json"; echo '{}'
elif [ "$1" = issue ] && [ "$2" = comment ]; then
  for ((i = 0; i < ${#args[@]}; i++)); do [ "${args[i]}" = --body-file ] && cp "${args[i+1]}" "$FIX/comment-$(ls "$FIX" | grep -c '^comment-').md"; done
fi
exit 0
EOF
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" REPO_FULL_NAME=Majowka/example GH_TOKEN=x

# A business-only issue
business='Klienci skarżą się, że nie wiedzą, kiedy ich zamówienie zostanie wysłane.
Chcemy, żeby w panelu klienta było widać przewidywaną datę wysyłki.'

# The stubbed engine: what the agent writes for size $1, goals $2
engine() {
  cat > /workspace/out/spec.md <<SPEC
### Cel biznesowy
Klient widzi przewidywaną datę wysyłki i nie musi pytać obsługi.

### Zakres
- Panel klienta pokazuje datę wysyłki przy zamówieniu.

### Poza zakresem
- Powiadomienia e-mail.

### Moduły i pliki
- \`app/orders/views.py\` — widok zamówienia.

### Kryteria akceptacji
1. Zamówienie opłacone pokazuje datę wysyłki — Test: tests/test_orders.py::test_ship_date
2. Zamówienie bez płatności nie pokazuje daty — Test: tests/test_orders.py::test_no_ship_date

### Zależności
- Brak.

### Rozmiar
$1 — jeden widok i jedna funkcja.
SPEC
  printf '{"size": "%s", "goals": %s}\n' "$1" "$2" > /workspace/out/triage.json
}
# run_triage <size> <goals> [body]: fresh fixture dir, engine output, triage_publish
run_triage() {
  export FIX="$tmp/fix-$RANDOM$RANDOM"; mkdir -p "$FIX"; : > "$FIX/calls.log"
  printf '%s' "${3:-$business}" > "$FIX/body.md"
  rm -f /workspace/skip /workspace/out/{spec.md,triage.json,questions.md,questions-comment.md}
  printf '# Issue #7: Data wysyłki\n\n%s\n' "${3:-$business}" > /workspace/issue.md
  [ "$1" = none ] || engine "$1" "$2"
  ( set -euo pipefail; source "$AGENT_CONFIG_DIR/triage-spec.sh"; triage_publish 7 "opencode test" ) > "$FIX/out.log" 2>&1
  echo $? > "$FIX/rc"
}
body_of() { jq -r .body "$FIX/patched.json"; }

# 1. Business-only issue, size M: the spec with every field, under the original text; no `requirements`
run_triage M 1
check "spec: run succeeds" '[ "$(cat "$FIX/rc")" = 0 ]'
check "spec: description patched" '[ -s "$FIX/patched.json" ]'
check "spec: original text first" '[ "$(body_of | head -n 2)" = "$business" ]'
check "spec: marker and section heading" 'body_of | grep -qxF "<!-- ai-factory:spec -->" && body_of | grep -qxF "## Specyfikacja techniczna"'
for h in "Cel biznesowy" "Zakres" "Poza zakresem" "Moduły i pliki" "Kryteria akceptacji" "Zależności" "Rozmiar"; do
  check "spec: field '$h'" 'body_of | grep -qxF "### $h"'
done
check "spec: criteria in the plan format" '[ "$(body_of | grep -cE "^[0-9]+\. .* — Test: ")" = 2 ]'
check "spec: no requirements label for M" '! grep -q "labels\[\]=requirements" "$FIX/calls.log"'
check "spec: ai:needs-human removed" 'grep -q "DELETE repos/Majowka/example/issues/7/labels/ai%3Aneeds-human" "$FIX/calls.log"'
check "spec: result comment names the size" 'grep -q "Size M" "$FIX/comment-0.md"'
check "spec: not queued (repo not in TRIAGE_AUTO_QUEUE_S)" '! grep -q "labels\[\]=ai:queued" "$FIX/calls.log"'
first_body="$(body_of)"

# 2. A second triage replaces the spec
run_triage S 1 "$first_body"
check "retriage: one spec section" '[ "$(body_of | grep -cxF "<!-- ai-factory:spec -->")" = 1 ] && [ "$(body_of | grep -cxF "### Rozmiar")" = 1 ]'
check "retriage: original text kept" '[ "$(body_of | head -n 2)" = "$business" ]'
check "retriage: new size" 'body_of | grep -qE "^S — "'

# 3. Size L -> epic for the requirements agent; several goals too
run_triage L 1
check "size L: labeled requirements" 'grep -q "POST repos/Majowka/example/issues/7/labels -f labels\[\]=requirements" "$FIX/calls.log"'
check "size L: comment says the requirements agent splits it" 'grep -q "requirements agent" "$FIX/comment-0.md"'
run_triage M 2
check "two goals: labeled requirements" 'grep -q "labels\[\]=requirements" "$FIX/calls.log"'

# 4. Size S in a repository that auto-queues S
echo 'TRIAGE_AUTO_QUEUE_S="Majowka/other Majowka/example"' > "$AGENT_CONFIG_DIR/triage.env"
run_triage S 1
check "auto-queue S: labeled ai:queued" 'grep -q "labels\[\]=ai:queued" "$FIX/calls.log"'
echo 'TRIAGE_AUTO_QUEUE_S=""' > "$AGENT_CONFIG_DIR/triage.env"

# 5. No triage.json: the size comes from the '### Rozmiar' section
run_triage L 1; rm -f /workspace/out/triage.json
( source "$AGENT_CONFIG_DIR/triage-spec.sh"; triage_check && echo "$TRIAGE_SIZE" ) > "$tmp/size" 2>&1
check "size from the spec section" '[ "$(cat "$tmp/size")" = L ]'

# 6. Incomplete spec: the run fails, the description is not touched
run_triage none 1
check "no spec: run fails" '[ "$(cat "$FIX/rc")" != 0 ]'
check "no spec: description untouched" '[ ! -e "$FIX/patched.json" ]'
engine M 1; sed -i '/^### Poza zakresem/d' /workspace/out/spec.md
( source "$AGENT_CONFIG_DIR/triage-spec.sh"; triage_check ) > "$tmp/check" 2>&1
check "missing field: rejected and named" 'grep -q "Poza zakresem" "$tmp/check"'

# 7. Questions instead of a spec: posted, ai:needs-human, description untouched; not a second time
run_triage none 1
printf '### Questions before the technical spec\n1. Dla kogo? Assumed: klient. Changes: widok.\n2. a\n3. b\n4. c\n' > /workspace/out/questions.md
( source "$AGENT_CONFIG_DIR/triage-spec.sh"; triage_publish 7 ) > "$FIX/out.log" 2>&1
check "questions: posted with the marker" 'grep -qF "<!-- ai-factory:questions -->" "$FIX/comment-0.md"'
check "questions: at most 3" '! grep -q "^4\." "$FIX/comment-0.md"'
check "questions: answer with @ai triage" 'grep -qF "\`@ai triage\`" "$FIX/comment-0.md"'
check "questions: labeled ai:needs-human" 'grep -q "labels\[\]=ai:needs-human" "$FIX/calls.log"'
check "questions: description untouched" '[ ! -e "$FIX/patched.json" ]'
printf '\n### klaudiuszai[bot]\n<!-- ai-factory:questions -->\n' >> /workspace/issue.md
engine M 1
printf '### Questions before the technical spec\n1. again?\n' > /workspace/out/questions.md
: > "$FIX/calls.log"; rm -f "$FIX"/comment-*
( source "$AGENT_CONFIG_DIR/triage-spec.sh"; triage_publish 7 ) > "$FIX/out.log" 2>&1
check "questions once: second round ignored, spec written" '[ -s "$FIX/patched.json" ] && ! grep -q "ai:needs-human" <(grep POST "$FIX/calls.log")'

# 8. Triage prompt: every field, questions only before the first round
( source "$AGENT_CONFIG_DIR/triage-spec.sh"
  printf '# Issue\n%s\n' "$business" > "$tmp/issue-a.md"
  triage_prompt "$tmp/issue-a.md" "odpowiedzi" > "$tmp/prompt-a"
  printf '# Issue\n<!-- ai-factory:questions -->\n' > "$tmp/issue-b.md"
  triage_prompt "$tmp/issue-b.md" "" > "$tmp/prompt-b" )
for h in "Cel biznesowy" "Zakres" "Poza zakresem" "Moduły i pliki" "Kryteria akceptacji" "Zależności" "Rozmiar"; do
  check "prompt: field '$h'" 'grep -qxF "### $h" "$tmp/prompt-a"'
done
check "prompt: issue and comment included" 'grep -qF "przewidywaną datę" "$tmp/prompt-a" && grep -qF "odpowiedzi" "$tmp/prompt-a"'
check "prompt: may ask questions the first time" 'grep -q "questions.md" "$tmp/prompt-a"'
check "prompt: does not ask again" 'grep -q "do not ask again" "$tmp/prompt-b" && ! grep -q "questions.md" "$tmp/prompt-b"'

# 9. Planner: without a spec nothing changes, with one it plans from it
( source "$AGENT_CONFIG_DIR/plan-spec.sh"
  printf '# Issue\n%s\n' "$business" > "$tmp/plain.md"
  plan_spec_rules "$tmp/plain.md" > "$tmp/rules-plain"
  printf '%s\n' "$first_body" > "$tmp/spec.md"
  plan_spec_rules "$tmp/spec.md" > "$tmp/rules-spec"
  plan_spec_rules > "$tmp/rules-none" )
check "planner: no spec section -> prompt unchanged" '[ ! -s "$tmp/rules-plain" ] && [ ! -s "$tmp/rules-none" ]'
check "planner: spec section -> plan from the spec" 'grep -q "Specyfikacja techniczna" "$tmp/rules-spec" && grep -q "acceptance criteria are the plan" "$tmp/rules-spec"'

# The issue-agent questions footer is unchanged by the footer parameter
( cd "$tmp"; source "$AGENT_CONFIG_DIR/plan-spec.sh"; export FIX="$tmp/fix-plan"; mkdir -p "$FIX"; : > "$FIX/calls.log"
  printf '### Questions before implementing\n1. x?\n' > /workspace/out/questions.md
  plan_post_questions 7 >/dev/null 2>&1 )
check "plan questions: default footer answers with @ai" 'grep -qF "starts with \`@ai\` and answers" "$tmp/fix-plan/comment-0.md"'

echo
if [ "$fails" -gt 0 ]; then echo "$fails test(s) failed"; exit 1; fi
echo "all triage tests passed"
