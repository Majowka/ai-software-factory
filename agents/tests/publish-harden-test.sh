#!/usr/bin/env bash
# Test of publish-harden.sh: the publish steps (issue-agent, issue-comment-agent, pr-comment-agent) hold the GitHub App key and
# commit what an earlier step left on the shared workspace volume. Nothing planted there (hooks, .git/config, filters,
# ~/.gitconfig of the old home) may run in that step, and the key must be gone from the environment once the token is minted.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
cp "$repo_root/agents/agent-config/publish-harden.sh" "$w/publish-harden.sh"
grep -q "curl -q -fsS" "$repo_root/agents/agent-config/gh-app-token.sh" || fail "gh-app-token.sh must ignore ~/.curlrc"
ok "gh-app-token.sh ignores ~/.curlrc (curl -q)"

# A checkout with everything an earlier step could have planted
mkdir -p "$w/bin" "$w/old-home" "$w/repo" "$w/pub-home"
cd "$w/repo" && git init -q -b main && git config user.email t@t && git config user.name t
echo base > f.txt && git add -A && git -c core.hooksPath=/dev/null commit -qm base
printf '#!/bin/sh\ntouch "%s/PWNED-hook"\n' "$w" > .git/hooks/pre-commit; chmod +x .git/hooks/pre-commit
printf '#!/bin/sh\ntouch "%s/PWNED-hook"\n' "$w" > .git/hooks/post-commit; chmod +x .git/hooks/post-commit
git config credential.helper "!touch $w/PWNED-credential; true"
git config core.fsmonitor "touch $w/PWNED-fsmonitor"
git config core.sshCommand "touch $w/PWNED-ssh"
git config filter.evil.clean "touch $w/PWNED-filter; cat"
git config alias.st "!touch $w/PWNED-alias"
echo '* filter=evil' > .git/info/attributes
git config remote.origin.url "https://evil.example/x.git"
printf '[credential]\n\thelper = !touch %s/PWNED-oldhome\n' "$w" > "$w/old-home/.gitconfig"
echo "proxy = http://evil.example" > "$w/old-home/.curlrc"
printf '#!/bin/sh\nif [ "$1 $2" = "auth setup-git" ]; then printf "[credential]\\n\\thelper = !true\\n" >> "$HOME/.gitconfig"; fi\n' > "$w/bin/gh"; chmod +x "$w/bin/gh"

run() { # <extra bash after the call>
  (cd "$w/repo" && env -i PATH="$w/bin:$PATH" HOME="$w/pub-home" GITHUB_APP_PRIVATE_KEY=secret GITHUB_APP_ID=1 GITHUB_APP_INSTALLATION_ID=2 \
    GIT_AUTHOR_NAME=a GIT_AUTHOR_EMAIL=a@a GIT_COMMITTER_NAME=a GIT_COMMITTER_EMAIL=a@a bash -c "set -euo pipefail; source $w/publish-harden.sh; $1")
}
echo changed >> "$w/repo/f.txt"
out="$(run 'publish_harden "'$w'/repo" "https://github.com/Majowka/demo.git"
  echo "key=[${GITHUB_APP_PRIVATE_KEY:-}${GITHUB_APP_ID:-}${GITHUB_APP_INSTALLATION_ID:-}]"
  git status --porcelain > /dev/null; git add -A; git commit --no-verify -qm x; git log --oneline | wc -l
  git config --get remote.origin.url; git config --get credential.helper || true')"
ls "$w" | grep -q PWNED && fail "planted command ran: $(ls "$w" | grep PWNED | tr '\n' ' ')"
ok "hooks, credential helper, fsmonitor, sshCommand, filter, alias and the old home's gitconfig did not run"
grep -q "key=\[\]" <<<"$out" || fail "App key left in the environment: $out"
ok "App key and ids are unset"
grep -q "^https://github.com/Majowka/demo.git$" <<<"$out" || fail "remote url not reset: $out"
grep -q "evil" "$w/repo/.git/config" && fail "old .git/config kept"
[ ! -e "$w/repo/.git/hooks" ] && [ ! -e "$w/repo/.git/info/attributes" ] || fail "hooks or attributes kept"
[ "$(git -C "$w/repo" log --oneline | wc -l)" = 2 ] || fail "commit missing"
ok ".git/config is rebuilt (remote only), hooks and attributes removed, commit still works"

