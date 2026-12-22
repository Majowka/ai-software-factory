#!/usr/bin/env bash
# Budget of GitHub content writes (labels, comments, field changes) shared by every factory writer in the run-dispatcher
# pod. GitHub's secondary limits for one installation: 80 content writes a minute and 500 an hour, at least 1 s between
# mutations. Of the factory's 400 an hour, 100 are kept for the agents' own writes (comments, pull requests, reviews),
# which this counter cannot see: GH_WRITE_BUDGET (300) an hour and GH_WRITE_PER_MIN (70) a minute for the reconciler.
# Every GitHub answer updates the remaining rate limit (x-ratelimit-remaining); below GH_MIN_REMAINING no write starts.
# A 403 / 429 (BACKOFF_FILE, epoch) stops every write until then. Needs BUDGET_FILE on the shared volume.

GH_WRITE_BUDGET="${GH_WRITE_BUDGET:-300}"
GH_WRITE_PER_MIN="${GH_WRITE_PER_MIN:-70}"
GH_MIN_REMAINING="${GH_MIN_REMAINING:-500}"
BUDGET_FILE="${BUDGET_FILE:-/shared/gh-writes.log}"
BUDGET_REMAINING_FILE="${BUDGET_REMAINING_FILE:-${BUDGET_FILE%/*}/gh-remaining}"
BUDGET_WHY=""

# budget_flock VAR PATH: exclusive flock on PATH; sets VAR to the lock FD (caller closes it to unlock). 0 on success.
budget_flock() {
  eval "exec {$1}>>\"\$2\"" || return 1
  flock "${!1}" || { eval "exec {$1}>&-"; return 1; }
  return 0
}

# budget_count SECONDS: writes in the last SECONDS
budget_count() {
  awk -v t=$(( $(date +%s) - $1 )) '$1 > t { n++ } END { print n + 0 }' "$BUDGET_FILE" 2>/dev/null || echo 0
}

# budget_note HEADERFILE: keeps the remaining rate limit of a GitHub answer (nothing when it has none). The search API has a
# limit of its own (30 a minute): its x-ratelimit-remaining says nothing about the core / GraphQL limit the writes spend, so an
# answer of the "search" (or "code_search") resource is not kept (it blocked every write behind GH_MIN_REMAINING).
budget_note() {
  local r res lockfd tmp
  res="$(tr -d '\r' < "$1" 2>/dev/null | awk -F': *' 'tolower($1) == "x-ratelimit-resource" { v = $2 } END { print v }')"
  case "$res" in search|code_search) return 0 ;; esac
  r="$(tr -d '\r' < "$1" 2>/dev/null | awk -F': *' 'tolower($1) == "x-ratelimit-remaining" { v = $2 } END { print v }')"
  [ -n "$r" ] || return 0
  # flock + per-PID tmp: parallel writers must not share a fixed .tmp name
  budget_flock lockfd "${BUDGET_REMAINING_FILE}.lock" || return 0
  tmp="$BUDGET_REMAINING_FILE.$BASHPID.tmp"
  echo "$r $(date +%s)" > "$tmp" && mv "$tmp" "$BUDGET_REMAINING_FILE" || rm -f "$tmp"
  exec {lockfd}>&-
  return 0
}

