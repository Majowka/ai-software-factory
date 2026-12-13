# factory_pr_paths <owner/repo> <pr number>: every changed path (filename and previous_filename), one per line;
# exit 2 when the list cannot be read or may be cut (3000 files)
factory_pr_paths() {
  local files
  files="$(gh api --paginate "repos/${1}/pulls/${2}/files?per_page=100" --jq '.[] | [.filename, (.previous_filename // "")] | @tsv' 2>/dev/null)" || return 2
  [ "$(printf '%s' "$files" | grep -c '')" -lt 3000 ] || return 2
  printf '%s\n' "$files" | tr '\t' '\n' | { grep -v '^$' || true; } | sort -u
}
factory_protected_touched() {
  local repo="$1" pr="$2" files hits
  files="$(factory_pr_paths "$repo" "$pr")" || return 2
  hits="$(printf '%s\n' "$files" | grep -iE '^\.factory(/|$)' || true)"
  [ -n "$hits" ] || return 1
  printf '%s\n' "$hits"
  return 0
}
# factory_hold <owner/repo> <pr number>: whether auto-merge must stay off, with the reasons on stdout (exit 0), or
# not (exit 1). Reasons: the pull request changes .factory/ (or its file list cannot be read), and in mode enforce
# the repository's .factory/factory.yaml (bundle of load-factory-config, FACTORY_CONFIG, checked by digest):
# auto_merge false or a changed path under its protected_paths. Fail-closed in enforce: a bundle changed during the
# run or a check that cannot run keeps auto-merge off.
factory_hold() {
  local repo="$1" pr="$2" rc=0 out files cfg="${AGENT_CONFIG_DIR:-/config}"
  out="$(factory_protected_touched "$repo" "$pr")" || rc=$?
  if [ "$rc" != 1 ]; then
    printf '%s\n' "${out:-file list of the pull request unreadable}" | sed 's/^/factory configuration: /'
    return 0
  fi
  [ -n "${FACTORY_CONFIG:-}" ] || return 1
  grep -qE '^[[:space:]]*FACTORY_CONFIG_MODE=["'"'"']?enforce' "$cfg/factory-config.env" 2>/dev/null || return 1
  files="$(factory_pr_paths "$repo" "$pr")" || { echo "file list of the pull request unreadable"; return 0; }
  rc=0
  out="$(printf '%s\n' "$files" | python3 "${FACTORY_CONFIG_PY:-/opt/factory/factory_config.py}" hold "${FACTORY_BUNDLE_DIR:-/workspace/factory}" \
    --expect "$FACTORY_CONFIG" --operator "$cfg/factory-config.env" --operator "$cfg/review.env" --operator "$cfg/routing.env" 2>/dev/null)" || rc=$?
  case "$rc" in
    0) printf '%s\n' "$out"; return 0 ;;
    1) return 1 ;;
    3) echo "the factory configuration changed during the run"; return 0 ;;
    *) echo "the repository's factory configuration could not be checked"; return 0 ;;
  esac
}
# factory_gate_reasons <owner/repo> <base ref>: why a change would be held for a person (diff gate, D1: observe only,
# nothing calls it for a decision). The changed paths come on stdin, one per line (both sides of a rename). Prints
# the reasons, one of factory, protected, classB, count per line, nothing when there is none; always exit 0.
#   factory    a path under .factory/ (case-insensitive)
#   protected  a path under protected_paths of the repository's factory.yaml (bundle checked by digest, any mode)
#   classB     class B of approve_gate.py (same B_PREFIXES, allowlist .github/factory-allowlist of <base ref>)
#   count      more than DIFF_GATE_MAX_FILES paths (factory-config.env, default 50)
# It runs beside factory_hold and does not replace it: factory_hold keeps its exit codes and messages.
factory_gate_reasons() {
  local repo="$1" base="$2" cfg="${AGENT_CONFIG_DIR:-/config}" names n max cls
  names="$(grep -v '^$' | sort -u || true)"
  [ -n "$names" ] || return 0
  if printf '%s\n' "$names" | grep -qiE '^\.factory(/|$)'; then echo factory; fi
  if [ -n "${FACTORY_CONFIG:-}" ] && printf '%s\n' "$names" | python3 "${FACTORY_CONFIG_PY:-/opt/factory/factory_config.py}" hold "${FACTORY_BUNDLE_DIR:-/workspace/factory}" \
      --expect "$FACTORY_CONFIG" --any-mode --operator "$cfg/factory-config.env" --operator "$cfg/review.env" --operator "$cfg/routing.env" 2>/dev/null \
      | grep -q '^protected path '; then
    echo protected
  fi
  if [ -f "${APPROVE_GATE_PY:-/opt/factory/approve_gate.py}" ]; then
    cls="$(printf '%s\n' "$names" | python3 "${APPROVE_GATE_PY:-/opt/factory/approve_gate.py}" paths --repo "$repo" --base-ref "$base" 2>/dev/null | jq -r '.class // empty' 2>/dev/null || true)"
    [ "$cls" != B ] || echo classB
  fi
  n="$(printf '%s\n' "$names" | grep -c '')"
  max="$(sed -n 's/^[[:space:]]*DIFF_GATE_MAX_FILES=["'"'"']\{0,1\}\([0-9]\{1,6\}\).*/\1/p' "$cfg/factory-config.env" 2>/dev/null | tail -n 1)"
  if [ "$n" -gt "${max:-50}" ]; then echo count; fi
  return 0
}
# factory_diff_gate <owner/repo> <base ref> [diff ref]: the diff gate of publish, before git commit and git push, on the
# staged change of the working directory: git diff --cached --name-only --no-renames [diff ref], without **/target/**.
# Diff ref: where the change is measured from (issue agents: the base branch; pr-comment-agent: the head of the pull
# request before the run, so only what this run adds counts); not resolvable = HEAD. Mode from DIFF_GATE (off|observe|
# enforce, default observe) in factory-config.env, only for repositories of DIFF_GATE_REPOS (* or a list, like
# FACTORY_AUTO_RUN_REPOS; empty = none). D1 has no enforce: enforce acts like observe and says so. Writes
# ${DIFF_GATE_OUT:-/workspace/out}/diff-gate.json {mode, reasons, files} for record-run (closed values only) and never
# fails or changes anything else.
factory_diff_gate() {
  local repo="$1" base="$2" ref="${3:-}" cfg="${AGENT_CONFIG_DIR:-/config}" out="${DIFF_GATE_OUT:-/workspace/out}" mode repos names reasons n
  mode="$(sed -n 's/^[[:space:]]*DIFF_GATE=["'"'"']\{0,1\}\([A-Za-z]*\).*/\1/p' "$cfg/factory-config.env" 2>/dev/null | tail -n 1)"
  case "${mode:-observe}" in off|observe|enforce) mode="${mode:-observe}" ;; *) mode=off ;; esac
  [ "$mode" != off ] || return 0
  repos="$(sed -n 's/^[[:space:]]*DIFF_GATE_REPOS=["'"'"']\{0,1\}\([^"'"'"']*\).*/\1/p' "$cfg/factory-config.env" 2>/dev/null | tail -n 1 | tr ',' ' ')"
  printf ' %s ' "$repos" | tr 'A-Z' 'a-z' | grep -qE " (\*|$(printf '%s' "$repo" | tr 'A-Z' 'a-z' | sed 's/[][\.*^$/]/\\&/g')) " || return 0
  [ -z "$ref" ] || git rev-parse -q --verify "${ref}^{commit}" >/dev/null 2>&1 || ref=""
  names="$(git diff --cached --name-only --no-renames ${ref:+"$ref"} -- . ':(exclude)**/target/**' 2>/dev/null)" || { echo "diff gate: the staged change could not be read"; return 0; }
  n="$(printf '%s\n' "$names" | grep -c . || true)"
  reasons="$(printf '%s\n' "$names" | factory_gate_reasons "$repo" "$base" | jq -Rn '[inputs | select(IN("factory","protected","classB","count"))]')"
  # gates of the repository's factory.yaml (observe): ids of the gates that fire, closed grammar [a-z0-9-]{1,40}; a gate adds the
  # reason `gate`. Never changes the decision (this whole gate is observe) and never fails.
  gids='[]'
  if [ -n "${FACTORY_CONFIG:-}" ]; then
    gdiff="$(mktemp 2>/dev/null || echo /tmp/gates.$$.diff)"
    git diff --cached --no-renames -U0 ${ref:+"$ref"} -- . ':(exclude)**/target/**' 2>/dev/null | head -c 2000000 > "$gdiff" || true
    gids="$(printf '%s\n' "$names" | python3 "${FACTORY_CONFIG_PY:-/opt/factory/factory_config.py}" gates "${FACTORY_BUNDLE_DIR:-/workspace/factory}" \
      --expect "$FACTORY_CONFIG" --diff "$gdiff" --operator "$cfg/factory-config.env" --operator "$cfg/review.env" --operator "$cfg/routing.env" 2>/dev/null \
      | jq -Rn '[inputs | select(test("^[a-z0-9][a-z0-9-]{0,39}$"))] | unique | .[0:10]' 2>/dev/null)" || gids='[]'
    [ -n "$gids" ] || gids='[]'
    rm -f "$gdiff" 2>/dev/null || true
    if [ "$gids" != '[]' ]; then reasons="$(jq -c '. + ["gate"] | unique' <<<"$reasons")"; fi
  fi
  [ "$mode" != enforce ] || echo "diff gate: enforce is not implemented yet (waits for D2), treated as observe"
  if [ "$reasons" = '[]' ]; then echo "diff gate (observe): no reason to hold ($n files)"
  else echo "diff gate (observe): would hold: $(jq -r 'join(", ")' <<<"$reasons") ($n files)"; fi
  [ "$gids" = '[]' ] || echo "diff gate (observe): gates fired: $(jq -r 'join(", ")' <<<"$gids")"
  jq -cn --arg m "$mode" --argjson r "$reasons" --argjson g "$gids" --argjson n "${n:-0}" '{mode: $m, reasons: $r, files: $n} + (if ($g | length) > 0 then {gates: $g} else {} end)' > "$out/diff-gate.json" 2>/dev/null || true
  return 0
}
# factory_auto_merge_off <owner/repo> <pr number>: turns auto-merge off and checks with GitHub that it is off.
# 0 = off, 1 = still on or unknown (the caller must not let a .factory/ change go on and must say so).
factory_auto_merge_off() {
  local repo="$1" pr="$2" state
  gh pr merge "$pr" --repo "$repo" --disable-auto >/dev/null 2>&1 || true
  state="$(gh api "repos/${repo}/pulls/${pr}" --jq 'if .auto_merge == null then "off" else "on" end' 2>/dev/null || true)"
  [ "$state" = off ]
}
