#!/usr/bin/env bash
# Live switches of the task reconciler (ConfigMap reconcile-mode, mounted at MODE_DIR and read again on every use, so a
# change needs no restart). One file per feature, each off | observe | enforce:
#   cancel  stop the runs of closed issues / merged or closed PRs, and start or resume none of them (reconcile, dispatch)
#   lease   one run per task (task Leases) and the resume budget per task (dispatch)
#   mirror  state labels ai:* on the issue and its PR, written by the bot (reconcile)
#   input   the state label as input: a person moves a task (reconcile)
#   commands  the `@ai size` commands in comments (commands.sh; its scan and reactions)
#   sync    the project board <-> label sync (reconcile)
#   wake    wake-ups from webhook events (reconcile)
#   review  automatic review runs: newest per PR, limit per day, debounce (dispatch)
#   stranded  a run whose volume node is gone: created again, the old one cancelled (stranded.sh); observe also notes the volume node as a run annotation
#   claude_unblock  early end of a Claude Max / OpenCode Go block when the provider's own reading is below the threshold (llm-unblock.sh, dispatcher usage poll)
# observe logs the same decision as enforce and writes nothing. A missing file or another value means the default.

# mode NAME: the switch of a feature
mode() {
  local v d
  case "$1" in cancel) d=enforce ;; lease|mirror|review|stranded) d=observe ;; *) d=off ;; esac
  v="$(tr -d '[:space:]' 2>/dev/null < "${MODE_DIR:-/mode}/$1")"
  case "$v" in off|observe|enforce) echo "$v" ;; *) echo "$d" ;; esac
}