# budget_take N [hi|conflict]: takes N writes. conflict (PR conflict handling) may also go GH_CONFLICT_RESERVE (10) past the
# budget, so cards and notes never hold a conflicting PR back (mesh-manager#8988 waited 22 min at 269/240); the per-minute cap still holds. 0 when they may go out now (after the 1 s gap between each of the N), 1 with the
# reason in BUDGET_WHY. The state labels of the mirror (hi) may use the whole GH_WRITE_BUDGET; every other writer (cards,
# reactions, comments, sweeps) leaves GH_LABEL_RESERVE of it (a fifth) to them, so a busy hour never holds ai:* labels
# back. Every write is noted with its caller (second column), and a refusal for the hour names the callers (at most once
# in 10 minutes). Parallel takes serialize on BUDGET_FILE.lock so prune/append cannot collide.
budget_take() {
  local n="${1:-1}" prio="${2:-}" now hour minute rem last limit="$GH_WRITE_BUDGET" who lockfd i tmp
  if [ "$prio" = conflict ]; then
    # conflict handling (update-branch, conflict run) is rare and a PR waits on it: the whole budget plus a small reserve of its own
    limit=$(( GH_WRITE_BUDGET + ${GH_CONFLICT_RESERVE:-10} ))
  elif [ "$prio" != hi ]; then
    limit=$(( GH_WRITE_BUDGET - ${GH_LABEL_RESERVE:-$(( GH_WRITE_BUDGET / 5 ))} ))
  fi
  # (a reserve of the whole budget or more would stop every other writer: it keeps at least a tenth)
  [ "$limit" -ge $(( GH_WRITE_BUDGET / 10 )) ] || limit=$(( GH_WRITE_BUDGET / 10 ))
  now="$(date +%s)"; BUDGET_WHY=""
  if [ "$(cat "${BACKOFF_FILE:-/dev/null}" 2>/dev/null || echo 0)" -gt "$now" ] 2>/dev/null; then
    BUDGET_WHY="GitHub asked to wait until $(date -u -d "@$(cat "$BACKOFF_FILE")" +%TZ)"; return 1
  fi
  rem="$(awk '{ print $1 }' "$BUDGET_REMAINING_FILE" 2>/dev/null)"
  if [ -n "$rem" ] && [ "$rem" -lt "$GH_MIN_REMAINING" ] 2>/dev/null; then BUDGET_WHY="rate limit remaining ${rem}"; return 1; fi
  who="${FUNCNAME[1]:-?}"
  budget_flock lockfd "${BUDGET_FILE}.lock" || { BUDGET_WHY="could not lock budget"; return 1; }
  now="$(date +%s)"
  hour="$(budget_count 3600)"; minute="$(budget_count 60)"
  if [ $((hour + n)) -gt "$limit" ]; then
    BUDGET_WHY="${hour} writes in the last hour (budget ${limit})"
    if [ -z "$(find "$BUDGET_FILE.said" -mmin -10 2>/dev/null)" ]; then
      : > "$BUDGET_FILE.said"
      echo "$(date -u +%FT%TZ) budget: ${hour} writes in the last hour by caller: $(awk -v t=$(( now - 3600 )) '$1 > t { c[$2 == "" ? "?" : $2]++ } END { for (k in c) printf "%s=%d ", k, c[k] }' "$BUDGET_FILE" 2>/dev/null)" >&2
    fi
    exec {lockfd}>&-
    return 1
  fi
  if [ $((minute + n)) -gt "$GH_WRITE_PER_MIN" ]; then
    BUDGET_WHY="${minute} writes in the last minute (${GH_WRITE_PER_MIN})"
    exec {lockfd}>&-
    return 1
  fi
  # One slot per second (GitHub's 1 s gap): sleep before each of the N notes when the previous stamp is this second
  for i in $(seq "$n"); do
    now="$(date +%s)"
    last="$(tail -n1 "$BUDGET_FILE" 2>/dev/null | awk '{ print $1 }')"
    [ -n "$last" ] && [ "$last" -ge "$now" ] 2>/dev/null && { sleep 1; now="$(date +%s)"; }
    echo "$now $who" >> "$BUDGET_FILE"
  done
  # Forget what is older than an hour (per-PID tmp under the same lock)
  if [ $((RANDOM % 20)) -eq 0 ]; then
    tmp="$BUDGET_FILE.$BASHPID.tmp"
    awk -v t=$((now - 3600)) '$1 > t' "$BUDGET_FILE" > "$tmp" 2>/dev/null && mv "$tmp" "$BUDGET_FILE"
    rm -f "$tmp"
  fi
  exec {lockfd}>&-
  return 0
}
