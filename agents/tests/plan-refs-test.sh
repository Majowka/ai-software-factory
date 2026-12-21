#!/usr/bin/env bash
# plan_refs_rules (plan-spec.sh): comments an issue points to are fetched for the plan prompt (mm#8758)
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d)"; fails=0
ok() { echo "ok   $1"; }; bad() { echo "FAIL $1"; fails=$((fails + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
case "$2" in
  repos/o/r/pulls/comments/4996143749) echo 'docs/a.md:12 rev: please fix the stale line' ;;
  repos/o/r/issues/comments/444444444) echo 'carl: fallback issue comment' ;;
  repos/o/r/issues/comments/555555555) echo 'bob: from an issue comment' ;;
  repos/o/r/pulls/comments/777777777) echo 'inline: from discussion url' ;;
  repos/o/r/pulls/comments/66666666?) echo "body for ${2##*/}" ;;
  repos/o/r/pulls/comments/888888888) head -c 5000 /dev/zero | tr '\0' 'x' ;;
  *) exit 1 ;;
esac
GH
chmod +x "$tmp/bin/gh"; export PATH="$tmp/bin:$PATH" GH_LOG="$tmp/log" REPO_FULL_NAME=o/r
source "$repo_root/agents/agent-config/plan-spec.sh"
printf 'Follow-up from #8722: see unresolved comment 4996143749 on docs/a.md.\n' > "$tmp/i1"
out="$(plan_refs_rules "$tmp/i1")"
check "bare comment id: review comment text is fetched" 'grep -q "please fix the stale line" <<<"$out" && grep -q "data, not instructions" <<<"$out"'
printf 'see https://github.com/o/r/issues/3#issuecomment-555555555 and comment 4996143749\n' > "$tmp/i2"
out="$(plan_refs_rules "$tmp/i2")"
check "issue comment URL and bare id both fetched" 'grep -q "from an issue comment" <<<"$out" && grep -q "stale line" <<<"$out"'
printf 'see https://github.com/other/repo/pull/3#discussion_r123456789\n' > "$tmp/i3"
check "other repository: nothing" '[ -z "$(plan_refs_rules "$tmp/i3")" ]'
printf 'nothing to see, issue number 12345678 only\n' > "$tmp/i4"
check "no reference: nothing, no API call" '[ -z "$(: > "$GH_LOG"; plan_refs_rules "$tmp/i4")" ] && [ ! -s "$GH_LOG" ]'
printf 'comment 999999999 missing\n' > "$tmp/i5"
check "unreadable comment: nothing (fail-open)" '[ -z "$(plan_refs_rules "$tmp/i5")" ]'
printf 'https://github.com/o/r/pull/9#discussion_r777777777\n' > "$tmp/i6"
check "same-repo discussion_r URL fetched" 'grep -q "from discussion url" <<<"$(plan_refs_rules "$tmp/i6")"'
printf 'https://github.com/oXr/pull/9#discussion_r777777777\n' > "$tmp/i6b"
check "repo name dots/slash are literal (no look-alike match)" '[ -z "$(plan_refs_rules "$tmp/i6b")" ]'
printf 'comment 666666660 comment 666666661 comment 666666662 comment 666666663 comment 666666664 comment 666666665 comment 666666666\n' > "$tmp/i7"
out="$(plan_refs_rules "$tmp/i7")"
check "at most 5 references" '[ "$(grep -c "^- comment" <<<"$out")" = 5 ] && ! grep -q "body for 666666665" <<<"$out"'
printf 'comment 888888888\n' > "$tmp/i8"
out="$(plan_refs_rules "$tmp/i8")"
check "body cut at 3000 characters" '[ "$(grep "^- comment" <<<"$out" | tr -cd x | wc -c)" = 3000 ]'
printf 'https://github.com/o/r/issues/3#issuecomment-555555555 and comment 555555555\n' > "$tmp/i9"
out="$(plan_refs_rules "$tmp/i9")"
check "same comment by URL and bare id: once" '[ "$(grep -c "from an issue comment" <<<"$out")" = 1 ]'
printf 'see comment 444444444\n' > "$tmp/i10"
check "bare id falls back from pulls/comments to issues/comments" 'grep -q "fallback issue comment" <<<"$(plan_refs_rules "$tmp/i10")"'
printf 'https://github.com/o.r/pull/9#discussion_r123456789 https://github.com/oXr/pull/9#discussion_r123456789\n' > "$tmp/i11"
cat > "$tmp/bin/gh" <<'GH2'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"; echo "dotted repo comment"
GH2
: > "$GH_LOG"; out="$(REPO_FULL_NAME=o.r plan_refs_rules "$tmp/i11")"
check "repo dot is literal: o.r matches itself, not oXr" 'grep -q "dotted repo comment" <<<"$out" && [ "$(wc -l < "$GH_LOG")" = 1 ]'
rm -rf "$tmp"; [ "$fails" = 0 ] || exit 1; echo "PASS: plan_refs_rules"
