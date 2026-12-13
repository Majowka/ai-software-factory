usage_footer_total() {
  local out="${USAGE_OUT_DIR:-/workspace/out}" old="$1" tasks prev rid
  tasks="$out/agent-tasks.jsonl"
  [ -s "$tasks" ] && command -v jq >/dev/null 2>&1 || return 0
  rid="$(printf '%s' "${HOSTNAME:-}" | sed -E 's/-pod$//; :a; /-[0-9]+-[a-f]{12}$/b; s/-[a-z]+$//; ta' | sed -nE '/^(issue-agent|issue-comment-agent|pr-comment-agent|pr-review-agent)(-auto|-obs)?-[a-z0-9-]+$/p')"
  [ -n "$rid" ] || rid="${HOSTNAME:-run}"
  prev="$(sed -n 's/^<!-- ai-factory:usage \(.*\) -->$/\1/p' "$old" 2>/dev/null | tail -n 1)"
  [ -n "$prev" ] || prev='{}'
  jq -rs --argjson prev "$(jq -c . <<<"$prev" 2>/dev/null || echo '{}')" --arg rid "$rid" '
    def num: tostring | if length <= 3 then . else (.[:-3] | num) + "," + .[-3:] end;
    def dur: if . >= 3600 then "\(. / 3600 | floor)h \(. % 3600 / 60 | floor)m" elif . >= 60 then "\(. / 60 | floor)m \(. % 60)s" else "\(.)s" end;
    [.[] | objects | select((.tok.t // 0) > 0)] as $u
    | if ($u | length) == 0 then empty else
        {id: $rid, t: ($u | map(.tok.t) | add), s: ($u | map(.s // 0) | add), usd: ($u | map(.usd // 0) | add | . * 10000 | round / 10000), tasks: ($u | map(.task))} as $cur
        | (($prev.runs // (if $prev.run then [$prev.run] else [] end)) | map(select(.id == null or .id != $rid))) as $before
        | ($before + [$cur]) as $runs
        | ($runs | map(.t) | add) as $t | ($runs | map(.s // 0) | add) as $s | ($runs | map(.usd // 0) | add | . * 10000 | round / 10000) as $usd
        | "\n---\n<sub>AI factory: spent \($s | floor | dur) and \($t | num) tokens on this over \($runs | length) run\(if ($runs | length) == 1 then "" else "s" end)"
          + " (\([$runs | to_entries[] | "run \(.key + 1): \(.value.s | floor | dur), \(.value.t | num) tokens\(if (.value.usd // 0) > 0 then ", $\(.value.usd * 100 | round / 100)" else "" end) (\(.value.tasks | join(", ")))"] | join("; "))"
          + "; usage includes cache and reasoning\(if $usd > 0 then "; list-price cost $\($usd * 100 | round / 100)" else "" end)).</sub>\n<!-- ai-factory:usage \({runs: $runs, run: {t: $t, s: $s, usd: $usd, tasks: ($runs | map(.tasks) | add)}} | tojson) -->"
      end' "$tasks" 2>/dev/null || return 0
}
