#!/usr/bin/env bash
# Pick a measured OpenCode Free egress route that is not quota-blocked, preferring the least-loaded IP.
# A group of one node (a hostname pin to a single 4-CPU worker) fills up with a few runs and its pod then waits for CPU (24.12: 4.5 min on sysclay-1,
# a hostname pin cannot be served by Karpenter), so the load is divided by the group's node count: `nodes` of the route, else the hostname values of its
# matchExpressions, else 8 (a pool).
# Equal weighted load (idle groups): the group with more nodes first, not the lowest address: a one-node group shares its few CPU with CI runners and a
# pod pinned to it can wait minutes for CPU (a hostname pin cannot trigger a new node).
# Args: llm-block Lease list JSON, run-note Lease list JSON, PipelineRun JSONL, routes assigned this dispatch round.
free_egress_select() {
  local leases="$1" notes="$2" runs="$3" added="$4" now="${5:-$(date +%s)}"
  jq -cn --slurpfile config "${FREE_EGRESS_ROUTES_FILE:-/egress/routes.json}" --slurpfile leases "$leases" \
    --slurpfile notes "$notes" --slurpfile runs "$runs" --argjson added "$added" --argjson now "$now" '
    ($config[0].groups // []) as $groups
    | [ $groups[] as $g
        | ($g.ip | gsub("\\."; "-")) as $suffix
        | ([$leases[0].items[]? | select(.metadata.name == ("llm-block-opencode-free-" + $suffix)
              or .metadata.name == "llm-block-opencode-free")
            | (.metadata.annotations["ai-factory/until"] // "" | fromdateiso8601? // 0)]
           + [$notes[0].items[]? | .metadata.annotations["ai-factory/quota-opencode-free-" + $suffix] // empty
              | split(" ")[0] | tonumber? // 0] | max // 0) as $until
        | ([$runs[] | select((.pending | not) and (.done | not) and .egress_ip == $g.ip)] | length) as $active
        | ($g.nodes // ([$g.matchExpressions[]? | select(.key == "kubernetes.io/hostname" and .operator == "In") | (.values | length)] | add) // 8) as $nodes
        | {ip: $g.ip, matchExpressions: $g.matchExpressions, until: $until, nodes: ($nodes | if . < 1 then 1 else . end),
           blocked: ($until > $now), load: ($active + ($added[$g.ip] // 0)), priority: ($g.priority // 0)} ]
    | if length == 0 then error("no configured OpenCode Free egress groups") else
        . as $all
        | [ .[] | select(.blocked | not) ]
        | if length == 0 then error("all OpenCode Free egress groups are quota-blocked") else
            sort_by([((.load + .priority) / .nodes), .load, (0 - .nodes), .until, .ip]) | .[0]
            | {ip, matchExpressions,
               table: [$all[] | {ip, load, nodes, priority, blocked, until}]}
          end
      end'
}
