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

# budget_count SECONDS: writes in the last SECONDS
budget_count() {
  awk -v t=$(( $(date +%s) - $1 )) '$1 > t { n++ } END { print n + 0 }' "$BUDGET_FILE" 2>/dev/null || echo 0
}

# budget_note HEADERFILE: keeps the remaining rate limit of a GitHub answer (nothing when it has none). The search API has a
# limit of its own (30 a minute): its x-ratelimit-remaining says nothing about the core / GraphQL limit the writes spend, so an
# answer of the "search" (or "code_search") resource is not kept (it blocked every write behind GH_MIN_REMAINING).
budget_note() {
  local r res
  res="$(tr -d '\r' < "$1" 2>/dev/null | awk -F': *' 'tolower($1) == "x-ratelimit-resource" { v = $2 } END { print v }')"
  case "$res" in search|code_search) return 0 ;; esac
  r="$(tr -d '\r' < "$1" 2>/dev/null | awk -F': *' 'tolower($1) == "x-ratelimit-remaining" { v = $2 } END { print v }')"
  [ -n "$r" ] && echo "$r $(date +%s)" > "$BUDGET_REMAINING_FILE.tmp" && mv "$BUDGET_REMAINING_FILE.tmp" "$BUDGET_REMAINING_FILE"
  return 0
}

# budget_take N: takes N writes. 0 when they may go out now (after the 1 s gap), 1 with the reason in BUDGET_WHY.
budget_take() {
  local n="${1:-1}" now hour minute rem last
  now="$(date +%s)"; BUDGET_WHY=""
  if [ "$(cat "${BACKOFF_FILE:-/dev/null}" 2>/dev/null || echo 0)" -gt "$now" ] 2>/dev/null; then
    BUDGET_WHY="GitHub asked to wait until $(date -u -d "@$(cat "$BACKOFF_FILE")" +%TZ)"; return 1
  fi
  rem="$(awk '{ print $1 }' "$BUDGET_REMAINING_FILE" 2>/dev/null)"
  if [ -n "$rem" ] && [ "$rem" -lt "$GH_MIN_REMAINING" ] 2>/dev/null; then BUDGET_WHY="rate limit remaining ${rem}"; return 1; fi
  hour="$(budget_count 3600)"; minute="$(budget_count 60)"
  if [ $((hour + n)) -gt "$GH_WRITE_BUDGET" ]; then BUDGET_WHY="${hour} writes in the last hour (budget ${GH_WRITE_BUDGET})"; return 1; fi
  if [ $((minute + n)) -gt "$GH_WRITE_PER_MIN" ]; then BUDGET_WHY="${minute} writes in the last minute (${GH_WRITE_PER_MIN})"; return 1; fi
  last="$(tail -n1 "$BUDGET_FILE" 2>/dev/null | awk '{ print $1 }')"
  [ -n "$last" ] && [ "$last" -ge "$now" ] 2>/dev/null && { sleep 1; now="$(date +%s)"; }
  for _ in $(seq "$n"); do echo "$now" >> "$BUDGET_FILE"; done
  # Forget what is older than an hour
  if [ $((RANDOM % 20)) -eq 0 ]; then
    awk -v t=$((now - 3600)) '$1 > t' "$BUDGET_FILE" > "$BUDGET_FILE.tmp" 2>/dev/null && mv "$BUDGET_FILE.tmp" "$BUDGET_FILE"
  fi
  return 0
}
