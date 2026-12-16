#!/usr/bin/env bash
# Test of the standing agents' skeleton (agents/standing): the switch (a typo means off), the key, the config of repos and
# the heartbeat Lease (created when missing, patched when present), with a stubbed curl. Needs jq.
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
w="$(mktemp -d)"; [ -n "${KEEP_TMP:-}" ] && echo "work dir: $w" >&2 || trap 'rm -rf "$w"' EXIT
fail=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2', want '$3'"; fi; }

export STANDING_MODE_DIR="$w/mode" STANDING_CONFIG_DIR="$w/cfg" SA_DIR="$w/sa" NAMESPACE=ai-factory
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
out="" method="" data="" url=""
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift ;; -X) method="$2"; shift ;; --data) data="$2"; shift ;; http*) url="$1" ;; esac; shift; done
case "$url" in */installation/repositories*) echo "GITHUB ${url##*/}" >> "$STUB_LOG"; printf '{"total_count": %s}' "${STUB_SEEN:-1}"; exit 0 ;; esac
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
: > "$STUB_LOG"; STUB_PATCH=200 standing_heartbeat flaky 1 3 observe 'bad key=1' 'x=notnumber' 'candidate_runs=7'
eq "patch only when the Lease exists" "$(cut -d' ' -f1 "$STUB_LOG" | tr '\n' ' ')" "PATCH "
patch="$(cut -d' ' -f2- "$STUB_LOG")"
eq "failed pass does not renew last-ok" "$(jq -r '.metadata.annotations["ai-factory/last-ok"] // "none"' <<<"$patch")" none
eq "bad extra annotations dropped" "$(jq -r '.metadata.annotations | keys | length' <<<"$patch")" 4
eq "underscore counters become hyphens" "$(jq -r '.metadata.annotations["ai-factory/candidate-runs"]' <<<"$patch")" 7

# the detector script: off writes the heartbeat only; observe needs a repo_id, mints a narrowed token (refuses a wider one)
# and runs the scanner
export STANDING_LIB="$repo_root/agents/standing/standing-lib.sh"
printf 'import os\nprint("ran scan mode=%%s token=%%s" %% (os.environ["STANDING_MODE"], os.environ["GH_TOKEN"]))\nprint("STAT events=4 findings=1")\n' > "$w/scan.sh"
printf '#!/usr/bin/env bash\necho "ids=$GH_APP_TOKEN_REPOSITORY_IDS perms=$GH_APP_TOKEN_PERMISSIONS" >> "$STUB_LOG"; echo tok123\n' > "$w/token.sh"
export FLAKY_SCAN="$w/scan.sh" GH_TOKEN_SCRIPT="$w/token.sh"
chmod +x "$w/scan.sh" "$w/token.sh"
script() { bash "$repo_root/agents/standing/standing-flaky.sh" 2>&1; }
echo '{"repos": {"o/r": {"repo_id": 42}}}' > "$w/cfg/flaky.json"
printf off > "$w/mode/flaky"; : > "$STUB_LOG"
out="$(script)"; rc=$?
case "$out" in *"switch is off"*) ok "off: nothing to do" ;; *) bad "off: $out" ;; esac
grep -q 'ids=' "$STUB_LOG" && bad "off minted a token" || ok "off: no token"
printf observe > "$w/mode/flaky"; : > "$STUB_LOG"
out="$(script)"
case "$out" in *"STAT events=4"*) ok "the STAT summary line is in the log" ;; *) bad "no STAT line: $out" ;; esac
case "$out" in *"ran scan mode=observe token=tok123"*) ok "observe: runs the scanner with the narrowed token" ;; *) bad "observe: $out" ;; esac
grep -q 'ids=42 perms=actions=read,issues=write,metadata=read' "$STUB_LOG" && ok "token narrowed to the repo id and three permissions" || bad "token request"
grep -q '"ai-factory/events":"4"' <<<"$(grep '^PATCH\|^POST' "$STUB_LOG")" && ok "STAT counters go to the heartbeat" || bad "STAT counters missing"
grep -q 'ai-factory/last-ok' <<<"$(grep '^PATCH\|^POST' "$STUB_LOG")" && ok "last-ok renewed on success" || bad "no last-ok"
: > "$STUB_LOG"; out="$(STUB_SEEN=7 script)"
case "$out" in *"not narrowed, refusing to run"*) ok "a wider token is refused" ;; *) bad "wider token: $out" ;; esac
grep -q 'ai-factory/last-ok' "$STUB_LOG" && bad "last-ok renewed after a refused token" || ok "no last-ok after a refusal"
echo '{"repos": {"o/r": {}}}' > "$w/cfg/flaky.json"; : > "$STUB_LOG"
out="$(script)"
case "$out" in *"needs a repo_id"*) ok "missing repo_id is refused" ;; *) bad "repo_id: $out" ;; esac

# manifests: the detector's role has Lease rights only; the CronJob's only Secret is the App's (env), no secret volume;
# lease-guard admits standing-heartbeat-flaky only for standing-detector (#333)
python3 - "$repo_root" <<'EOP' && ok "manifests" || bad "manifests"
import sys, yaml
r = sys.argv[1]
role = yaml.safe_load(open(f"{r}/tekton/role-standing-detector.yaml"))
res = {x for rule in role["rules"] for x in rule["resources"]}
assert res == {"leases"}, res
cj = yaml.safe_load(open(f"{r}/tekton/cronjob-standing-flaky.yaml"))
c = cj["spec"]["jobTemplate"]["spec"]["template"]["spec"]
assert not any("secret" in v for v in c["volumes"]), "secret volume"
assert {e["valueFrom"]["secretKeyRef"]["name"] for e in c["containers"][0]["env"] if "valueFrom" in e and "secretKeyRef" in e["valueFrom"]} == {"github-app"}, "secret env"
cfg = yaml.safe_load(open(f"{r}/agents/standing/standing-config.yaml"))["data"]["flaky.json"]
import json; assert all("repo_id" in v for v in json.loads(cfg)["repos"].values()), "repo_id"
lg = open(f"{r}/tekton/lease-guard/validatingadmissionpolicy.yaml").read()
assert "standing-heartbeat-flaky" in lg and ":standing-detector" in lg, "lease-guard standing"
EOP
[ "$fail" = 0 ] && echo "all ok" || { echo "FAILED"; exit 1; }
