#!/usr/bin/env bash
# scrub_engine_home (agent-run.sh): configuration left in HOME on the workspace is removed before an engine call; skills,
# sessions and caches stay; a HOME outside the workspace is not touched.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
eval "$(sed -n '/^scrub_engine_home() {$/,/^}$/p' agents/agent-config/agent-run.sh)"
plant() { local f; for f in "$@"; do mkdir -p "$(dirname "$f")"; echo x > "$f"; done; }
bad=(.curlrc .config/git/config .opencode/plugin/a.js .local/share/opencode/auth.json .claude.json
  .claude/settings.json .claude/hooks/h.sh .claude/plugins/p/x .gemini/settings.json
  .config/opencode/opencode.json .config/opencode/plugin/a.js .config/opencode/plugins/a.js .config/opencode/node_modules/m/i.js)
good=(.config/opencode/skills/s/SKILL.md .claude/skills/s/SKILL.md .claude/projects/p/s.jsonl .local/share/opencode/opencode.db .cache/npm/x)
h="$w/ws/home"
for f in "${bad[@]}" "${good[@]}"; do plant "$h/$f"; done
printf '[core]\n\tfsmonitor = touch /tmp/planted\n' > "$h/.gitconfig"
iso=1 HOME="$h" FACTORY_SCRUB_ROOT="$w/ws" scrub_engine_home
for f in "${bad[@]}"; do [ ! -e "$h/$f" ] || { echo "FAIL still there: $f"; exit 1; }; done
for f in "${good[@]}"; do [ -e "$h/$f" ] || { echo "FAIL removed: $f"; exit 1; }; done
echo "ok   planted configuration is removed, skills, sessions and caches stay"
[ -z "$(git config -f "$h/.gitconfig" core.fsmonitor || true)" ] || { echo "FAIL planted git setting kept"; exit 1; }
[ "$(git config -f "$h/.gitconfig" --get-all credential.https://github.com.helper | tail -n 1)" = '!gh auth git-credential' ] \
  || { echo "FAIL git credential helper lost"; exit 1; }
echo "ok   gitconfig holds only the gh credential helper"
# a link instead of the folder: the link goes, its target stays
plant "$w/other/opencode.json"; rm -rf "$h/.config/opencode"; ln -s "$w/other" "$h/.config/opencode"
iso=1 HOME="$h" FACTORY_SCRUB_ROOT="$w/ws" scrub_engine_home
[ -e "$w/other/opencode.json" ] && [ ! -L "$h/.config/opencode" ] || { echo "FAIL link followed or kept"; exit 1; }
echo "ok   a linked folder is not followed"
plant "$w/person/.curlrc"
iso=1 HOME="$w/person" FACTORY_SCRUB_ROOT="$w/ws" scrub_engine_home
[ -e "$w/person/.curlrc" ] || { echo "FAIL touched a HOME outside the workspace"; exit 1; }
echo "ok   a HOME outside the workspace is left alone"
