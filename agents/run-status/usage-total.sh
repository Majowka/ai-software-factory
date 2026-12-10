# Running token total of an issue / pull request, appended to its status comment (sourced by run-status.sh).
# Every finished run adds the tokens its record-run task wrote (result `summary`, field `tokens`: i input, o output,
# r reasoning, cr cache read, cw cache write, t total, usd). The total lives in the status comment itself, in the hidden
# line `<!-- ai-factory:usage-total {...} -->` with the names of the runs already counted (so a run counts once, also
# after a restart of this Deployment and after run-pruner deleted the run). Needs find_comment, $STATE, jq.
#
# usage_total KEY REPO NUMBER TARGET_JSON: appends the total to $STATE/body.md; nothing when no run has tokens yet.
# Returns 1 when the comment could not be read (the caller keeps the body as it is and tries again next round).
usage_total() {
  local key="$1" repo="$2" number="$3" t="$4" f="$STATE/targets/${1}.usage" run tok new
  if [ ! -s "$f" ]; then
    find_comment "$repo" "$number" || return 1
    jq -r '.body // ""' "$STATE/found.json" | tr -d '\r' | sed -n 's/^<!-- ai-factory:usage-total \(.*\) -->$/\1/p' | tail -n 1 > "$f"
    [ -s "$f" ] && jq -e . "$f" >/dev/null 2>&1 || echo '{"i":0,"o":0,"r":0,"cr":0,"cw":0,"t":0,"usd":0,"runs":[]}' > "$f"
  fi
  while IFS= read -r run; do
    [ -n "$run" ] || continue
    jq -e --arg r "$run" '.runs | index($r)' "$f" >/dev/null 2>&1 && continue
    # The record-run TaskRun of the run; no tokens (old image, killed engine): the run is counted without any
    tok="$(jq -sc --arg r "$run" '[.[] | select(.run == $r and .task == "record-run")] | first // {}
      | ((.summary // "{}") | (if type == "string" then (fromjson? // {}) else . end)) | .tokens // {}' "$STATE/taskruns.jsonl" 2>/dev/null)" || continue
    [ -n "$tok" ] || continue
    new="$(jq -c --argjson k "$tok" --arg r "$run" '
      . as $c | reduce ("i","o","r","cr","cw","t") as $x (.; .[$x] = ((.[$x] // 0) + ($k[$x] // 0)))
      | .usd = ((($c.usd // 0) + ($k.usd // 0)) * 10000 | round / 10000) | .runs = ((.runs + [$r]) | .[-60:])' "$f")" || continue
    printf '%s\n' "$new" > "$f"
  done < <(jq -r '.finished[]?' <<<"$t")
  jq -e '.t > 0' "$f" >/dev/null 2>&1 || return 0
  jq -r --arg n "$number" '
    def num: tostring | if length <= 3 then . else (.[:-3] | num) + "," + .[-3:] end;
    "\n---\n<sub>Tokens spent on #\($n) so far: **\(.t | num)** in \(.runs | length) run(s) (\(.cr | num) of them cache reads; usage includes cache and reasoning"
    + (if .usd > 0 then "; list-price cost $\(.usd * 100 | round / 100)" else "" end) + ").</sub>\n<!-- ai-factory:usage-total \(tojson) -->"' "$f" >> "$STATE/body.md"
}
