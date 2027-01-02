#!/usr/bin/env bash
in="$(cat)" || exit 0
sid="$(jq -r '.session_id // empty' <<<"$in" 2>/dev/null)" || exit 0
[[ "$sid" =~ ^[A-Za-z0-9._-]{1,80}$ ]] || exit 0
dir="${FACTORY_LSP_GATE_DIR:-/tmp/factory-lsp-gate}/$sid"
mkdir -p "$dir" 2>/dev/null || exit 0
if [ "${1:-}" = mark ]; then : > "$dir/lsp" 2>/dev/null; exit 0; fi
# hint (PostToolUse, matcher Read): after a read of a file that the edit gate below would guard, while the session has made no LSP call yet, the
# agent is told BEFORE it plans its edits that the first edit needs one LSP call. Canary run issue-comment-agent-7571955298 (2026-12-10, size S
# without a plan step since #445): Haiku read text.go and text_test.go, then sent both edits at once, both refused (tools.denied 2, canary failed).
# Once per session, never a refusal (additionalContext only). Fail-open like the rest.
if [ "${1:-}" = hint ]; then
  # only where the session has the LSP tool at all (same condition as the read gate below; not in the review of a pull request)
  case "${FACTORY_LSP_READ_GATE:-}" in 1|soft) ;; *) exit 0 ;; esac
  [ -e "$dir/lsp" ] && exit 0
  [ -e "$dir/hinted" ] && exit 0
  path="$(jq -r '.tool_input.file_path // empty' <<<"$in" 2>/dev/null)" || exit 0
  case "$path" in *.go|*.py|*.pyi|*.ts|*.tsx) ;; *) exit 0 ;; esac
  # the same files as the edit gate below (no vendored/generated exclusions there, so none here)
  [ -f "$path" ] || exit 0
  git -c core.fsmonitor=false -C "$(dirname "$path")" ls-files --error-unmatch -- "$path" >/dev/null 2>&1 || exit 0
  : > "$dir/hinted" 2>/dev/null || exit 0
  jq -cn --arg f "$(basename "$path")" '{hookSpecificOutput: {hookEventName: "PostToolUse",
    additionalContext: ("Before you edit " + $f + " or any other existing Go, Python or TypeScript file: this session has made no LSP call yet, and the edit tool refuses such an edit until it has. Make one LSP call now, alone (findReferences on the symbol you will change, or documentSymbol on " + $f + " with line 1 and character 1), and send your edits only after its answer.")}}'
  exit 0
