#!/usr/bin/env bash
# free_egress_fit NODES_JSON PODS_JSON: {"<hostname>": <free millicpu>} for every Ready, schedulable node: allocatable CPU minus the CPU requests
# of its pods that are not finished (what a new pod can still request). Used to skip a group whose nodes cannot take a run pod.
free_egress_fit() {
  jq -cn --slurpfile nodes "$1" --slurpfile pods "$2" '
    def mcpu: if . == null then 0 elif type == "number" then . * 1000 elif endswith("m") then (.[:-1] | tonumber) else (tonumber * 1000) end;
    # what the scheduler reserves for a pod: the larger of the app containers and the biggest init container, plus the restartable (sidecar) init containers and the pod overhead (a slight over-count while init containers run)
    def podreq: ([.spec.containers[]?.resources.requests.cpu | mcpu] | add // 0) as $app
      | ([.spec.initContainers[]? | select(.restartPolicy == "Always") | .resources.requests.cpu | mcpu] | add // 0) as $side
      | ([.spec.initContainers[]? | select(.restartPolicy != "Always") | .resources.requests.cpu | mcpu] | max // 0) as $init
      | ([$app, $init] | max) + $side + (.spec.overhead.cpu | mcpu);
    # a pod that waits for CPU has no node yet: its request counts against the one hostname its required node affinity names
    def host($hostof): (if .spec.nodeName != null then ($hostof[.spec.nodeName] // .spec.nodeName) else null end) // (([.spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[]?.matchExpressions[]?
        | select(.key == "kubernetes.io/hostname" and .operator == "In") | .values] | if length == 1 and (.[0] | length) == 1 then .[0][0] else null end));
    ([$nodes[0].items[]? | {key: .metadata.name, value: (.metadata.labels["kubernetes.io/hostname"] // .metadata.name)}] | from_entries) as $hostof
    | ([$pods[0].items[]? | select(.status.phase | IN("Succeeded", "Failed") | not) | {n: host($hostof), c: podreq} | select(.n != null)]
     | group_by(.n) | map({key: .[0].n, value: (map(.c) | add)}) | from_entries) as $used
    | [$nodes[0].items[]?
       | select((.spec.unschedulable // false | not)
                and ([.status.conditions[]? | select(.type == "Ready")][0].status == "True"))
       | {key: .metadata.labels["kubernetes.io/hostname"], value: ((.status.allocatable.cpu | mcpu) - ($used[.metadata.labels["kubernetes.io/hostname"]] // 0)), pool: .metadata.labels.pool}] as $free
    # "pool:<label>": the free millicpu of all Ready schedulable nodes of that `pool` label, so a group pinned to a pool (not to hostnames) is skipped
    # when every node of the pool is cordoned or NotReady (2026-12-31: all kamil-poc nodes cordoned, runs pinned to the pool stayed Pending)
    | ([$free[] | {key: .key, value: .value}] | from_entries)
      + ([$free[] | select(.pool != null)] | group_by(.pool) | map({key: ("pool:" + .[0].pool), value: (map(.value) | add)}) | from_entries)'
}

# Pick a measured OpenCode Free egress route that is not quota-blocked, preferring the least-loaded IP.
# A group of one node (a hostname pin to a single 4-CPU worker) fills up with a few runs and its pod then waits for CPU (24.12: 4.5 min on sysclay-1,
# a hostname pin cannot be served by Karpenter), so the load is divided by the group's node count: `nodes` of the route, else the hostname values of its
# matchExpressions, else 8 (a pool).
# FREE_EGRESS_RESERVE_MCPU (default 350) is subtracted from every node for the pods of namespaces the dispatcher does not read (monitoring, kube-system, ...).
# A group none of whose nodes has 1200 millicpu free (FREE_EGRESS_NEED_MCPU; a run pod requests 1.1 CPU) is skipped while another group fits; the free CPU
# (the run pods that fit on its nodes, minus the starts already assigned to the group in this round) comes from free_egress_fit (node allocatable minus pod requests, read-only access to nodes and pods) and an unknown capacity counts as fitting.
# Equal weighted load (idle groups): the group with more nodes first, not the lowest address: a one-node group shares its few CPU with CI runners and a
# pod pinned to it can wait minutes for CPU (a hostname pin cannot trigger a new node).
# Args: llm-block Lease list JSON, run-note Lease list JSON, PipelineRun JSONL, routes assigned this dispatch round.
free_egress_select() {
  local leases="$1" notes="$2" runs="$3" added="$4" now="${5:-$(date +%s)}"
  # Free CPU per hostname (free_egress_fit), read from FREE_EGRESS_FIT_FILE when it exists; without it every group counts as fitting
  local fit='{}'
  [ ! -s "${FREE_EGRESS_FIT_FILE:-/tmp/egress-fit.json}" ] || fit="$(jq -c . "${FREE_EGRESS_FIT_FILE:-/tmp/egress-fit.json}" 2>/dev/null)" || fit='{}'
  [ -n "$fit" ] || fit='{}'
  # FREE_EGRESS_REQUIRE_FIT=1 (the dispatcher): without any reading of the nodes (the last good one is kept in the file) no group is chosen, the run starts unpinned
  [ "$fit" != '{}' ] || [ "${FREE_EGRESS_REQUIRE_FIT:-}" != 1 ] || { echo "no node capacity reading, Free egress pinning skipped" >&2; return 1; }
  jq -cn --slurpfile config "${FREE_EGRESS_ROUTES_FILE:-/egress/routes.json}" --slurpfile leases "$leases" \
    --slurpfile notes "$notes" --slurpfile runs "$runs" --argjson added "$added" --argjson now "$now" \
    --argjson fit "$fit" --argjson need "${FREE_EGRESS_NEED_MCPU:-1200}" --argjson reserve "${FREE_EGRESS_RESERVE_MCPU:-350}" '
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
           fits: (($fit | length) == 0 or ([$g.matchExpressions[]? | select(.key == "kubernetes.io/hostname" and .operator == "In") | .values[]] as $h
              | [$g.matchExpressions[]? | select(.key == "pool" and .operator == "In") | .values[]] as $pl
              | if ($h | length) > 0 then ([$h[] | ((($fit[.] // 0) - $reserve) / $need | floor | if . < 0 then 0 else . end)] | add) > ($added[$g.ip] // 0)
                elif ($pl | length) > 0 then ((([$pl[] | ($fit["pool:" + .] // 0)] | add) - $reserve) / $need | floor) > ($added[$g.ip] // 0)
                else true end)),
           # alive: some node of the group is Ready and schedulable (a group that is only FULL can wait, one without a live node never gets a pod);
           # an unknown reading (no fit) leaves every group alive
           alive: (($fit | length) == 0 or ([$g.matchExpressions[]? | select(.key == "kubernetes.io/hostname" and .operator == "In") | .values[]] as $h
              | [$g.matchExpressions[]? | select(.key == "pool" and .operator == "In") | .values[]] as $pl
              | if ($h | length) > 0 then any($h[]; $fit[.] != null)
                elif ($pl | length) > 0 then any($pl[]; $fit["pool:" + .] != null)
                else true end)),
           blocked: ($until > $now), load: ($active + ($added[$g.ip] // 0)), priority: ($g.priority // 0)} ]
    | if length == 0 then error("no configured OpenCode Free egress groups") else
        . as $all
        | [ .[] | select(.blocked | not) ]
        | if length == 0 then error("all OpenCode Free egress groups are quota-blocked") else
          [ .[] | select(.alive) ]
          | if length == 0 then error("no OpenCode Free egress group has a live node") else
            # A group without a node that has the CPU for a run pod is skipped; when none has it (or the capacity is unknown) the choice is as before
            (if any(.[]; .fits) then [ .[] | select(.fits) ] else . end)
            | sort_by([((.load + .priority) / .nodes), .load, (0 - .nodes), .until, .ip]) | .[0]
            | {ip, matchExpressions,
               table: [$all[] | {ip, load, nodes, priority, fits, alive, blocked, until}]}
          end
          end
      end'
}
