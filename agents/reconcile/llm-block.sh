#!/usr/bin/env bash
# The one writer of Lease llm-block-<engine> (a used-up usage limit). Two controllers write it, both under the
# run-dispatcher account: the dispatcher (OpenCode Go usage endpoint, #80) and reconcile (limits that agents report in
# their run note). Agents only read it (llm-slot.sh llm_block_until). One format:
#   label ai-factory/llm-block = <engine>; annotations ai-factory/until (ISO, UTC, whole seconds), ai-factory/reason,
#   ai-factory/set-by.
# A block is never shortened: only a later until is written (create, or update at the read resourceVersion; on a
# conflict it is read again and the later until still wins). It ends by itself when until passes.
# Needs api METHOD PATH OUTFILE [curl args] (prints the HTTP code) and NAMESPACE.
LB_DIR="${LB_DIR:-/tmp/llm-block}"
mkdir -p "$LB_DIR"

# llm_block_write ENGINE UNTIL_EPOCH REASON SET_BY: 0 when written, 3 when the block already reaches as far (nothing
# written), 1 on an error
llm_block_write() {
  local engine="$1" until="$2" reason="$3" by="$4" name="llm-block-$1" path code cur iso try
  path="/apis/coordination.k8s.io/v1/namespaces/${NAMESPACE}/leases"
  iso="$(date -u -d "@${until}" +%FT%TZ)"
  for try in 1 2 3; do
    code="$(api GET "${path}/${name}" "$LB_DIR/lease.json")"
    case "$code" in
      404)
        jq -cn --arg n "$name" --arg e "$engine" --arg u "$iso" --arg r "$reason" --arg b "$by" \
          '{apiVersion: "coordination.k8s.io/v1", kind: "Lease", spec: {}, metadata: {name: $n, labels: {"ai-factory/llm-block": $e},
            annotations: {"ai-factory/until": $u, "ai-factory/reason": $r, "ai-factory/set-by": $b}}}' > "$LB_DIR/new.json"
        code="$(api POST "$path" "$LB_DIR/out.json" -H 'Content-Type: application/json' --data @"$LB_DIR/new.json")" ;;
      200)
        cur="$(jq -r '.metadata.annotations["ai-factory/until"] // "" | fromdateiso8601? // 0' "$LB_DIR/lease.json" 2>/dev/null || echo 0)"
        [ "$until" -gt "${cur:-0}" ] || return 3
        jq -c --arg e "$engine" --arg u "$iso" --arg r "$reason" --arg b "$by" \
          '.metadata.labels["ai-factory/llm-block"] = $e
           | .metadata.annotations += {"ai-factory/until": $u, "ai-factory/reason": $r, "ai-factory/set-by": $b}' \
          "$LB_DIR/lease.json" > "$LB_DIR/new.json"
        code="$(api PUT "${path}/${name}" "$LB_DIR/out.json" -H 'Content-Type: application/json' --data @"$LB_DIR/new.json")" ;;
      *) echo "could not read ${name} (HTTP ${code})" >&2; return 1 ;;
    esac
    case "$code" in
      200|201) return 0 ;;
      409) continue ;;
      *) echo "could not write ${name} (HTTP ${code})" >&2; return 1 ;;
    esac
  done
  echo "could not write ${name}: changed by someone else three times" >&2; return 1
}
