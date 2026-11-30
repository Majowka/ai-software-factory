#!/usr/bin/env bash
# Test of the standing agents' skeleton (agents/standing): the switch (a typo means off), the key, the config of repos and
# the heartbeat Lease (created when missing, patched when present), with a stubbed curl. Needs jq.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; [ -n "${KEEP_TMP:-}" ] && echo "work dir: $w" >&2 || trap 'rm -rf "$w"' EXIT
fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2', want '$3'"; fi; }

export STANDING_MODE_DIR="$w/mode" STANDING_CONFIG_DIR="$w/cfg" SA_DIR="$w/sa" NAMESPACE=agents
mkdir -p "$w/mode" "$w/cfg" "$w/sa" "$w/bin"
echo token > "$w/sa/token"; : > "$w/sa/ca.crt"
source "$repo_root/agents/standing/standing-lib.sh"

# switch: only known values, everything else is off
eq "no file is off" "$(standing_mode flaky)" off
for v in observe issue triage run; do echo "$v" > "$w/mode/flaky"; eq "mode $v" "$(standing_mode flaky)" "$v"; done
printf 'observe\n' > "$w/mode/flaky"; eq "trailing newline" "$(standing_mode flaky)" observe
for v in enforce OBSERVE yes ""; do printf '%s' "$v" > "$w/mode/flaky"; eq "typo '$v' is off" "$(standing_mode flaky)" off; done
eq "rank off" "$(standing_mode_rank off)" 0
eq "rank issue" "$(standing_mode_rank issue)" 2

# key: stable, 16 hex, differs per input
k1="$(standing_key flaky o/r 'wf|job|test')"; k2="$(standing_key flaky o/r 'wf|job|test')"; k3="$(standing_key flaky o/r 'wf|job|other')"
eq "key is stable" "$k1" "$k2"
[ "$k1" != "$k3" ] && ok "key differs" || bad "key does not differ"
[[ "$k1" =~ ^[0-9a-f]{16}$ ]] && ok "key is 16 hex" || bad "key format: $k1"

# config: missing / invalid -> {} and no repos; repo names are validated
eq "no config" "$(standing_config flaky)" '{}'
echo 'not json' > "$w/cfg/flaky.json"; eq "invalid config" "$(standing_config flaky)" '{}'
echo '{"repos": {"o/r": {}, "bad name/x": {}, "../etc": {}, "a/b": {}}}' > "$w/cfg/flaky.json"
eq "repos are validated" "$(standing_repos flaky | tr '\n' ' ')" "a/b o/r "

# heartbeat with a stubbed curl: PATCH answers 404 first, then the POST creates the Lease
cat > "$w/bin/curl" <<'EOS'
#!/usr/bin/env bash
out="" method="" data=""
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift ;; -X) method="$2"; shift ;; --data) data="$2"; shift ;; esac; shift; done
echo "$method $data" >> "$STUB_LOG"
code=200
if [ "$method" = PATCH ] && [ "${STUB_PATCH:-404}" = 404 ]; then code=404; fi
if [ "$method" = POST ]; then code=201; fi
echo '{}' > "$out"; printf '%s' "$code"
EOS
chmod +x "$w/bin/curl"; export PATH="$w/bin:$PATH" STUB_LOG="$w/calls.log"
: > "$STUB_LOG"
standing_heartbeat flaky 0 3 observe repos=2 && ok "heartbeat written (create path)" || bad "heartbeat failed"
eq "PATCH then POST" "$(cut -d' ' -f1 "$STUB_LOG" | tr '\n' ' ')" "PATCH POST "
post="$(grep '^POST' "$STUB_LOG" | cut -d' ' -f2-)"
eq "lease name" "$(jq -r .metadata.name <<<"$post")" standing-heartbeat-flaky
eq "last-ok set on success" "$(jq -r '.metadata.annotations["ai-factory/last-ok"] != null' <<<"$post")" true
eq "counter annotation" "$(jq -r '.metadata.annotations["ai-factory/repos"]' <<<"$post")" 2
eq "mode annotation" "$(jq -r '.metadata.annotations["ai-factory/mode"]' <<<"$post")" observe
: > "$STUB_LOG"; STUB_PATCH=200 standing_heartbeat flaky 1 3 observe 'bad key=1' 'x=notnumber'
eq "patch only when the Lease exists" "$(cut -d' ' -f1 "$STUB_LOG" | tr '\n' ' ')" "PATCH "
patch="$(cut -d' ' -f2- "$STUB_LOG")"
eq "failed pass does not renew last-ok" "$(jq -r '.metadata.annotations["ai-factory/last-ok"] // "none"' <<<"$patch")" none
eq "bad extra annotations dropped" "$(jq -r '.metadata.annotations | keys | length' <<<"$patch")" 3

# the detector script: off writes the heartbeat only, observe logs the repos
export STANDING_LIB="$repo_root/agents/standing/standing-lib.sh"
echo '{"repos": {"o/r": {}}}' > "$w/cfg/flaky.json"
printf off > "$w/mode/flaky"; : > "$STUB_LOG"
out="$(bash "$repo_root/agents/standing/standing-flaky.sh" 2>&1)"
case "$out" in *"switch is off"*) ok "off: nothing to do" ;; *) bad "off: $out" ;; esac
printf observe > "$w/mode/flaky"; : > "$STUB_LOG"
out="$(bash "$repo_root/agents/standing/standing-flaky.sh" 2>&1)"
case "$out" in *"observe: flaky: would scan o/r"*) ok "observe: logs the repo" ;; *) bad "observe: $out" ;; esac
grep -qE '^(POST|PATCH)' "$STUB_LOG" && ok "heartbeat written by the script" || bad "no heartbeat from the script"
[ "$(grep -vcE '^(PATCH|POST) ' "$STUB_LOG")" = 0 ] && ok "only Lease calls (no GitHub, no runs)" || bad "unexpected calls"

# manifests: the detector's role has no PipelineRun / Secret rights and the CronJob mounts no Secret
python3 - "$repo_root" <<'EOP' && ok "manifests: no run / secret rights, no secret env" || bad "manifests"
import sys, yaml
r = sys.argv[1]
role = yaml.safe_load(open(f"{r}/tekton/role-standing-detector.yaml"))
res = {x for rule in role["rules"] for x in rule["resources"]}
assert res == {"leases"}, res
cj = yaml.safe_load(open(f"{r}/tekton/cronjob-standing-flaky.yaml"))
c = cj["spec"]["jobTemplate"]["spec"]["template"]["spec"]
assert not any("secret" in v for v in c["volumes"]), "secret volume"
assert not any("valueFrom" in e and "secretKeyRef" in e["valueFrom"] for e in c["containers"][0]["env"]), "secret env"
EOP
[ "$fail" = 0 ] && echo "all ok" || { echo "FAILED"; exit 1; }
