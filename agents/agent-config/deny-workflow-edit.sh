#!/usr/bin/env bash
in="$(cat)" || exit 0
tool="$(jq -r '.tool_name // empty' <<<"$in" 2>/dev/null)" || exit 0
wf='(^|/)\.github/workflows(/|$)'
if [ "$tool" = Bash ]; then
  cmd="$(jq -r '.tool_input.command // empty' <<<"$in" 2>/dev/null)" || exit 0
  # read-only commands and plain notes pass without the text scan below (workflow-guard-safe.py: shlex, fail closed)
  if [ -f "${FACTORY_CONFIG_DIR:-/config}/workflow-guard-safe.py" ] && command -v python3 >/dev/null 2>&1 \
     && printf '%s' "$cmd" | python3 "${FACTORY_CONFIG_DIR:-/config}/workflow-guard-safe.py" 2>/dev/null; then exit 0; fi
  # Only the command line is judged, not ordinary Markdown text it writes: the body of a plain cat/tee heredoc to a .md note is
  # skipped. Code-file heredocs and heredocs with a pipeline or command chain stay in the scan, so scripts run by bash (directly
  # or after being written to a file) cannot hide their workflow writes. An unquoted delimiter whose body has $( or a backtick, and a body
  # that is never closed, stay in the scan too (the shell runs the substitution). mm round 7 (PR 6984): two notes that merely mentioned
  # the path were refused. Only that exact heredoc form is skipped, and only when it is the whole command (a later `bash note.md` could run the body); any other command that names the path and redirects is refused.
  raw_cmd="$cmd"
  cmd="$(printf '%s\n' "$cmd" | awk '
    function inline_ok(x) {
      # exactly one shape: python3 -c "import json;json.load(open('review.json'))" (the check of a JSON note); quoting is not interpreted, anything else is a runner
      return (x ~ /^[[:space:]]*.import json;json\.load\(open\(.[A-Za-z0-9_.-]+.\)\).[[:space:]]*$/) }
    function flush() { for (i = 0; i < n; i++) print held[i]; n = 0 }
    tag != "" { l = $0; sub(/^\t+/, "", l)
      if (l == tag) { if (shell || (!quoted && subst)) flush(); else for (i = 0; i < n; i++) skipped[ns++] = held[i]; tag = ""; n = 0 } else { held[n++] = $0; if ($0 ~ /\$\(|`/) subst = 1 }
      next }
    { print; if ($0 ~ /[^[:space:]]/) { nb++; rest = rest " " $0 } }
    match($0, /(^|[^<])<<-?[[:space:]]*["'"'"']?[^[:space:]"'"'"'<>;&|()]+/) {
      t = substr($0, RSTART, RLENGTH); quoted = (t ~ /<<-?[[:space:]]*["'"'"']/); sub(/^[^<]?<<-?[[:space:]]*["'"'"']?/, "", t); tag = t; n = 0; subst = 0
      shell = !($0 ~ /^[[:space:]]*((mkdir|cd)[[:space:]]+[^;&|<>]+(&&|;)[[:space:]]*)*(cat|tee)[[:space:]]+(-a[[:space:]]+)?(>>?[[:space:]]*)?["'"'"']?[^[:space:]"'"'"'<>|;&()`]+\.(md|txt|jsonl?)["'"'"']?([[:space:]]*>[[:space:]]*\/dev\/null)?[[:space:]]*<<-?[[:space:]]*["'"'"']?[^[:space:]"'"'"'<>;&|()]+["'"'"']?[[:space:]]*$/ || $0 ~ /^[[:space:]]*((mkdir|cd)[[:space:]]+[^;&|<>]+(&&|;)[[:space:]]*)*cat[[:space:]]*<<-?[[:space:]]*["'"'"']?[^[:space:]"'"'"'<>;&|()]+["'"'"']?[[:space:]]*>>?[[:space:]]*["'"'"']?[^[:space:]"'"'"'<>|;&()`]+\.(md|txt|jsonl?)["'"'"']?[[:space:]]*$/) }
    END { if (tag != "") flush(); r = rest; inl = rest; if (gsub(/(python[0-9.]*|node|ruby|perl)[[:space:]]+-[ce]/, "&", rest) == 1 && sub(/.*(python[0-9.]*|node|ruby|perl)[[:space:]]+-[ce]/, "", inl) && inline_ok(inl)) gsub(/(python[0-9.]*|node|ruby|perl)[[:space:]]+-[ce]/, "", r); if (nb > 1 && r ~ /(^|[^[:alnum:]_])(bash|sh|zsh|dash|source|python[0-9.]*|node|ruby|perl|eval|exec|xargs|php)([^[:alnum:]_]|$)|(^|[;&|[:space:]])\.[[:space:]]+[^[:space:]]|(^|[;&|[:space:]])\.\//) for (i = 0; i < ns; i++) print skipped[i] }')"
  grep -qE '\.github/workflows' <<<"$cmd" || exit 0
  # fd redirects (2>&1, >/dev/null) are no writes
  # a numeric comparison inside a single-quoted program is no redirect: awk '$1>=85' (an unquoted $x>=0, => and -> keep their >; a quoted segment holding another > is not stripped)
  w="$(printf '%s' "$cmd" | sed -E 's/[0-9]*>&[0-9-]+//g; s#[0-9]*>>?[[:space:]]*/dev/null##g; s/'"'"'[^'"'"'>]*[$][0-9A-Za-z_]+[[:space:]]*>=[[:space:]]*[0-9]+([[:space:]][^'"'"'>]*)?'"'"'//g')"
  # A command that is nothing but notes for the run is no workflow edit, whatever its text says (plans and reviews that talk about
  # .github/workflows are the common case): every line must be a whitelisted statement, so no interpreter, redirect elsewhere or
  # substitution can hide in it. cd /workspace/out comes first (bare names) or the names are absolute /workspace/out/<name>.
  nm='(/workspace/out/)?\.?[A-Za-z0-9_-]+\.(md|json|jsonl|txt)'
  sq="'\"'\"'"
  seg="(mkdir -p /workspace/out|cd /workspace/out|cat >>? ?${nm} ?<< ?('[A-Za-z_][A-Za-z0-9_]*'|\"[A-Za-z_][A-Za-z0-9_]*\")|echo '[^']*(${sq}[^']*)*' >>? ?${nm}|jq \\. ${nm}( ?> ?/dev/null)?|python3 (-I )?-c \"import json;json\\.load\\(open\\('${nm}'\\)\\)\"|echo ok)"
  # the bodies of quoted-tag heredocs (nothing in them runs) are cut out first; an unclosed one makes the command not a plain note
  nl="$(printf '%s\n' "$raw_cmd" | awk 'tag != "" { if ($0 == tag) tag = ""; next } { print; if (match($0, /<<[ ]*["'"'"'][A-Za-z_][A-Za-z0-9_]*["'"'"'][ ]*$/)) { t = substr($0, RSTART, RLENGTH); gsub(/^<<[ ]*["'"'"']|["'"'"'][ ]*$/, "", t); tag = t } } END { if (tag != "") print "UNCLOSED<<" }')"
  if ! grep -vE '^[[:space:]]*$' <<<"$nl" | grep -qvE "^[[:space:]]*${seg}([[:space:]]*(&&|;)[[:space:]]*${seg})*[[:space:]]*;?[[:space:]]*$"; then exit 0; fi
  # a bare file name (plan.json) counts as under /workspace/out only when every cd of the command goes to /workspace/out and that cd comes BEFORE the first redirect (cd /workspace/out && ... > plan.json)
  out_targets='^/workspace/out/([^.$`~]|\.[^.$`~])*$'
  if [ "$(grep -oE '(^|[;&|[:space:]])cd([[:space:]]+[^[:space:];&|]+)?' <<<"$w" | awk '{print $NF}' | tr '\n' ' ')" = "/workspace/out " ] \
     && ! grep -qE 'pushd|popd|builtin|command[[:space:]]|\\cd|[(]|\$|`' <<<"$w" \
     && grep -qE '^[[:space:]]*(mkdir[[:space:]]+[^;&|]+(&&|;|$)[[:space:]]*)?cd[[:space:]]+/workspace/out[[:space:]]*(&&|;|$)' <<<"${w%%>*}" \
     && ! grep -qF '||' <<<"$w"; then
    out_targets='^(/workspace/out/)?([^./$`~-]|\.[^./$`~])([^.$`~/]|\.[^.$`~/])*$'
  fi
  # Plain redirects whose every target is under /workspace/out/ (the notes of the run: plan, review, summary, json) write no workflow, whatever the text says
  # (mm 2026-12-08: echo "...workflows..." > /workspace/out/plan.json was refused). Any write verb or a target elsewhere keeps the scan below.
  if ! grep -qE '(^|[;&|(`[:space:]])(tee|cp|mv|rm|install|patch|truncate|ln)[[:space:]]|sed[[:space:]]+(-[a-zA-Z]+[[:space:]]+)*-[a-zA-Z]*i|perl[[:space:]]+-[a-zA-Z]*i|git[[:space:]]+(checkout|restore|apply|rm|mv)' <<<"$w" \
     && ! grep -qE '(^|[^[:alnum:]_])(bash|sh|zsh|dash|source|python[0-9.]*|node|ruby|perl|eval|exec|xargs|php|awk|dd|env|find)([^[:alnum:]_]|$)|of=|(^|[;&|[:space:]])\.[[:space:]]+[^[:space:]]|(^|[;&|[:space:]])\.\/' <<<"$w" \
     && grep -qE '>' <<<"$w" \
     && ! grep -qE '>>?[[:space:]]*["'"'"']' <<<"$w" \
     && ! grep -oE '>>?[[:space:]]*[^[:space:]]*' <<<"$w" | sed -E 's/^>>?[[:space:]]*//; s/^["'"'"']//' | grep -qvE "$out_targets"; then exit 0; fi
  # Any redirect is a write once the command (without the skipped note bodies) names the workflows path: judging the target text
  # (quotes, escaped newlines, >&file, $var, cd into the directory) is a never-ending list of bypasses, so the target is not parsed.
  # Quoted text is data, not a redirect or a verb: grep -n '>>>>>>>' .github/workflows/ci.yml and awk -F: '$1>940' only read. The quotes are parsed by
  # a scanner (an unterminated quote keeps the original text), and the stripped form is judged only when the rest of the command has no executor
  # (bash -c, python, sed, find, awk with more than a plain comparison, ...): those run their quoted text, so they keep the full text in the scan.
  uq="$(printf '%s' "$w" | python3 -c 'import sys,re
s=sys.stdin.read();q=chr(39);d=chr(34);b=chr(92);bt=chr(96);o=[];i=0;n=len(s)
ok=("grep","egrep","fgrep","rg","awk","gawk","mawk","nawk","echo","printf","wc","head","tail","cat","ls")
def bad(i,j):
    pre=re.split(r"[;|&\n(]","".join(o))[-1].split()
    if not pre or pre[0] not in ok: return True
    if i>0 and not s[i-1].isspace(): return True
    return j+1<n and not (s[j+1].isspace() or s[j+1] in ";|&)")
while i<n:
    c=s[i]
    if c==b:
        o.append(s[i:i+2]);i+=2;continue
    if c==q:
        j=s.find(q,i+1)
        if j<0 or bad(i,j):
            sys.stdout.write(s);sys.exit(0)
        seg=s[i+1:j];toks=[t for t in re.split(r"\s+","".join(o)) if t and not t.startswith("-")]
        prev=toks[-1] if toks else ""
        o.append(" AWKUNSAFE " if prev in ("awk","gawk","mawk","nawk") and not re.fullmatch(r"[$0-9NRF <>=&|!.-]*",seg) else " Q ");i=j+1;continue
    if c==d:
        j=i+1
        while j<n and s[j]!=d:
            j+=2 if s[j]==b else 1
        if j>=n or bad(i,j):
            sys.stdout.write(s);sys.exit(0)
        seg=s[i+1:j]
        o.append(s[i:j+1] if ("$(" in seg or bt in seg) else " Q ");i=j+1;continue
    o.append(c);i+=1
sys.stdout.write("".join(o))' 2>/dev/null)" || uq="$w"
  [ -n "$uq" ] || uq="$w"
  if grep -qE '(^|[^[:alnum:]_])(bash|sh|zsh|dash|source|python[0-9.]*|node|ruby|perl|eval|exec|xargs|php|env|find|sed|dd|ssh|sudo|su|nohup|timeout|time|command|builtin|busybox)([^[:alnum:]_]|$)|AWKUNSAFE|(awk|gawk|mawk|nawk)[[:space:]]+([^|;&]*[[:space:]])?-f|git[[:space:]]+-c|(^|[;&|[:space:]])\.[[:space:]]+[^[:space:]]|(^|[;&|[:space:]])\./' <<<"$uq"; then uq="$w"; fi
  grep -qE '>|(^|[;&|(`[:space:]])(tee|cp|mv|rm|install|patch|truncate|ln)[[:space:]]|sed[[:space:]]+(-[a-zA-Z]+[[:space:]]+)*-[a-zA-Z]*i|perl[[:space:]]+-[a-zA-Z]*i|git[[:space:]]+(checkout|restore|apply|rm|mv)' <<<"$uq" || exit 0
  what="this command"
else
  path="$(jq -r '.tool_input.file_path // .tool_input.notebook_path // empty' <<<"$in" 2>/dev/null)" || exit 0
  grep -qE "$wf" <<<"$path" || exit 0
  mkdir -p "${FACTORY_LSP_GATE_DIR:-/tmp/factory-lsp-gate}" 2>/dev/null
  printf '%s\n' "$path" >> "${FACTORY_LSP_GATE_DIR:-/tmp/factory-lsp-gate}/refused-paths" 2>/dev/null
  what="$(basename "$path")"
fi
# what the guard refused, for the end of the run (agent-run.sh workflow_denied_collect -> out/workflow-denied): the final comment says why nothing was changed
mkdir -p "${FACTORY_LSP_GATE_DIR:-/tmp/factory-lsp-gate}" 2>/dev/null
printf '%s\n' "$what" | tr -d '\r`' | head -c 200 >> "${FACTORY_LSP_GATE_DIR:-/tmp/factory-lsp-gate}/workflow-denied" 2>/dev/null; printf '\n' >> "${FACTORY_LSP_GATE_DIR:-/tmp/factory-lsp-gate}/workflow-denied" 2>/dev/null
jq -cn --arg w "$what" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny",
  permissionDecisionReason: ("Changing .github/workflows/ is not allowed here (" + $w + "): the factory does not change CI workflows, and nothing was changed. Leave the workflow files as they are. If a repository guard fails because a NEW test file is not listed in a CI workflow or shard, do not edit the workflow: move those tests into an existing test file that CI already runs, or into a test directory CI already covers, and delete the new file. If the task really needs a workflow change, finish the rest and say so under Known limitations in .agent-summary.md.")}}'
