#!/usr/bin/env bash
set -uo pipefail
findings="$1"; repo="$2"; radius="${REVIEW_CITE_RADIUS:-3}"
norm() { tr '\t\r' '  ' | sed -E 's/ +/ /g; s/^ //; s/ $//'; }
jq -c '.findings[]' "$findings" | while IFS= read -r f; do
  path="$(jq -r '.path // ""' <<<"$f")"; line="$(jq -r '.line // 0' <<<"$f")"
  quote="$(jq -r '.quote // "" | tostring' <<<"$f" | grep -v '^[[:space:]]*$' | head -n 1 | norm)"
  found=""
  case "$path" in
    ""|/*|*..*) ;;
    *) if [ "${#quote}" -ge 4 ] && [ -f "$repo/$path" ] && [ ! -L "$repo/$path" ]; then
         # Nearest line holding the quote (also without a leading "+" copied from the diff)
         found="$(Q="$quote" L="$line" R="$radius" awk '
           BEGIN { q = ENVIRON["Q"]; q2 = q; sub(/^\+ ?/, "", q2); if (length(q2) < 4) q2 = q; l = ENVIRON["L"] + 0; r = ENVIRON["R"] + 0 }
           NR > l + r { exit }
           NR >= l - r { s = $0; gsub(/[\t\r]/, " ", s); gsub(/ +/, " ", s); sub(/^ /, "", s); sub(/ $/, "", s)
             if (index(s, q) || index(s, q2)) hit[NR] = 1 }
           END { for (d = 0; d <= r; d++) { if ((l - d) in hit) { print l - d; exit } if ((l + d) in hit) { print l + d; exit } } }' "$repo/$path")"
       fi ;;
  esac
  if [ -n "$found" ]; then
    jq -c --argjson l "$found" --arg q "$quote" '.line = $l | .quote = $q | .verified = true' <<<"$f"
  else
    jq -c --arg q "$quote" '.quote = $q | .verified = false
      | .body = "_Unverified: the quoted code was not found at `\(.path):\(.line)`"
          + (if .severity == "blocker" then ", so this blocker counts as major" else "" end) + "._ " + .body
      | if .severity == "blocker" then .severity = "major" else . end' <<<"$f"
  fi
done | jq -s --slurpfile orig "$findings" '$orig[0] + {findings: .}'
