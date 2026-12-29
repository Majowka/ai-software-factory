#!/usr/bin/env bash
# The one writer of Lease llm-block-<engine> (a used-up usage limit). Two controllers write it, both under the
# run-dispatcher account: the dispatcher (OpenCode Go usage endpoint, #80) and reconcile (limits that agents report in
# their run note). Agents only read it (llm-slot.sh llm_block_until). One format:
#   label ai-factory/llm-block = <engine>; annotations ai-factory/until (ISO, UTC, whole seconds), ai-factory/reason,
#   ai-factory/set-by.
# A block is never shortened by llm_block_write: only a later until is written (create, or update at the read resourceVersion; on a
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
            annotations: {"ai-factory/until": $u, "ai-factory/reason": $r, "ai-factory/set-by": $b, "ai-factory/set-at": (now | floor | tostring)}}}' > "$LB_DIR/new.json"
        code="$(api POST "$path" "$LB_DIR/out.json" -H 'Content-Type: application/json' --data @"$LB_DIR/new.json")" ;;
      200)
        cur="$(jq -r '.metadata.annotations["ai-factory/until"] // "" | fromdateiso8601? // 0' "$LB_DIR/lease.json" 2>/dev/null || echo 0)"
        [ "$until" -gt "${cur:-0}" ] || return 3
        jq -c --arg e "$engine" --arg u "$iso" --arg r "$reason" --arg b "$by" \
          '.metadata.labels["ai-factory/llm-block"] = $e
           | .metadata.annotations += {"ai-factory/until": $u, "ai-factory/reason": $r, "ai-factory/set-by": $b, "ai-factory/set-at": (now | floor | tostring)}' \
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

# llm_pace_write ENGINE SCORE: the pace score of an engine (engine_pace.py) for the agents, in Lease llm-block-pace-<engine> (annotations ai-factory/pace and
# ai-factory/pace-at = now). Not a block: no label ai-factory/llm-block and no until, so nobody that lists the blocks sees it. Written when the score moved by 0.1
# or more, when it went to or came back from 0 (always), or the last write is 10 min old (the readers treat 15 min as unknown, llm_pace_score). 0 written or unchanged, 1 on an error (fails open for the readers).
llm_pace_write() {
  local engine="$1" score="$2" name="llm-block-pace-$1" path code cur at try
  path="/apis/coordination.k8s.io/v1/namespaces/${NAMESPACE}/leases"
  for try in 1 2 3; do
    code="$(api GET "${path}/${name}" "$LB_DIR/lease.json")"
    case "$code" in
      404)
        jq -cn --arg n "$name" --arg s "$score" '{apiVersion: "coordination.k8s.io/v1", kind: "Lease", spec: {},
          metadata: {name: $n, annotations: {"ai-factory/pace": $s, "ai-factory/pace-at": (now | floor | tostring)}}}' > "$LB_DIR/new.json"
        code="$(api POST "$path" "$LB_DIR/out.json" -H 'Content-Type: application/json' --data @"$LB_DIR/new.json")" ;;
      200)
        cur="$(jq -r '.metadata.annotations["ai-factory/pace"] // ""' "$LB_DIR/lease.json" 2>/dev/null)"
        at="$(jq -r '.metadata.annotations["ai-factory/pace-at"] // "0"' "$LB_DIR/lease.json" 2>/dev/null)"
        if [[ "$cur" =~ ^[01](\.[0-9]+)?$ ]] && [[ "$at" =~ ^[0-9]+$ ]] && [ $(( $(date +%s) - at )) -lt 600 ] \
          && awk -v a="$cur" -v b="$score" 'BEGIN{d = a - b; if (d < 0) d = -d; z = ((a + 0 == 0) != (b + 0 == 0)); exit !(d < 0.1 && !z)}'; then return 0; fi
        jq -c --arg s "$score" '.metadata.annotations += {"ai-factory/pace": $s, "ai-factory/pace-at": (now | floor | tostring)}' "$LB_DIR/lease.json" > "$LB_DIR/new.json"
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

