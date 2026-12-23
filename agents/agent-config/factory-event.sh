# Text of the automatic fix round: review_fix_body <review url> <round> <rounds>
review_fix_body() {
  printf '@ai fix the blocker remarks of the independent review %s (automatic round %s of %s). Fix every blocker it lists, with a test where the remark asks for one; take the major and minor remarks only when the fix is small and safe. If a blocker is wrong, leave the code and say why in your summary.' "$1" "$2" "$3"
}
# One-pod review (task send-event): publish left {id, url, title, base, round, max}; the payload is rebuilt here from the
# run's own repository and pull request (REPO_FULL_NAME, PR_NUMBER), never taken as it is.
# One-pod review of the free model (task send-event): publish left {kind: after-free, head, impl}; the paid review of that head is asked for
# here, in the pod that holds the webhook secret. The repository and the pull request are the run's own; the fields are checked.
factory_send_after_free() {
  local ev="$1" head impl
  head="$(jq -r '.head // ""' <<<"$ev")"; impl="$(jq -r '.impl // ""' <<<"$ev")"
  [[ "$head" =~ ^[0-9a-f]{40}$ && "$impl" =~ ^(opencode|opencode-free|claude|claude-api|agy)$ ]] || { echo "factory_send_after_free: bad fields" >&2; return 1; }
  # shellcheck disable=SC1091
  ( local AUTO_REVIEW=1 AUTO_REVIEW_ENGINE_FOR_OPENCODE=claude AUTO_REVIEW_ENGINE_FOR_CLAUDE=opencode AUTO_REVIEW_ENGINE_FOR_CLAUDE_API=opencode
    [ -f "${AGENT_CONFIG_DIR:-/config}/review.env" ] && . "${AGENT_CONFIG_DIR:-/config}/review.env"
    . "${AGENT_CONFIG_DIR:-/config}/review-gate.sh"; REVIEW_IMPL_ENGINE="$impl"; review_request "$PR_NUMBER" "$head" after-free )
}
factory_send_review_fix() {
  local ev="$1" url id base round max payload
  url="$(jq -r '.url // ""' <<<"$ev")"; id="$(jq -r '.id // ""' <<<"$ev")"; base="$(jq -r '.base // ""' <<<"$ev")"
  round="$(jq -r '.round // ""' <<<"$ev")"; max="$(jq -r '.max // ""' <<<"$ev")"
  [[ "$url" == "https://github.com/${REPO_FULL_NAME}/pull/${PR_NUMBER}#"* && "$url" =~ ^[A-Za-z0-9:/._#-]+$ ]] || { echo "factory_send_review_fix: bad url" >&2; return 1; }
  [[ "$id" =~ ^[A-Za-z0-9_-]{1,40}$ && "$round" =~ ^[0-9]{1,2}$ && "$max" =~ ^[0-9]{1,2}$ && ${#base} -le 200 ]] && git check-ref-format "refs/heads/$base" \
    || { echo "factory_send_review_fix: bad fields" >&2; return 1; }
  payload="$(jq -cn --arg repo "$REPO_FULL_NAME" --arg n "$PR_NUMBER" --arg id "$id" --arg url "$url" \
    --arg title "$(jq -r '.title // "" | tostring' <<<"$ev")" --arg base "$base" --arg body "$(review_fix_body "$url" "$round" "$max")" \
    '{repository: {full_name: $repo, clone_url: "https://github.com/\($repo).git", default_branch: $base},
      pull_request: {number: ($n | tonumber), title: $title}, review: {id: $id, html_url: $url}, comment_body: $body}')"
  factory_event factory_review_fix "$payload"
}
factory_event() {
  local type="$1" payload="$2" url="${FACTORY_EVENTS_URL:-http://el-new-issue:8080}" sig code try
  [ -n "${FACTORY_WEBHOOK_SECRET:-}" ] || { echo "factory_event: no FACTORY_WEBHOOK_SECRET in this step" >&2; return 1; }
  sig="$(printf '%s' "$payload" | openssl dgst -sha256 -hmac "$FACTORY_WEBHOOK_SECRET" | sed 's/^.* //')"
  for try in 1 2 3; do
    code="$(printf '%s' "$payload" | curl -q -sS -o /dev/null -w '%{http_code}' --max-time 30 -X POST \
      -H 'Content-Type: application/json' -H "X-GitHub-Event: ${type}" -H "X-GitHub-Delivery: factory-$(date +%s)-${RANDOM}" \
      -H "X-Hub-Signature-256: sha256=${sig}" --data-binary @- "$url" 2>/dev/null || echo 000)"
    case "$code" in 2??) return 0 ;; esac
    echo "factory_event ${type}: listener answered HTTP ${code} (try ${try} of 3)" >&2
    [ "$try" = 3 ] || sleep $((try * 10))
  done
  return 1
}
