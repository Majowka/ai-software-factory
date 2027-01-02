#!/usr/bin/env bash
# Tests of #76: who may start the factory from a requirements issue, and as whom its task issues (req-N) run.
#   - requirements-scan starts nothing (and comments once) when the label was applied by someone without write
#   - applied by the bot's triage: the actor from the bot's spec-meta comment counts
#   - the run carries the actor (param + annotation); create-issues writes it as a marker into each task issue
#   - authorize-author: a bot-created req-N issue runs as its marker's actor (write needed); a marker in an issue that
#     the bot did not write is ignored; a bot issue without a marker is allowed as before
# Needs bash, jq, python3 (PyYAML). gh and curl are stubbed.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }
python3 - "$repo_root" "$w" <<'PY'
import sys, yaml
root, w = sys.argv[1], sys.argv[2]
open(f"{w}/requirements-lib.sh", "w").write(open(f"{root}/agents/agent-config/requirements-lib.sh").read())
cj = yaml.safe_load(open(f"{root}/tekton/cronjob-requirements-scan.yaml"))
open(f"{w}/scan.sh", "w").write(cj["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["args"][0])
t = yaml.safe_load(open(f"{root}/tekton/task-authorize-author.yaml"))
open(f"{w}/authorize.sh", "w").write(t["spec"]["steps"][0]["script"])
ci = yaml.safe_load(open(f"{root}/tekton/task-create-issues.yaml"))
open(f"{w}/create.sh", "w").write(ci["spec"]["steps"][0]["script"])
PY
mkdir -p "$w/config" "$w/gh"
cp "$w/requirements-lib.sh" "$w/config/requirements-lib.sh"
printf '#!/bin/sh\necho token\n' > "$w/config/gh-app-token.sh"
# Every path /config/ -> $w/config/, Tekton result paths -> files
for f in scan authorize create; do
  sed -e "s#/tmp/#$w/#g" -e "s#/workspace/#$w/workspace/#g" -e "s#/config/#$w/config/#g" -e "s#\$(results.actor.path)#$w/actor.result#g" "$w/$f.sh" > "$w/$f.run.sh"
done

# gh stub: answers from $w/gh/<name>.json files, logs every call
cat > "$w/bin-gh" <<'EOF2'
gh() {
  echo "gh $*" >> "$W/gh.log"
  local jqf=""; local args=("$@") i path=""
  for ((i = 0; i < ${#args[@]}; i++)); do [ "${args[$i]}" = --jq ] && jqf="${args[$((i + 1))]}"; done
  case "$1 $2" in
    "repo view") echo master; return ;;
    "issue list") cat "$W/gh/issues.json"; return ;;
    "label create") return ;;
    "issue view") echo '{"labels":[]}' | jq -r '.labels[].name'; return ;;
    "issue create") echo "body: $(cat "${args[$(( ${#args[@]} - 3 ))]}" 2>/dev/null)" >> "$W/gh.log"
      for ((i = 0; i < ${#args[@]}; i++)); do [ "${args[$i]}" = --body-file ] && cp "${args[$((i + 1))]}" "$W/created.md"; done
      echo "https://github.com/o/r/issues/77"; return ;;
  esac
  [ "$1" = api ] || return 0
  for a in "${args[@]:1}"; do case "$a" in repos/*) path="$a"; break ;; esac; done
  local f=""
  case "$path" in
    */collaborators/*/permission) f="$W/gh/perm-$(basename "$(dirname "$path")").json"; [ -f "$f" ] || f="$W/gh/perm-none.json" ;;
    */issues/*/events) f="$W/gh/events-${path//[^0-9]/}.json" ;;
    */issues/*/comments)
      if printf '%s ' "${args[@]}" | grep -q -- '-F body='; then echo "comment $path" >> "$W/gh.log"; echo 1; return; fi
      f="$W/gh/comments-$(echo "$path" | sed 's#.*/issues/\([0-9]*\)/comments#\1#').json" ;;
    */issues/comments/*) return ;;
    */issues/*) f="$W/gh/issue-${path##*/}.json" ;;
  esac
  [ -f "$f" ] || f="$W/gh/empty.json"
  if [ -n "$jqf" ]; then jq -r "$jqf" "$f"; else cat "$f"; fi
}
EOF2
echo '[]' > "$w/gh/empty.json"; echo '{"permission":"none"}' > "$w/gh/perm-none.json"
echo '{"permission":"write"}' > "$w/gh/perm-kamcio2603.json"; echo '{"permission":"read"}' > "$w/gh/perm-outsider.json"
export W="$w"

# ------------------------------------------------------------------ requirements-scan
jq -n '[{number: 1, title: "Form", body: "a"}, {number: 2, title: "Triaged", body: "b"}, {number: 3, title: "Maintainer", body: "c"}]' > "$w/gh/issues.json"
jq -n '[{event: "labeled", label: {name: "requirements"}, actor: {login: "outsider"}}]' > "$w/gh/events-1.json"
jq -n '[{event: "labeled", label: {name: "requirements"}, actor: {login: "klaudiuszai[bot]"}}]' > "$w/gh/events-2.json"
jq -n '[{user: {login: "outsider"}, body: "<!-- ai-factory:spec-meta {\"actor\":\"outsider\"} -->"},
        {user: {login: "klaudiuszai[bot]"}, body: "x\n<!-- ai-factory:spec-meta {\"sha\":\"s\",\"actor\":\"kamcio2603\"} -->\n## Spec"}]' > "$w/gh/comments-2.json"
jq -n '[{event: "labeled", label: {name: "requirements"}, actor: {login: "someone"}}, {event: "labeled", label: {name: "requirements"}, actor: {login: "kamcio2603"}}]' > "$w/gh/events-3.json"
scan() {
  : > "$w/gh.log"; : > "$w/posted.log"
  ( export REPOS=o/r MAX_OPEN=3 NAMESPACE=ai-factory HOME="$w"
    source "$w/bin-gh"
    curl() { local d=""; while [ $# -gt 0 ]; do [ "$1" = --data-binary ] && d="${2#@}"; shift; done; [ -n "$d" ] && cat "$d" >> "$W/posted.log" && echo >> "$W/posted.log"; printf 201; }
    mkdir -p "$w/sa"; cd "$w"
    bash -c "source '$w/bin-gh'; $(declare -f curl); $(sed 's#/var/run/secrets/kubernetes.io/serviceaccount#'"$w"'/sa#' "$w/scan.run.sh")" > "$w/scan.log" 2>&1 )
}
mkdir -p "$w/sa"; : > "$w/sa/token"; : > "$w/sa/ca.crt"
scan
grep -q '"issue".*"1"\|"value":"1"' "$w/posted.log" && bad "a run for #1 (label by an issue form of a user without write)" \
  || { grep -q "#1: analyze refused, outsider applied requirements without write" "$w/scan.log" && ok "scan: requirements applied by a user without write starts nothing"; } \
  || bad "scan #1: $(cat "$w/scan.log")"
grep -q "comment repos/o/r/issues/1/comments" "$w/gh.log" && ok "scan: the refusal is explained in a comment" || bad "no refusal comment"
r2="$(jq -c 'select(.spec.params[] | select(.name == "issue" and .value == "2"))' "$w/posted.log" 2>/dev/null)"
[ "$(jq -r '.spec.params[] | select(.name == "actor") | .value' <<<"$r2")" = kamcio2603 ] \
  && [ "$(jq -r '.metadata.annotations["ai-factory/actor"]' <<<"$r2")" = kamcio2603 ] \
  && ok "scan: labeled by the bot's triage -> the actor from the bot's spec-meta, on the run (param + annotation)" || bad "scan #2: $r2 $(cat "$w/scan.log")"
r3="$(jq -c 'select(.spec.params[] | select(.name == "issue" and .value == "3"))' "$w/posted.log" 2>/dev/null)"
[ "$(jq -r '.spec.params[] | select(.name == "actor") | .value' <<<"$r3")" = kamcio2603 ] && ok "scan: the last person to apply the label is the actor" || bad "scan #3: $r3"
# The refusal comment is posted once
jq -n '[{user: {login: "klaudiuszai[bot]"}, body: "<!-- ai-factory:requirements-unauthorized outsider -->\nx"}]' > "$w/gh/comments-1.json"
scan
grep -q "comment repos/o/r/issues/1/comments" "$w/gh.log" && bad "refusal posted twice" || ok "scan: the refusal comment is not repeated"

# ------------------------------------------------------------------ create-issues writes the actor marker
create() { # actor
  : > "$w/gh.log"; rm -f "$w/created.md"; mkdir -p "$w/workspace/out"
  echo '[{"id":"one","title":"T","body":"B"}]' > "$w/workspace/out/issues.json"; echo h > "$w/workspace/out/hash"
  ( export REPO_FULL_NAME=o/r ISSUE_NUMBER=2 MODE=analyze MAX_OPEN=3 ACTOR="$1" HOME="$w"
    bash -c "source '$w/bin-gh'; $(cat "$w/create.run.sh")" > "$w/create.log" 2>&1 ); echo $?
}
[ "$(create kamcio2603)" = 0 ] && grep -qx '<!-- ai-factory:actor {"actor":"kamcio2603","from":"o/r#2"} -->' "$w/created.md" \
  && ok "create-issues: every task issue carries the actor marker" || bad "create: $(cat "$w/create.log") $(cat "$w/created.md" 2>/dev/null)"
[ "$(create outsider)" != 0 ] && [ ! -f "$w/created.md" ] && ok "create-issues: an actor without write creates no issue" || bad "create by outsider"

# ------------------------------------------------------------------ authorize-author
authorize() { # author issue [started-by]
  : > "$w/gh.log"; rm -f "$w/actor.result"
  ( export REPO_FULL_NAME=o/r AUTHOR="$1" BOT_LOGIN='klaudiuszai[bot]' ISSUE="$2" ALLOWED_BOTS='renovate[bot]' GUARD_BOT='github-actions[bot]' GUARD_TITLE='fix: develop CI red twice: ' GUARD_REPO="${GUARD_REPO_T:-o/r}" STARTED_BY="${3:-person}"
    bash -c "source '$w/bin-gh'; $(cat "$w/authorize.run.sh")" > "$w/auth.log" 2>&1 ); echo "$? $(cat "$w/actor.result" 2>/dev/null)"
}
jq -n '{user: {login: "klaudiuszai[bot]"}, body: "<!-- requirements:2:one -->\n<!-- ai-factory:actor {\"actor\":\"kamcio2603\",\"from\":\"o/r#2\"} -->\n\nB"}' > "$w/gh/issue-77.json"
[ "$(authorize 'klaudiuszai[bot]' 77)" = "0 kamcio2603" ] && ok "authorize: a req-N issue runs as its actor (write: allowed)" || bad "authorize 77: $(cat "$w/auth.log")"
jq -n '{user: {login: "klaudiuszai[bot]"}, body: "<!-- ai-factory:actor {\"actor\":\"outsider\",\"from\":\"o/r#1\"} -->"}' > "$w/gh/issue-78.json"
[ "$(authorize 'klaudiuszai[bot]' 78 | cut -d' ' -f1)" != 0 ] && ok "authorize: a req-N issue whose actor has no write is rejected" || bad "authorize 78: $(cat "$w/auth.log")"
jq -n '{user: {login: "outsider"}, body: "<!-- ai-factory:actor {\"actor\":\"kamcio2603\",\"from\":\"o/r#2\"} -->"}' > "$w/gh/issue-79.json"
[ "$(authorize outsider 79 | cut -d' ' -f1)" != 0 ] && ok "authorize: a forged actor marker in an issue the bot did not write is ignored" || bad "authorize 79: $(cat "$w/auth.log")"
( source "$w/bin-gh"; source "$w/requirements-lib.sh"
  [ -z "$(issue_actor "$(cat "$w/gh/issue-79.json")")" ] ) && ok "issue_actor: only the bot's own issue counts" || bad "issue_actor read a forged marker"
jq -n '{user: {login: "klaudiuszai[bot]"}, body: "plain"}' > "$w/gh/issue-80.json"
[ "$(authorize 'klaudiuszai[bot]' 80)" = "0 klaudiuszai[bot]" ] && ok "authorize: a bot issue without a marker is allowed as before" || bad "authorize 80: $(cat "$w/auth.log")"
[ "$(authorize 'renovate[bot]' "")" = "0 renovate[bot]" ] && ok "authorize: renovate[bot] is allowed" || bad "authorize renovate: $(cat "$w/auth.log")"
# the develop red-twice guard (github-actions[bot]): only its own issue shape; everything else of that bot stays rejected
g() { jq -n --arg u "$1" --arg t "$2" --arg l "$3" --argjson pr "$4" '{user: {login: $u}, title: $t, labels: [{name: $l}], body: "x"} + (if $pr then {pull_request: {}} else {} end)' > "$w/gh/issue-$5.json"; }
g 'github-actions[bot]' 'fix: develop CI red twice: smoke / x' bug false 101
g 'github-actions[bot]' 'chore: something else' bug false 102
g 'github-actions[bot]' 'fix: develop CI red twice: smoke / x' bug true 103
g 'github-actions[bot]' 'fix: develop CI red twice: smoke / x' question false 104
g outsider 'fix: develop CI red twice: smoke / x' bug false 105
[ "$(authorize 'github-actions[bot]' 101 webhook)" = "0 github-actions[bot]" ] && ok "authorize: the red-twice guard issue of github-actions[bot] is allowed" || bad "authorize 101: $(cat "$w/auth.log")"
[ "$(GUARD_REPO_T=o/other authorize 'github-actions[bot]' 101 webhook | cut -d' ' -f1)" != 0 ] && ok "authorize: the guard issue of another repository stays rejected" || bad "authorize 101 other repo"
[ "$(authorize 'github-actions[bot]' 101 | cut -d' ' -f1)" != 0 ] && ok "authorize: a comment-style run (not started by the new issue) of github-actions[bot] stays rejected" || bad "authorize 101 person"
[ "$(authorize 'github-actions[bot]' 102 webhook | cut -d' ' -f1)" != 0 ] && ok "authorize: another issue of github-actions[bot] stays rejected" || bad "authorize 102"
[ "$(authorize 'github-actions[bot]' 103 webhook | cut -d' ' -f1)" != 0 ] && ok "authorize: a pull request of github-actions[bot] stays rejected" || bad "authorize 103"
[ "$(authorize 'github-actions[bot]' 104 webhook | cut -d' ' -f1)" != 0 ] && ok "authorize: the guard title without the bug label stays rejected" || bad "authorize 104"
[ "$(authorize 'github-actions[bot]' "" | cut -d' ' -f1)" != 0 ] && ok "authorize: github-actions[bot] without an issue stays rejected" || bad "authorize gha empty"
[ "$(authorize outsider 105 | cut -d' ' -f1)" != 0 ] && ok "authorize: the guard title typed by a person without write stays rejected" || bad "authorize 105"
[ "$(authorize 'dependabot[bot]' "" | cut -d' ' -f1)" != 0 ] && ok "authorize: other bots stay rejected" || bad "authorize dependabot"
[ "$(authorize kamcio2603 "")" = "0 kamcio2603" ] && ok "authorize: a person with write as before" || bad "authorize person: $(cat "$w/auth.log")"
# no-auto-dispatch: a run that started by itself (webhook) is refused when the issue carries the label NOW; a person's start
# (ai:queued) and an issue without it pass; unreadable labels refuse (fail closed)
echo '{"user": {"login": "kamcio2603"}, "body": "x", "labels": [{"name": "bug"}, {"name": "no-auto-dispatch"}]}' > "$w/gh/issue-91.json"
echo '{"user": {"login": "kamcio2603"}, "body": "x", "labels": [{"name": "bug"}]}' > "$w/gh/issue-92.json"
echo '{"user": {"login": "kamcio2603"}, "body": "x"}' > "$w/gh/issue-93.json"
[ "$(authorize kamcio2603 91 webhook | cut -d' ' -f1)" != 0 ] && grep -q "no-auto-dispatch" "$w/auth.log" && ok "authorize: a webhook run of an issue with no-auto-dispatch is refused" || bad "authorize 91 webhook: $(cat "$w/auth.log")"
grep -q '^factory-skip {"reason":"no-auto-dispatch","how":"refused-at-start","key":".*#91"}$' "$w/auth.log" && ok "authorize: the refusal leaves a countable factory-skip line" || bad "authorize 91: no factory-skip line: $(cat "$w/auth.log")"
[ "$(authorize kamcio2603 91 person)" = "0 kamcio2603" ] && ok "authorize: a person's start (ai:queued) of an issue with no-auto-dispatch passes" || bad "authorize 91 person: $(cat "$w/auth.log")"
[ "$(authorize kamcio2603 92 webhook)" = "0 kamcio2603" ] && ok "authorize: a webhook run of an issue without the label passes" || bad "authorize 92 webhook: $(cat "$w/auth.log")"
[ "$(authorize kamcio2603 93 webhook | cut -d' ' -f1)" != 0 ] && grep -q "Could not read the labels" "$w/auth.log" && ok "authorize: unreadable labels refuse a webhook run (fail closed)" || bad "authorize 93 webhook: $(cat "$w/auth.log")"

# ------------------------------------------------------------------ req_open_prs: a closed task with an open pull request
prs='[{"number":7267,"headRefName":"issue-91-cancel-lock","body":"x"},{"number":7300,"headRefName":"other","body":"Closes #92."},{"number":7301,"headRefName":"other","body":"Refs #910 and org/repo#91"},{"number":7302,"headRefName":"issue-9-x","body":""}]'
kids='[{"id":"a","number":91,"title":"t","state":"CLOSED"},{"id":"b","number":92,"title":"t","state":"CLOSED"}]'
got="$( gh() { echo "$prs"; }; REPO_FULL_NAME=o/r; source "$w/requirements-lib.sh"; req_open_prs 5 "$kids" | paste -sd, - )"
[ "$got" = "7267,7300" ] && ok "req_open_prs: matches branch issue-<task>- and #<task> in the body, not #910, other repos or issue-9-" || bad "req_open_prs: '$got'"
got="$( gh() { echo "$prs"; }; REPO_FULL_NAME=o/r; source "$w/requirements-lib.sh"; req_open_prs 5 '[]' )"
[ -z "$got" ] && ok "req_open_prs: no tasks, no pull requests" || bad "req_open_prs empty: '$got'"

( gh() { return 1; }; REPO_FULL_NAME=o/r; source "$w/requirements-lib.sh"; req_open_prs 5 "$kids" ) >/dev/null 2>&1 \
  && bad "req_open_prs: a failing gh must fail (callers treat it as open)" || ok "req_open_prs: a failing gh pr list returns an error, never an empty answer"

[ "$fails" = 0 ] && echo "all requirements-auth tests passed"
exit "$fails"
