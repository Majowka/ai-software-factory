#!/usr/bin/env bash
set -euo pipefail
# HOME is on the run workspace and outlives a task: what code of the repository left there (skills, git and gh settings read
# by the shell steps before any engine call) is removed; the skills are installed afresh below. Only on the workspace.
case "${HOME:-}" in
  "${FACTORY_SCRUB_ROOT:-/workspace}"/?*)
    for d in .config .claude .gemini .gemini/config .config/opencode; do [ ! -L "$HOME/$d" ] || rm -f -- "$HOME/$d"; done
    rm -rf -- "$HOME/.claude/skills" "$HOME/.gemini/config/skills" "$HOME/.config/opencode/skills" \
      "$HOME/.gitconfig" "$HOME/.config/git" "$HOME/.config/gh" "$HOME/.curlrc" ;;
esac
mkdir -p "$HOME/.config/opencode/skills" "$HOME/.claude/skills" "$HOME/.gemini/config/skills" "${FACTORY_OUT_DIR:-/workspace/out}"
[ "${1:-}" = "--none" ] && exit 0
root="${FACTORY_SKILLS_DIR:-/opt/factory/skills}"
names=""
if [ -d "$root/core" ]; then
  for d in "$root"/core/*/; do
    [ -f "${d}SKILL.md" ] || continue
    n="$(basename "$d")"
    cp -R "${d%/}" "$HOME/.claude/skills/" && cp -R "${d%/}" "$HOME/.gemini/config/skills/" && cp -R "${d%/}" "$HOME/.config/opencode/skills/"
    names="$names $n"
  done
fi
# LSP preflight: the language servers behind the lsp tool (OpenCode) and the LSP plugins (Claude Code) must be on PATH; a missing one
# is a warning, the run goes on without that language server
lsp_missing=""
for b in gopls pyright-langserver typescript-language-server; do command -v "$b" >/dev/null 2>&1 || lsp_missing="$lsp_missing $b"; done
if [ -z "$lsp_missing" ]; then echo "LSP servers on PATH: gopls pyright-langserver typescript-language-server"
else echo "agent-home: LSP server binaries missing from PATH:$lsp_missing: the lsp tool has no server for those languages" >&2; fi
# No `core` in the image (pin of the manifests ahead of the image tag): a warning, the run goes on without skills
if [ -z "$names" ]; then echo "agent-home: no skills of pack core in $root: the run has no skills" >&2
else echo "Skills installed (packs=core):$names"; fi
# Skills packs of the repository (S3): the selection (core + the packs of the operator and of factory.yaml) comes from the
# loader's bundle; FACTORY_SKILLS_MODE=observe only logs it, enforce installs the packs besides core
if [ -n "${FACTORY_CONFIG:-}" ] && [ -n "${REPO_FULL_NAME:-}" ] && [ -f "${FACTORY_CONFIG_PY:-/opt/factory/factory_config.py}" ]; then
  sel="$(python3 "${FACTORY_CONFIG_PY:-/opt/factory/factory_config.py}" skills --repo "$REPO_FULL_NAME" --dir "${FACTORY_CONFIG_DIR:-/workspace/factory}" \
    --expect "$FACTORY_CONFIG" --operator /config/factory-config.env --operator /config/review.env --operator /config/routing.env \
    --operator /config/skills.env 2>/dev/null)" || sel=""
  mode="$(sed -n 's/^mode=\([a-z]*\) .*/\1/p' <<<"$sel")"
  packs="$(sed -n 's/^mode=[a-z]* packs=//p' <<<"$sel")"
  grep -q '^stacks=incomplete' <<<"$sel" && echo "agent-home: the tree of the repository was incomplete or unreadable, language detection may have missed packs" >&2
  if [ "$mode" = enforce ]; then
    extra=""
    for pack in $packs; do
      [ "$pack" = core ] && continue
      if [ ! -d "$root/$pack" ]; then echo "agent-home: pack $pack is not in the image, skipped" >&2; continue; fi
      for d in "$root/$pack"/*/; do
        [ -f "${d}SKILL.md" ] || continue
        n="$(basename "$d")"
        # a skill with the name of an installed one (core first) is not merged into its directory
        case " $names$extra " in *" $n "*) echo "agent-home: skill $n of pack $pack has the name of an installed skill, skipped" >&2; continue ;; esac
        cp -R "${d%/}" "$HOME/.claude/skills/" && cp -R "${d%/}" "$HOME/.gemini/config/skills/" && cp -R "${d%/}" "$HOME/.config/opencode/skills/"
        extra="$extra $n"
      done
    done
    echo "Skills installed (packs=${packs:-core}, enforce):$names$extra"
  else
    if [ -n "$packs" ]; then echo "Skills selection (observe, not installed yet): packs=$packs"; else echo "Skills selection (observe, not installed yet): unavailable"; fi
  fi
fi
# Learned skills (learning-skills-design-v2, L-B0): the ConfigMap learned-skills (keys <skill>.SKILL.md, a volume that may be missing), not the
# image. FACTORY_LEARNED_MODE (skills.env): off (default, nothing happens), shadow (logs what it would install), on (installs them for the share
# FACTORY_LEARNED_RATE % of the runs, chosen by a hash of the run uid; the other runs are the control arm). Only <skill>.SKILL.md is copied, no
# other file. The arm and the names go to out/skills.json (record-run puts them into the run log as `skills`).
lmode=off; lrate=100
senv="${FACTORY_SKILLS_ENV:-/config/skills.env}"
if [ -r "$senv" ]; then
  v="$(sed -n 's/^FACTORY_LEARNED_MODE=//p' "$senv" | tail -n 1 | tr -d '"')"
  case "$v" in off|shadow|on) lmode="$v" ;; esac
  v="$(sed -n 's/^FACTORY_LEARNED_RATE=//p' "$senv" | tail -n 1 | tr -d '"')"
  if [[ "$v" =~ ^[0-9]{1,3}$ ]] && [ "$((10#$v))" -le 100 ]; then lrate="$((10#$v))"; fi
fi
rm -f "${FACTORY_OUT_DIR:-/workspace/out}/learned-rules.md" 2>/dev/null || true
if [ "$lmode" != off ]; then
  ldir="${FACTORY_LEARNED_DIR:-/learned-skills}"
  lnames=""; lcount=0
  for f in "$ldir"/*.SKILL.md; do
    [ -f "$f" ] || continue
    n="$(basename "$f")"; n="${n%.SKILL.md}"
    if ! [[ "$n" =~ ^[a-z0-9][a-z0-9-]{0,39}$ ]]; then echo "agent-home: learned skill '$n' has an invalid name, skipped" >&2; continue; fi
    if [ "$(wc -c < "$f")" -gt 4096 ]; then echo "agent-home: learned skill $n is over 4096 bytes, skipped" >&2; continue; fi
    if ! grep -qx "name: $n" "$f"; then echo "agent-home: learned skill $n has no 'name: $n' line, skipped" >&2; continue; fi
    case " $names${extra:-} " in *" $n "*) echo "agent-home: learned skill $n has the name of an installed skill, skipped" >&2; continue ;; esac
    if [ "$lcount" -ge 6 ]; then echo "agent-home: more than 6 learned skills, $n skipped" >&2; continue; fi
    lnames="$lnames $n"; lcount=$((lcount + 1))
  done
  bucket="$((16#$(printf '%s' "${FACTORY_RUN_UID:-${HOSTNAME:-run}}:learned" | sha256sum | cut -c1-8) % 100))"
  if [ "$lmode" = shadow ]; then arm=shadow
  elif [ "$bucket" -lt "$lrate" ]; then arm=on
  else arm=off; fi
  if [ "$arm" = on ]; then
    for n in $lnames; do
      for h in "$HOME/.claude/skills" "$HOME/.gemini/config/skills" "$HOME/.config/opencode/skills"; do
        # best effort: a learned skill is optional, a failed copy must not stop the prepare step
        { mkdir -p "$h/$n" && cp "$ldir/$n.SKILL.md" "$h/$n/SKILL.md"; } || echo "agent-home: could not install learned skill $n into $h" >&2
      done
    done
    echo "Learned skills installed (arm=on, rate=$lrate):${lnames:- none}"
    # The same lessons as short rules for the prompt (agent-policy.sh part `lessons`): the agent never opened the installed skills
    lrules="${FACTORY_OUT_DIR:-/workspace/out}/learned-rules.md"; : > "$lrules" 2>/dev/null || true
    for n in $lnames; do
      # whole lessons only: a lesson that would take the file over FACTORY_LEARNED_PROMPT_BYTES (6000; was 3500, the sixth lesson did not fit) is left out (never cut in the middle)
      lsz="$(wc -c < "$lrules" 2>/dev/null || echo 0)"; lpart="$(mktemp)"
      { printf '### %s\n' "$n"; awk 'BEGIN{fm=0} /^---[[:space:]]*$/ && fm<2 {fm++; next} fm>=2 && !/^# / {print}' "$ldir/$n.SKILL.md" | sed '/./,$!d'; printf '\n'; } > "$lpart" 2>/dev/null || true
      if [ "$((lsz + $(wc -c < "$lpart")))" -gt "${FACTORY_LEARNED_PROMPT_BYTES:-6000}" ]; then echo "agent-home: learned lesson $n does not fit the ${FACTORY_LEARNED_PROMPT_BYTES:-6000} byte prompt budget, left out" >&2
      else cat "$lpart" >> "$lrules" 2>/dev/null || true; fi
      rm -f "$lpart"
    done
    [ -s "$lrules" ] || rm -f "$lrules"
  else
    rm -f "${FACTORY_OUT_DIR:-/workspace/out}/learned-rules.md" 2>/dev/null || true
    echo "Learned skills not installed (arm=$arm, rate=$lrate):${lnames:- none}"
  fi
  jq -cn --arg arm "$arm" --arg names "${lnames# }" '{arm: $arm, learned: ($names | split(" ") | map(select(length > 0)))}' \
    > "${FACTORY_OUT_DIR:-/workspace/out}/skills.json" 2>/dev/null || true
fi
