usage_footer() {
  local out="${USAGE_OUT_DIR:-/workspace/out}" stage="$1" cache done n text tasks
  tasks="$out/agent-tasks.jsonl"
  cache="$out/usage-footer.${stage}.md"
  if [ -f "$cache" ]; then grep -v '^<!-- ai-factory:usage ' "$cache"; return 0; fi
  [ -s "$tasks" ] && command -v jq >/dev/null 2>&1 || return 0
  done="$(cat "$out/usage-reported" 2>/dev/null || echo 0)"; [[ "$done" =~ ^[0-9]+$ ]] || done=0
  n="$(jq -s '[.[] | objects] | length' "$tasks" 2>/dev/null)" || return 0
  # The publish stage shows every phase of the run (the plan was reported in its own comment, but the cost of the pull request
  # is the sum of all); its marker counts only the tasks no earlier post reported.
  all=0; [ "$stage" = publish ] && all=1
  text="$(jq -rs --argjson from "$done" --argjson all "$all" '
    def num: tostring | if length <= 3 then . else (.[:-3] | num) + "," + .[-3:] end;
    def dur: if . >= 3600 then "\(. / 3600 | floor)h \(. % 3600 / 60 | floor)m" elif . >= 60 then "\(. / 60 | floor)m \(. % 60)s" else "\(.)s" end;
    [.[] | objects] as $every
    | [$every[$from:][] | select((.tok.t // 0) > 0)] as $u
    | (if $all == 1 then [$every[] | select((.tok.t // 0) > 0)] else $u end) as $v
    | if ($u | length) == 0 then empty else
        ($v | map(.tok.t) | add) as $shown
        | ($v | map(.s // 0) | add) as $shownsecs
        | ($v | map(.usd // 0) | add) as $shownusd
        | ($u | map(.tok.t) | add) as $total
        | ($u | map(.s // 0) | add) as $secs
        | ($u | map(.usd // 0) | add) as $usd
        | "\n---\n<sub>AI factory: spent \($shownsecs | floor | dur) and \($shown | num) tokens on this (\([$v[] | "\(.task) \(.ran | last // .engine | sub("^(?<e>\\S+) \\S+/"; "\(.e) ")) \(.tok.t | num)"] | join(", ")); usage includes cache and reasoning\(if $shownusd > 0 then "; list-price cost $\($shownusd * 100 | round / 100)" else "" end)).</sub>\n<!-- ai-factory:usage \(
          {t: $total, i: ($u | map(.tok.i) | add), o: ($u | map(.tok.o) | add), r: ($u | map(.tok.r) | add), cr: ($u | map(.tok.cr) | add),
           cw: ($u | map(.tok.cw) | add), s: $secs, usd: $usd, tasks: ($u | map(.task))}
          + (if $all == 1 then {run: {t: $shown, s: $shownsecs, usd: $shownusd, tasks: ($v | map(.task))}} else {} end) | tojson) -->"
      end' "$tasks" 2>/dev/null)" || return 0
  printf '%s' "$n" > "$out/usage-reported" 2>/dev/null || true
  [ -n "$text" ] || return 0
  printf '%s\n' "$text" > "$cache" 2>/dev/null || true
  printf '%s\n' "$text"
}
