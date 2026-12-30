#!/usr/bin/env bash
# pr-review-agent, review step: an engine that cannot start the work (exit 75 / 2 / 126 / 127, no review written) is replaced by
# the next engine other than the implementing one that is not blocked, without a push; the engine that really reviewed goes to the
# result `engine`. The block between the markers "retry on the next engine" is cut out of the pipeline and run with a stub agent-run.sh.
# Needs bash, awk.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fails=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
y="$repo_root/tekton/pipeline-pr-review-agent.yaml"
awk '/# --- retry on the next engine \(start\) ---/ { on = 1; next } /# --- retry on the next engine \(end\) ---/ { on = 0 } on { sub(/^              /, ""); print }' "$y" > "$w/block.sh"
check "the retry block is in the pipeline" '[ -s "$w/block.sh" ] && grep -q "next_engine()" "$w/block.sh"'
mkdir -p "$w/cfg" "$w/out"
# stub agent-run.sh: the exit code of an engine comes from RC_<ENGINE>; a review is written when it exits 0
cat > "$w/cfg/agent-run.sh" <<'AR'
#!/usr/bin/env bash
cat >/dev/null
echo "$AGENT_ENGINE_FIXED" >> "$W/calls"
v="RC_$(printf '%s' "$AGENT_ENGINE_FIXED" | tr '[:lower:]-' '[:upper:]_')"
rc="${!v:-0}"
w="WR_$(printf '%s' "$AGENT_ENGINE_FIXED" | tr '[:lower:]-' '[:upper:]_')"
{ [ "$rc" -eq 0 ] || [ "${!w:-0}" = 1 ]; } && echo review > "$W/out/review.md"
nw="NOWR_$(printf '%s' "$AGENT_ENGINE_FIXED" | tr '[:lower:]-' '[:upper:]_')"
[ "${!nw:-0}" = 1 ] && rm -f "$W/out/review.md"
j="WJ_$(printf '%s' "$AGENT_ENGINE_FIXED" | tr '[:lower:]-' '[:upper:]_')"
[ "${!j:-}" = ok ] && echo '{"findings":[],"checked":["a.py"]}' > "$W/out/review.json"
[ "${!j:-}" = skel ] && echo '{"verdict":"comment","findings":[]}' > "$W/out/review.json"
[ "${!j:-}" = bad ] && echo '{"findings":[' > "$W/out/review.json"
exit "$rc"
AR
cp "$repo_root/agents/agent-config/review-complete.sh" "$w/cfg/review-complete.sh"
printf '%s\n' 'diff --git a/a.py b/a.py' '--- a/a.py' '+++ b/a.py' '@@ -1 +1 @@' '-x' '+y' > "$w/pr.diff"
cat > "$w/cfg/llm-slot.sh" <<'LS'
llm_block_until() { v="B_$(printf '%s' "$1" | tr '[:lower:]-' '[:upper:]_')"; [ "${!v:-0}" = 1 ] && echo 9999999999 || echo 0; }
llm_pace_score() { [ "${GUNKNOWN:-0}" = 1 ] && { echo 1; return 1; }; [ "$1" = opencode ] && [ "${GZERO:-0}" = 1 ] && { echo 0.0000; return 0; }; echo 1; }
llm_pace_zero() { case "$1" in opencode) [ "${GZERO:-0}" = 1 ] ;; claude-api) [ "${AZERO:-0}" = 1 ] ;; *) return 1 ;; esac; }
LS
run() { # <engine> <implementation> -> prints the calls and the result, exit code of the block
  rm -f "$w/calls" "$w/out/review.md" "$w/out/review.json" "$w/result"
  ( export W="$w" AGENT_ENGINE_FIXED="$1" IMPLEMENT_ENGINE="$2" PROMPT=p AGY_AUTH=a OPENCODE_API_KEY=k CLAUDE_CODE_OAUTH_TOKEN=t
    [ -z "${API:-}" ] || export ANTHROPIC_IDENTITY_TOKEN_FILE="$w/pr.diff" ANTHROPIC_ORGANIZATION_ID=o ANTHROPIC_SERVICE_ACCOUNT_ID=s ANTHROPIC_FEDERATION_RULE_ID=f
    sed -e "s#/config/#$w/cfg/#g" -e "s#/workspace/out/#$w/out/#g" -e "s#/workspace/pr.diff#$w/pr.diff#g" -e "s#/workspace/review.log#$w/log#g" -e "s#\$(results.engine.path)#$w/result#g" "$w/block.sh" > "$w/b.sh"
    set -e; bash "$w/b.sh" >"$w/dbg" 2>&1 )
  local rc=$?
  [ -z "${DBG:-}" ] || { echo "--- dbg"; cat "$w/dbg"; } >&2
  echo "$(paste -sd, "$w/calls" 2>/dev/null)|$(cat "$w/result" 2>/dev/null)|$rc"
}
check "agy works: one call, result agy" '[ "$(run agy claude)" = "agy|agy|0" ]'
check "agy has no login (2): the next engine, OpenCode, reviews" '[ "$(RC_AGY=2 run agy claude)" = "agy,opencode|opencode|0" ]'
check "agy usage below the reserve (75), OpenCode blocked: Claude (not the implementing engine OpenCode)" '[ "$(RC_AGY=75 B_OPENCODE=1 run agy opencode)" = "agy,claude|claude|0" ]'
check "the implementing engine is not chosen while an independent engine is free" '[ "$(RC_AGY=75 run agy claude)" = "agy,opencode|opencode|0" ]'
check "agy out (75), OpenCode blocked, implementer Claude: Claude reviews as the last resort (less independent)" '[ "$(RC_AGY=75 B_OPENCODE=1 run agy claude)" = "agy,claude|claude|0" ]'
check "the implementer is blocked too: no review, exit 75" '[ "$(RC_AGY=75 B_OPENCODE=1 B_CLAUDE=1 run agy claude)" = "agy|agy|75" ]'
check "a time limit (124) is not retried" '[ "$(RC_AGY=124 run agy claude)" = "agy|agy|124" ]'
check "an engine that exited 75 but wrote a review is not retried: one call, its exit code" '[ "$(RC_AGY=75 WR_AGY=1 run agy claude)" = "agy|agy|75" ]'
check "two engines cannot start: the third one" '[ "$(RC_AGY=75 RC_OPENCODE=75 run agy none)" = "agy,opencode,claude|claude|0" ]'
check "no candidate left: the exit code of the last engine" '[ "$(RC_AGY=75 RC_OPENCODE=75 RC_CLAUDE=75 run agy none)" = "agy,opencode,claude|claude|75" ]'
check "a late error (EPROTO, exit 1) after a complete review.md + valid review.json: the written result is kept (exit 0)" '[ "$(RC_AGY=1 WR_AGY=1 WJ_AGY=ok run agy claude)" = "agy|agy|0" ]'
check "a late error with a broken review.json: still a failure" '[ "$(RC_AGY=1 WR_AGY=1 WJ_AGY=bad run agy claude)" = "agy|agy|1" ]'
check "a skeleton review (no checked file, no remark) is not published: the next engine reviews" '[ "$(WJ_AGY=skel WR_AGY=1 run agy claude)" = "agy,opencode|opencode|0" ]'
check "a skeleton review of a complete exit 0 run with no other engine: one more try on the same engine, then it fails" '[ "$(WJ_AGY=skel WR_AGY=1 B_OPENCODE=1 B_CLAUDE=1 run agy claude)" = "agy,agy|agy|1" ]'
check "a skeleton review is not kept after a late error either" '[ "$(RC_AGY=1 WR_AGY=1 WJ_AGY=skel B_OPENCODE=1 B_CLAUDE=1 run agy claude)" = "agy|agy|1" ]'
printf '%s\n' 'diff --git a/old.py b/old.py' 'deleted file mode 100644' '--- a/old.py' '+++ /dev/null' '@@ -1 +0,0 @@' '-x' > "$w/pr.diff"
check "a deletion-only diff: a skeleton review is still empty" '[ "$(WJ_AGY=skel WR_AGY=1 run agy claude)" = "agy,opencode|opencode|0" ]'
printf '%s\n' 'diff --git a/a.py b/b.py' 'similarity index 100%' 'rename from a.py' 'rename to b.py' > "$w/pr.diff"
check "a rename-only diff: a skeleton review is still empty" '[ "$(WJ_AGY=skel WR_AGY=1 run agy claude)" = "agy,opencode|opencode|0" ]'
printf '%s\n' 'diff --git a/a.py b/a.py' '--- a/a.py' '+++ b/a.py' '@@ -1 +1 @@' '-x' '+y' > "$w/pr.diff"
printf '%s\n' 'diff --git a/b/n.py b/b/n.py' '--- a/b/n.py' '+++ b/b/n.py' '@@ -1 +1 @@' '-x' '+y' > "$w/pr.diff"
echo '{"findings":[],"checked":["b/n.py"]}' > "$w/rj.json"
check "a changed file under a real b/ directory counts as read" '. "$w/cfg/review-complete.sh"; ! review_read_none "$w/rj.json" "$w/pr.diff"'
echo '{"findings":[],"checked":["./b/n.py"]}' > "$w/rj.json"
check "a ./ prefix is still accepted" '. "$w/cfg/review-complete.sh"; ! review_read_none "$w/rj.json" "$w/pr.diff"'
printf '%s\n' 'diff --git "a/\303\251.py" "b/\303\251.py"' '--- "a/\303\251.py"' > "$w/pr.diff"
echo '{"findings":[]}' > "$w/rj.json"
check "a quoted path in a header: no claim, the review is kept" '. "$w/cfg/review-complete.sh"; ! review_read_none "$w/rj.json" "$w/pr.diff"'
printf '%s\n' 'diff --git a/x b/y.py b/x b/y.py' '--- a/x b/y.py' > "$w/pr.diff"
echo '{"findings":[],"checked":["x b/y.py"]}' > "$w/rj.json"
check "a path with ' b/' inside is matched whole" '. "$w/cfg/review-complete.sh"; ! review_read_none "$w/rj.json" "$w/pr.diff"'
# publish writes out/net-error when GitHub is unreachable (report-failure and resume read it): its workspace must be writable (asf#752)
check "publish of pr-review-agent mounts the workspace writable (net-error marker)" 'python3 - "$y" <<PY
import sys, yaml
p = yaml.safe_load(open(sys.argv[1]))
t = next(t for t in p["spec"]["tasks"] if t["name"] == "publish")
ws = t["taskSpec"]["workspaces"][0]
sys.exit(1 if ws.get("readOnly") else 0)
PY'
printf '%s\n' 'diff --git a/a.py b/a.py' '--- a/a.py' '+++ b/a.py' '@@ -1 +1 @@' '-x' '+y' > "$w/pr.diff"
printf '# Summary\n\nChange under review. Code inspection in progress.\n' > "$w/rp.md"
echo '{"findings":[],"checked":["a.py"]}' > "$w/rj.json"
check "placeholder text in review.md is an empty review even when checked lists a file (asf#766)" '. "$w/cfg/review-complete.sh"; review_read_none "$w/rj.json" "$w/pr.diff" "$w/rp.md"'
echo '{"findings":[{"severity":"minor","path":"a.py","line":1,"body":"x"}],"checked":["a.py"]}' > "$w/rj.json"
check "a placeholder with a real remark is kept" '. "$w/cfg/review-complete.sh"; ! review_read_none "$w/rj.json" "$w/pr.diff" "$w/rp.md"'
echo '{"findings":[],"checked":["a.py"]}' > "$w/rj.json"; echo '# Summary\nAll good.' > "$w/rp.md"
check "a finished review with checked file is kept" '. "$w/cfg/review-complete.sh"; ! review_read_none "$w/rj.json" "$w/pr.diff" "$w/rp.md"'
# a clean exit (0) without review.md (asf#766, 2026-12-21: OpenCode exited after a rejected permission and wrote nothing): next engine, or one more try on the same one, then exit 1
printf '%s\n' 'diff --git a/a.py b/a.py' '--- a/a.py' '+++ b/a.py' '@@ -1 +1 @@' '-x' '+y' > "$w/pr.diff"
check "exit 0 without review.md: the next engine reviews" '[ "$(NOWR_OPENCODE=1 run opencode claude)" = "opencode,agy|agy|0" ]'
check "exit 0 without review.md, no other engine free: one more try on the same engine, then exit 1" '[ "$(NOWR_AGY=1 B_OPENCODE=1 B_CLAUDE=1 run agy claude)" = "agy,agy|agy|1" ]'
check "exit 124 without review.md stays unretried" '[ "$(RC_AGY=124 run agy claude)" = "agy|agy|124" ]'
# 2026-12-29, plan R step 2: an engine over its pace (llm_pace_zero: Go over its weekly or monthly window, claude-api over twice its daily pace) is not tried in the retry either
check "Go over its pace: agy cannot start, implementation on opencode: Claude reviews" '[ "$(GZERO=1 RC_AGY=75 run agy opencode)" = "agy,claude|claude|0" ]'
check "Go over its pace: agy cannot start, implementation on claude, agy out: Go as the last resort" '[ "$(GZERO=1 RC_AGY=75 run agy claude)" = "agy,opencode|opencode|0" ]'
check "Go over its pace: implementation on none, agy out: claude before Go" '[ "$(GZERO=1 RC_AGY=75 run agy none)" = "agy,claude|claude|0" ]'
check "Go over its pace: implementation on agy, claude-api first engine out (75): Claude, not Go" '[ "$(GZERO=1 RC_CLAUDE_API=75 run claude-api agy)" = "claude-api,claude|claude|0" ]'
check "Go score unknown (stale Lease): Go is the last resort, not the first retry" '[ "$(GUNKNOWN=1 RC_AGY=75 run agy none)" = "agy,claude|claude|0" ]'
check "Go with room: agy cannot start, implementation on claude: Go is tried in its turn" '[ "$(RC_AGY=75 run agy claude)" = "agy,opencode|opencode|0" ]'
check "pace: claude-api over twice its pace is not tried in the retry (Max next)" '[ "$(API=1 AZERO=1 RC_AGY=75 B_CLAUDE=1 B_OPENCODE=1 run agy opencode)" = "agy|agy|75" ]'
check "pace: claude-api with room is tried when agy and Max cannot" '[ "$(API=1 RC_AGY=75 B_CLAUDE=1 B_OPENCODE=1 run agy opencode)" = "agy,claude-api|claude-api|0" ]'
rm -f "$w/cfg/routing.env"
[ "$fails" -eq 0 ] && echo "all tests passed" || { echo "$fails failed"; exit 1; }