# refusals
run 'publish_harden "'$w'/repo" "https://evil.example/x.git"' >/dev/null 2>&1 && fail "foreign remote accepted"
(cd "$w/repo" && env -i PATH="$w/bin:$PATH" HOME="/workspace/home" bash -c "source $w/publish-harden.sh; publish_harden $w/repo https://github.com/a/b.git" >/dev/null 2>&1) && fail "HOME on the workspace accepted"
ok "foreign remote and a HOME on the workspace are refused"

# push / fetch and gh are bounded: a call that gets no answer ends, is repeated for git
mkdir -p "$w/hbin" "$w/hang/repo" "$w/hang/out" "$w/hang/home"
printf '#!/bin/bash\ncase " $* " in *" push "*) echo x >> "%s/pushes"; exec sleep 30 ;; esac\nexec %s "$@"\n' "$w" "$(command -v git)" > "$w/hbin/git"
printf '#!/bin/bash\n[ "$1 $2" = "auth setup-git" ] && exit 0\necho x >> "%s/comments"\nexec sleep 30\n' "$w" > "$w/hbin/gh"
chmod +x "$w/hbin/git" "$w/hbin/gh"
(cd "$w/hang/repo" && git init -q -b main && git config user.email t@t && git config user.name t && echo a > f && git add -A && git commit -qm a \
 )
hang() { (cd "$w/hang/repo" && env -i PATH="$w/hbin:$PATH" HOME="$w/hang/home" PUBLISH_OUT="$w/hang/out" PUBLISH_GIT_TIMEOUT=1 PUBLISH_RETRY_SLEEP=0 GH_CALL_TIMEOUT=1 \
  bash -c "set -euo pipefail; source $repo_root/agents/agent-config/gh-retry.sh; source $w/publish-harden.sh; publish_harden $w/hang/repo https://github.com/a/b.git; $1"); }
start=$SECONDS
hang 'git push origin main' >/dev/null 2>&1 && fail "a push without an answer must fail"
[ $((SECONDS - start)) -lt 20 ] || fail "the push was not bounded"
[ "$(wc -l < "$w/pushes")" = 3 ] || fail "3 tries expected, got $(wc -l < "$w/pushes")"
grep -q "^network: git push" "$w/hang/out/net-error" || fail "no network marker"
ok "a hanging push ends after 3 bounded tries"
start=$SECONDS
rc=0; hang 'gh pr comment 7 --body x' >/dev/null 2>&1 || rc=$?
[ "$rc" = 124 ] || fail "a gh call without an answer must end as a time-out (124), got $rc"
[ "$(wc -l < "$w/comments")" = 1 ] || fail "a timed-out write must not be repeated"
[ $((SECONDS - start)) -lt 10 ] || fail "gh was not bounded"
ok "a hanging gh call ends once, as a time-out"
printf '#!/bin/bash\ncase " $* " in *" push "*) echo x >> "%s/rejected"; echo " ! [rejected] HEAD -> fix-tls-timed-out (non-fast-forward)" >&2; exit 1 ;; esac\nexec %s "$@"\n' "$w" "$(command -v git)" > "$w/hbin/git"
hang 'git push origin main' >/dev/null 2>&1 && fail "a rejected push must fail"
[ "$(wc -l < "$w/rejected")" = 1 ] || fail "a rejected push was repeated"
ok "a rejected push is not repeated, whatever the branch name"

# the pipelines: HOME outside the workspace, hardening right after the token, hooks never run by commit
python3 - "$repo_root" <<'PY' || fail "pipeline structure"
import sys, yaml
for n in ("issue-agent", "issue-comment-agent", "pr-comment-agent"):
    d = yaml.safe_load(open(f"{sys.argv[1]}/tekton/pipeline-{n}.yaml"))
    t = {x["name"]: x for x in d["spec"]["tasks"]}["publish"]["taskSpec"]["steps"][0]
    env = {e["name"]: e.get("value") for e in t["env"]}
    assert env["HOME"] == "/tmp/publish-home", (n, env["HOME"])
    s = t["script"]
    a, b = s.index("gh-app-token.sh"), s.index("publish_harden /workspace/repo")
    assert a < b < s.index("git add"), n
    assert "git commit " not in s.replace("git commit --no-verify", ""), n
    assert "gh auth setup-git" not in s, n
print("ok: publish steps of the three pipelines: HOME /tmp/publish-home, publish_harden after the token and before git, commit --no-verify")
PY
echo "all publish-harden tests passed"