# llm_block_clear ENGINE REASON BY [AFTER_EPOCH [ONLY_SET_BY]]: lifts a block early, because the provider's own reading says the limit is back
# (Claude Max probe, OpenCode Go usage endpoint). The only writer that shortens a block: until becomes now. 0 when lifted, 3 when
# there is nothing to lift (no Lease, ended, written after AFTER_EPOCH: a newer report than the reading that lifts it, or
# not written by ONLY_SET_BY),
# 1 on an error (then the block is unchanged). The reports of that engine on the run notes (quota-<engine>) are removed first: they
# carry the old until and quota_tick would write the block again from them.
llm_block_clear() {
  local engine="$1" reason="$2" by="$3" after="${4:-}" only_by="${5:-}" name="llm-block-$1" path code cur set_at now
  path="/apis/coordination.k8s.io/v1/namespaces/${NAMESPACE}/leases"
  now="$(date +%s)"
  code="$(api GET "${path}/${name}" "$LB_DIR/lease.json")"
  case "$code" in 404) return 3 ;; 200) ;; *) echo "could not read ${name} (HTTP ${code})" >&2; return 1 ;; esac
  cur="$(jq -r '.metadata.annotations["ai-factory/until"] // "" | fromdateiso8601? // 0' "$LB_DIR/lease.json" 2>/dev/null || echo 0)"
  [ "${cur:-0}" -gt "$now" ] || return 3
  set_at="$(jq -r '.metadata.annotations["ai-factory/set-at"] // "0"' "$LB_DIR/lease.json" 2>/dev/null || echo 0)"
  [[ "$set_at" =~ ^[0-9]+$ ]] || set_at=0
  [ -z "$after" ] || [ "$set_at" -le "$after" ] || return 3
  [ -z "$only_by" ] || [ "$(jq -r '.metadata.annotations["ai-factory/set-by"] // ""' "$LB_DIR/lease.json" 2>/dev/null)" = "$only_by" ] || return 3
  # The reports of this engine on the run notes go FIRST: they carry the old until and quota_tick would write the block again from them
  # (with a new set-at, so the same reading could not lift it again). Any failure here leaves the block as it is; the next tick retries.
  code="$(api GET "${path}?labelSelector=ai-factory%2Frun-note%3Dtrue" "$LB_DIR/notes.json")"
  [ "$code" = 200 ] || { echo "could not list the run notes (HTTP ${code}): ${name} stays" >&2; return 1; }
  local n failed=0
  for n in $(jq -r --arg k "ai-factory/quota-${engine}" '.items[]? | select(.metadata.annotations[$k] != null) | .metadata.name' "$LB_DIR/notes.json" 2>/dev/null); do
    code="$(api PATCH "${path}/${n}" "$LB_DIR/out.json" -H 'Content-Type: application/merge-patch+json' \
      --data "$(jq -cn --arg k "ai-factory/quota-${engine}" '{metadata: {annotations: {($k): null}}}')")"
    case "$code" in 200|404) ;; *) echo "could not clear the report on ${n} (HTTP ${code}): ${name} stays" >&2; failed=1 ;; esac
  done
  [ "$failed" = 0 ] || return 1
  jq -c --arg u "$(date -u -d "@${now}" +%FT%TZ)" --arg r "$reason" --arg b "$by" --arg f "$(date -u -d "@${cur}" +%FT%TZ)" --arg n "$now" \
    '.metadata.annotations += {"ai-factory/until": $u, "ai-factory/reason": $r, "ai-factory/set-by": $b, "ai-factory/set-at": $n, "ai-factory/lifted-from": $f}' \
    "$LB_DIR/lease.json" > "$LB_DIR/new.json"
  code="$(api PUT "${path}/${name}" "$LB_DIR/out.json" -H 'Content-Type: application/json' --data @"$LB_DIR/new.json")"
  case "$code" in 200|201) ;; *) echo "could not lift ${name} (HTTP ${code})" >&2; return 1 ;; esac
  return 0
}