fi
# plan_names <path>: true when the plan of the task names the file as path:Symbol (implement and fix only, FACTORY_TARGETED_TESTS=1): the planner
# already looked the symbol up with LSP, so the implementer reads and edits the named range without a second lookup (2 runs of 2026-12-06: the first
# edit came at turn 5, after grep and documentSymbol of files the plan had named). The exemption is for the named files only.
plan_names() {
  [ "${FACTORY_TARGETED_TESTS:-}" = 1 ] || return 1
  local plan="${FACTORY_PLAN_FILE:-/workspace/out/plan.md}" rel
  [ -s "$plan" ] || return 1
  rel="$(git -c core.fsmonitor=false -C "$(dirname "$1")" ls-files --full-name -- "$1" 2>/dev/null | head -n 1)"
  [ -n "$rel" ] || return 1
  # anchored: the path must not continue to the left (main.go: does not match cmd/main.go:Run)
  grep -qE -- "(^|[^A-Za-z0-9_./-])$(printf '%s' "$rel" | sed 's/[][\\.*^$(){}?+|\/]/\\&/g'):" "$plan"
}
# read: the first Read of a large (> FACTORY_LSP_READ_MIN_LINES, default 300 lines; 2026-12-09: refusals of files of 50-170 lines), git-tracked Go/Python/TypeScript file is refused until the session
# called LSP (telemetry 2026-12-06: LSP in 0 of 61 plans and 1 of 213 reviews, they have no Edit to gate). Own counters (2 per file, 4 per session)
# so that this never uses up the budget of the edit gate; the refused path is not a protected file (no refused-paths entry).
# Only where the session has the LSP tool at all: run_claude sets FACTORY_LSP_READ_GATE=1 when it passes the LSP plugins (not in the review of a
# pull request, which runs without language servers on purpose: tsserver executes code of the repository's node_modules).
if [ "${1:-}" = read ]; then
  case "${FACTORY_LSP_READ_GATE:-}" in 1|soft) ;; *) exit 0 ;; esac
  [ -e "$dir/lsp" ] && exit 0
  path="$(jq -r '.tool_input.file_path // empty' <<<"$in" 2>/dev/null)" || exit 0
  # soft (review and ci-fix: 35 of 47 refusals on 2026-12-08, the agents repeated the refused read): a read with a range of at most FACTORY_LSP_READ_LINES lines is what the
  # gate asks for in the end, so it passes; only an unranged read or a wide range of a large file is refused
  if [ "${FACTORY_LSP_READ_GATE:-}" = soft ]; then
    lim="$(jq -r '.tool_input.limit // empty' <<<"$in" 2>/dev/null)" || exit 0
    [[ "$lim" =~ ^[0-9]+$ ]] && [ "$lim" -le "${FACTORY_LSP_READ_LINES:-150}" ] && exit 0
  fi
  case "$path" in *.go|*.py|*.pyi|*.ts|*.tsx) ;; *) exit 0 ;; esac
  # files that the language servers do not serve or that nobody navigates by symbol: dependencies, vendored and generated code, type stubs (d.ts), protobuf output
  case "$path" in */node_modules/*|*/vendor/*|*/.venv/*|*/site-packages/*|*/dist/*|*.d.ts|*.pb.go|*_generated.go|*.gen.go|*_pb2.py|*_pb2_grpc.py) exit 0 ;; esac
  [ -f "$path" ] || exit 0
  [ "$(wc -l < "$path" 2>/dev/null || echo 0)" -gt "${FACTORY_LSP_READ_MIN_LINES:-300}" ] || exit 0
  git -c core.fsmonitor=false -C "$(dirname "$path")" ls-files --error-unmatch -- "$path" >/dev/null 2>&1 || exit 0
  plan_names "$path" && exit 0
  key="$(printf '%s' "$path" | cksum | cut -d' ' -f1)"
  n="$(cat "$dir/rdenied-$key" 2>/dev/null || echo 0)"; [[ "$n" =~ ^[0-9]+$ ]] || n=0
  t="$(cat "$dir/rdenied" 2>/dev/null || echo 0)"; [[ "$t" =~ ^[0-9]+$ ]] || t=0
  [ "$n" -lt 2 ] && [ "$t" -lt 4 ] || exit 0
  echo $((n + 1)) > "$dir/rdenied-$key" 2>/dev/null || exit 0
  echo $((t + 1)) > "$dir/rdenied" 2>/dev/null || exit 0
  jq -cn --arg f "$(basename "$path")" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny",
    permissionDecisionReason: ("Reading " + $f + " is not allowed here yet: it is a large source file and the factory requires one LSP call before the first read of such a file. Nothing was read. Call the LSP tool now (documentSymbol on this file with line 1 and character 1, or findReferences / goToDefinition on the symbol you look for), then Read only the range you need (offset and limit) from its answer.")}}'
  exit 0
fi
[ "${1:-}" = gate ] || exit 0
# a run without the lsp tool (label lsp:off, set by agent-run.sh) cannot make the call this gate asks for
[ -z "${FACTORY_LSP_OFF:-}" ] || exit 0
[ -e "$dir/lsp" ] && exit 0
path="$(jq -r '.tool_input.file_path // empty' <<<"$in" 2>/dev/null)" || exit 0
case "$path" in *.go|*.py|*.pyi|*.ts|*.tsx) ;; *) exit 0 ;; esac
[ -f "$path" ] || exit 0
# a file that git does not track is new in this session (the agent created it, with Write or a heredoc): it has no history to look up
git -c core.fsmonitor=false -C "$(dirname "$path")" ls-files --error-unmatch -- "$path" >/dev/null 2>&1 || exit 0
# No plan exemption here (rounds 11 of mm: implement on Haiku made 0 LSP calls in three runs because the plan-named files were exempt): the READ of a
# plan-named range stays free, but the first EDIT needs one LSP call in the session (findReferences of the symbol the plan names = the callers and tests
# the change touches, a few seconds), so every implement/fix that edits Go, Python or TypeScript has tools.by.lsp > 0.
# at most 2 refusals per file and 8 per session: a batch of parallel edits of different files is refused as a whole (the model has not seen
# the first refusal yet), and a broken LSP tool still cannot stall the run
key="$(printf '%s' "$path" | cksum | cut -d' ' -f1)"
n="$(cat "$dir/denied-$key" 2>/dev/null || echo 0)"; [[ "$n" =~ ^[0-9]+$ ]] || n=0
t="$(cat "$dir/denied" 2>/dev/null || echo 0)"; [[ "$t" =~ ^[0-9]+$ ]] || t=0
[ "$n" -lt 2 ] && [ "$t" -lt 8 ] || exit 0
echo $((n + 1)) > "$dir/denied-$key" 2>/dev/null || exit 0
echo $((t + 1)) > "$dir/denied" 2>/dev/null || exit 0
printf '%s\n' "$path" >> "${FACTORY_LSP_GATE_DIR:-/tmp/factory-lsp-gate}/refused-paths" 2>/dev/null
jq -cn --arg f "$(basename "$path")" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny",
  permissionDecisionReason: ("Not edited: " + $f + ". The factory requires one LSP call before the first edit of a Go, Python or TypeScript file. Nothing was changed. Call the LSP tool now (documentSymbol on this file with line 1 and character 1, or findReferences on the symbol you are about to change), read what it returns, then repeat the same edit.")}}'
