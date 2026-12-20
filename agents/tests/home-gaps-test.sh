#!/usr/bin/env bash
# agent-home.sh removes skills and git/gh settings left on the workspace HOME; agent-run.sh turns git hooks of the checkout off.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
# inside an agent session agent-run.sh already turns hooks off through GIT_CONFIG_*: the control commit needs them on
unset GIT_CONFIG_COUNT
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
h="$w/ws/home"
mkdir -p "$h/.claude/skills/planted" "$h/.config/opencode/skills/planted" "$h/.config/gh"
echo x > "$h/.claude/skills/planted/SKILL.md"; echo x > "$h/.gitconfig"; echo x > "$h/.config/gh/config.yml"
HOME="$h" FACTORY_SCRUB_ROOT="$w/ws" FACTORY_OUT_DIR="$w/out" bash agents/agent-config/agent-home.sh --none >/dev/null
for f in .claude/skills/planted .config/opencode/skills/planted .gitconfig .config/gh; do
  [ ! -e "$h/$f" ] || { echo "FAIL still there: $f"; exit 1; }
done
echo "ok   planted skills and git/gh settings are removed"
git init -q "$w/r"; printf '#!/bin/sh\ntouch "%s/hook-ran"\n' "$w" > "$w/r/.git/hooks/pre-commit"; chmod +x "$w/r/.git/hooks/pre-commit"
commit() { git -C "$w/r" -c user.name=t -c user.email=t@t commit -q --allow-empty -m t; }
commit; [ -e "$w/hook-ran" ] || { echo "FAIL control: the hook did not run"; exit 1; }
rm "$w/hook-ran"
block="$(sed -n '/^if \[ -n "\$iso" \]; then$/,/^fi$/p' agents/agent-config/agent-run.sh | sed -n '1,/^fi$/p')"
(iso=1; eval "$block"; commit)
[ ! -e "$w/hook-ran" ] || { echo "FAIL the hook ran"; exit 1; }
echo "ok   git hooks of the checkout do not run"
