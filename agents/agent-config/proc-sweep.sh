proc_stat_fields() { # <pid> -> ps_state ps_ppid ps_sid from /proc/<pid>/stat (the name may hold spaces and parens)
  local line
  read -r line < "/proc/$1/stat" 2>/dev/null || return 1
  read -r ps_state ps_ppid _ ps_sid _ <<< "${line##*) }"
}
proc_name() { local n; read -r n < "/proc/$1/comm" 2>/dev/null; printf '%s' "${n:-?}"; }
proc_kill_session() {
  local sid="$1" log="${2:-/dev/null}" st pid names=""
  [[ "$sid" =~ ^[0-9]+$ ]] && [ "$sid" -gt 1 ] || return 0
  for st in /proc/[0-9]*/stat; do
    pid="${st#/proc/}"; pid="${pid%/stat}"
    [ "$pid" = "$BASHPID" ] && continue
    proc_stat_fields "$pid" || continue
    if [ "$ps_sid" = "$sid" ] && [ "$ps_state" != Z ]; then
      names+=" $(proc_name "$pid")"; kill -KILL "$pid" 2>/dev/null
    fi
  done
  [ -z "$names" ] || echo "Engine session ${sid}: killed what was still running:${names}" >> "$log"
  return 0
}
proc_sweep() {
  local label="${1:-}" log="${2:-/dev/null}" me="$BASHPID" pass st pid p root changed names="" n=0
  local -A par=() state=() desc=()
  case "${PROC_SWEEP:-}" in
    1) ;;
    "") local init=""; IFS= read -r -d '' init < /proc/1/cmdline 2>/dev/null; [ "$init" = /tekton/bin/entrypoint ] || return 0 ;;
    *) return 0 ;;
  esac
  for pass in 1 2 3 4 5 6 7 8 9 10; do
    par=(); state=(); desc=()
    for st in /proc/[0-9]*/stat; do
      pid="${st#/proc/}"; pid="${pid%/stat}"
      proc_stat_fields "$pid" || continue
      par[$pid]="$ps_ppid"; state[$pid]="$ps_state"
    done
    # The step's top process: the ancestor of this shell right under PID 1
    p="$me"; root=""
    while [ -n "$p" ] && [ "$p" != 0 ] && [ "$p" != 1 ]; do
      [ "${par[$p]:-}" = 1 ] && { root="$p"; break; }
      p="${par[$p]:-}"
    done
    if [ -z "$root" ]; then
      echo "Process sweep${label:+ (${label})}: skipped, this shell does not run under PID 1 of its own container" >> "$log"
      return 0
    fi
    desc[$root]=1; changed=1
    while [ -n "$changed" ]; do
      changed=""
      for pid in "${!par[@]}"; do
        if [ -z "${desc[$pid]:-}" ] && [ -n "${desc[${par[$pid]}]:-}" ]; then desc[$pid]=1; changed=1; fi
      done
    done
    changed=""
    for pid in "${!par[@]}"; do
      [ "$pid" = 1 ] || [ -n "${desc[$pid]:-}" ] || [ "${state[$pid]}" = Z ] && continue
      names+=" $(proc_name "$pid")"; n=$((n + 1)); kill -KILL "$pid" 2>/dev/null; changed=1
    done
    [ -n "$changed" ] || break
    sleep 0.2
  done
  [ "$n" -eq 0 ] || echo "Process sweep${label:+ (${label})}: killed ${n} process(es) left behind:${names}" | tee -a "$log" >&2
  return 0
}
