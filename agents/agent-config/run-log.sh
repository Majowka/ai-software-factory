# Run log: one JSON object per finished PipelineRun, kept in an S3 bucket (Cloudflare R2) because run-pruner deletes
# the runs (and their logs and volumes) an hour after they finish. Sourced by run-pruner. Destination: RUN_LOG_URL,
# the bucket's S3 URL (https://<account>.r2.cloudflarestorage.com/<bucket>), with RUN_LOG_ACCESS_KEY_ID and
# RUN_LOG_SECRET_ACCESS_KEY (region RUN_LOG_REGION, `auto` on R2). One object per run, named by the UTC day it finished
# and its uid: runs/<yyyy>/<mm>/<dd>/<uid>.json, so writing a run again only overwrites it with the same content.
# Needs jq, curl and openssl.
#
# run_log_entry <pipelinerun.json> <taskruns.json> [pods.json]: prints the entry of one run. taskruns.json is the TaskRun list of
# the run; pods.json (optional) is the Pod list of the run: it gives every task its node (tasks.<name>.n) and the entry `node` (node of the first agent task, else of the first task that has one); the TaskRun of the finally task record-run carries the agents' side as its result `summary`.
# Fields: v, finished, run, uid, pipeline, repo, kind (issue|pr), number, mode, author, created, started, queued_s
# (waiting for the dispatcher), duration_s, total_s (created to completed = queue + run), result (succeeded|skipped|awaiting_go|failed|timeout|cancelled|unauthorized), reason, no_push (no_change|factory_config|fetch_failed|conflict|moved|push_failed: why pr-comment-agent pushed nothing, out/no-push-reason), no_change_class (why a run ended without a change, slug from out/no-change-class: ci-fix infra-rerun|infra-rerun-pending|infra-refreshed|infra-persistent|infra-rerun-failed|base-red-wait|env|code|unrelated, review-nothing, reply-only, agent-no-diff, publish-empty; without a written one derived from no_push / skip_reason: push-failed|push-moved|push-conflict|fetch-failed|factory-config|plan-no-changes|agent-no-diff), skip_reason (only for skipped: why nothing was done, slug [a-z0-9-]{1,40}, from the /workspace/skip file),
# tasks {name: {r: reason, s: seconds, p: seconds from TaskRun start to its first step running (schedule, image pull, init; P0 of the stateless run design)}}, workspace_mb (du of /workspace at record-run), agents [{task, engine, ran, rc, s, tok?, usd?, fallback?, bug?}], claude {tasks, s},
# tokens {i input, o output, r reasoning, cr cache read, cw cache write, t total, usd cost the engines report}, fallbacks, pr_url, pushed, verify_failed, gates ([[name, p pass|f fail|w repo problem|i infrastructure, seconds]] of the last verify attempt, from record-run), vt (seconds per stage of the verify step, "su=12,rs=3,b=300,rw=40": su setup, rs self-review start, b one build attempt, rw wait for the self-review, rg regression check, fr/fv/fb fix agent for regression test/review remarks/red build; from record-run), fail {cls (timeout|eviction|oom|ci|review-blocker|budget|conflict|hold|verify|limit|infra|other), gate (first red gate of the last verify attempt, [a-z0-9._-]{1,40})}, image (12 hex of the first step image digest), origin (where the run came from, e.g. standing:flaky: label ai-factory/origin or param origin of the PipelineRun, [a-z0-9:._-]{1,40}; absent = a person or a webhook), observe (mode observe: the verdict of the review that was only logged), factory_config (<status>@<12 hex of the default branch> of .factory/factory.yaml, from record-run), diff_gate ({mode: off|observe|enforce, reasons: [factory|protected|classB|count|gate], files: N, gates: [ids of the gates of factory.yaml that fired, [a-z0-9-]{1,40}, at most 10; absent = none]}, from record-run; closed values only, v stays 1: readers N and N-1 ignore a missing or unknown field), skills ({arm: on|off|shadow, learned: [names]}: the learned skills of the run, from record-run), initiator (maintainer|bot: who started the run, from record-run; absent = a writer N-1 or a run that did nothing), size (s|m|l of the task) and size_src (human|plan|triage; plan also when the size is the plan's own S/M/L or the plan gate's, with no @ai size), from record-run, plan_gate ({mode: off|observe|enforce, size: s|m|l|null, hold: bool}, the plan gate of the plan step, from record-run; hold = a size L plan, held in enforce, only logged in observe), truncated. result `awaiting_go`: the plan waits for @ai go (planning flow D2), no fail class. Empty fields are left out.
run_log_entry() {
  jq -c --slurpfile tr "$2" --slurpfile pods "${3:-/dev/null}" '
    def secs(a; b): if a != null and b != null then ((b | fromdateiso8601) - (a | fromdateiso8601)) else null end;
    def ptask: .metadata.labels["tekton.dev/pipelineTask"] // .metadata.name;
    # Stateless review (one pod, task `review`): its results count only when the step that writes them ended with 0.
    # Every step of a pod can write /tekton/results, so a result left by a pod that died is not to be trusted.
    def stepok(n): any(.status.steps[]?; .name == n and .terminated.exitCode == 0);
    ($tr[0].items // []) as $items
    | ([($pods[0].items // [])[]? | select((.spec.nodeName // "") | test("^[A-Za-z0-9][A-Za-z0-9.-]{0,62}$")) | {(.metadata.name): .spec.nodeName}] | add // {}) as $nodes
    | ([$items[] | {(ptask): ($nodes[.status.podName // ""] // null)} | select(.[] != null)] | add // {}) as $tnode
    | ([($items[] | select(ptask == "record-run")), ($items[] | select(ptask == "review" and stepok("record-summary")))
        | .status.results[]? | select(.name == "summary")
        | .value | (if type == "string" then (fromjson? // {}) else . end)] | first // {}) as $sum
    | ([.spec.params[]? | {(.name): (.value | if type == "string" then . else tojson end)}] | add // {}) as $p
    | (.status.conditions[0] // {}) as $c
    | ($sum.agents // []) as $agents
    # Why the cheap plan was kept or escalated (record-run, plan_esc) and the published independent review (result
    # review-result of the publish step, "<verdict> <blockers> <majors>"): closed sets and numbers only
    | (($sum.plan_esc // "") | if IN("kept", "no_plan", "questions", "no_json", "low_confidence", "size_l", "files") then . else null end) as $pesc
    | ([$items[] | select(ptask == "publish" or (ptask == "review" and stepok("publish"))) | .status.results[]? | select(.name == "review-result") | .value | strings
        | capture("^(?<v>approve|comment|request_changes) (?<b>[0-9]{1,3}) (?<m>[0-9]{1,3})(?: (?<r>[0-9]{1,3})/(?<t>[0-9]{1,3}))?\\s*$")?
        | {v, b: (.b | tonumber), m: (.m | tonumber)} + (if .r != null then {read: (.r | tonumber), parts: (.t | tonumber)} else {} end)] | first) as $rv
    | ([$items[] | select(ptask == "publish" or (ptask == "review" and stepok("publish"))) | .status.results[]? | select(.name == "observe")
        | .value | (if type == "string" then (fromjson? // null) else . end)] | map(select(. != null)) | first) as $observe
    | (($p.issue // $p["pr-number"]) as $n | if $n == null then null else ($n | tonumber? // $n) end) as $number
    # Cancelled on purpose (dispatcher, spec.status Cancelled*/Stopped*): never a failure class, whatever else the pods show
    | ($c.status != "True" and ((($c.reason // "") | test("Cancel|Stopped")) or ((.spec.status // "") | test("Cancel|Stopped")))) as $cancelled
    # A timeout of the finally section (record-run could not pull its image) ends the run as plain "Failed" with the
    # TaskRun cancelled "as the PipelineRun it belongs to has timed out": also a timeout, not "other"
    | (if ($c.reason // "") == "PipelineRunTimeout"
          or (($cancelled | not) and any($items[]?; ((.status.conditions[0] // {}) | (.status == "False") and (((.reason // "") + " " + (.message // "")) | test("has timed out|TaskRunTimeout"))))) then "timeout" else "" end) as $c_timeout
    | ([$items[] | select(ptask != "record-run") | .status.conditions[0] // {} | select(.status == "False")
        | ((.reason // "") + " " + (.message // ""))] | any(test("evict|low on resource|DiskPressure|NodeLost|NodeShutdown|preempt|Usage of EmptyDir|ephemeral local storage usage exceeds"; "i"))) as $evicted
    | ([$items[] | select(ptask != "record-run") | .status.steps[]? | select((.terminated.reason // "") == "OOMKilled")] | length > 0) as $oomk
    | ([$items[] | select(ptask != "record-run") | .status.conditions[0] // {} | select(.status == "False")
        | ((.reason // "") + " " + (.message // ""))] | any(test("CreateContainerConfigError|CreateContainerError|RunContainerError|PodCreationFailed|ExceededNodeResources|Failed to create pod|config error|failed to sync (secret|configmap) cache|ImagePull|ErrImage|pull image|couldn.t find key|configmap \"[^\"]*\" not found|secret \"[^\"]*\" not found"; "i"))) as $podstart
    | ([$items[] | select(ptask == "record-run") | .status.conditions[0] // {} | select(.status == "False")
        | ((.reason // "") + " " + (.message // ""))] | any(test("CreateContainerConfigError|CreateContainerError|RunContainerError|PodCreationFailed|ExceededNodeResources|Failed to create pod|config error|failed to sync (secret|configmap) cache|ImagePull|ErrImage|pull image|couldn.t find key|configmap \"[^\"]*\" not found|secret \"[^\"]*\" not found"; "i"))) as $rrstart
    # The prepare step (clone, gh, token) of a task failed before any agent ran: network or API fault of the node, not the agent
    | ((($sum.agents // []) | length) == 0 and ([$items[] | select(ptask != "record-run") | .status.steps[]? | select(.name == "step-prepare" or .name == "prepare") | select((.terminated.exitCode // 0) != 0)] | length > 0)) as $prepfail
    | ($sum.needs_human // "") as $nh
    | (if $c_timeout != "" then "timeout"
       elif $cancelled then ""
       # The authorize task refused the author (result unauthorized): a correct refusal, not a failure class (mm#9387, 2026-12-22)
       elif ([$items[] | select(ptask == "authorize") | .status.conditions[0].status] == ["False"]) and ($evicted or $oomk or $podstart | not) then ""
       elif $evicted then "eviction"
       elif ($sum.oom // false) or $oomk then "oom"
       # The pod never started its container (config of the node, image pull): infrastructure, not the agent (was "other", 2026-12-20)
       elif $podstart or ($sum.net // false) then "infra"
       elif $nh == "CI" or ($nh | startswith("CI: ")) then "ci"
       elif $nh == "bloker recenzji" then "review-blocker"
       elif $nh == "budżet" then "budget"
       elif $nh == "konflikt" then "conflict"
       # A plan that waits for a person (awaiting_go) is not a failure: no class, whatever needs_human says
       elif $nh != "" and (($sum.awaiting_go // false) | not) then "hold"
       elif $sum.verify_failed then "verify"
       elif any($agents[]?; (.transient // "") == "auth") and $c.status != "True" then "auth"
       elif any($agents[]?; ((.fallback // "") | test("limit")) or ((.transient // "") | IN("quota", "rate-limit")) or ((.rc // 0) == 75)) and $c.status != "True" then "limit"
       # Only the finally task record-run never started (secret cache timeout) and no earlier class applies: infrastructure too (mm 2026-12-21)
       elif $rrstart and $c.status == "False" then "infra"
       elif $prepfail and $c.status == "False" then "infra"
       elif $c.status == "False" then "other"
       else "" end) as $cls
    | (($sum.gate // "") | if test("^[a-z0-9][a-z0-9._-]{0,39}$") then . else "" end) as $gate
    | ([$items[] | select(ptask != "record-run" and ptask != "authorize") | .status.steps[]?.imageID // empty
        | select(test("sha256:[0-9a-f]{12}")) | capture("sha256:(?<d>[0-9a-f]{12})").d] | first) as $image
    | ((.metadata.labels["ai-factory/origin"] // $p.origin // "") | if test("^[a-z0-9][a-z0-9:._-]{0,39}$") then . else "" end) as $origin
    | (($sum.factory_config // "") | if test("^[a-z]{1,12}@[0-9a-f]{0,12}$") then . else null end) as $fc
    | ($sum.diff_gate | if type == "object" and (.mode | IN("off", "observe", "enforce"))
        then {mode, reasons: ([.reasons[]? | select(IN("factory", "protected", "classB", "count", "gate"))] | unique),
              files: (.files | if type == "number" and . >= 0 then floor else 0 end)}
             + (([.gates[]? | strings | select(test("^[a-z0-9][a-z0-9-]{0,39}$"))] | unique | .[0:10]) as $gg | if ($gg | length) > 0 then {gates: $gg} else {} end)
        else null end) as $dg
    | ($sum.skills | if type == "object" and (.arm | IN("on", "off", "shadow"))
        then {arm, learned: ([.learned[]? | strings | select(test("^[a-z0-9][a-z0-9-]{0,39}$"))] | .[0:6])} else null end) as $sk
    | (($sum.initiator // "") | if IN("maintainer", "bot") then . else null end) as $init
    | ($sum.plan_gate | if type == "object" and (.mode | IN("off", "observe", "enforce"))
        then {mode, size: (.size | if IN("s", "m", "l") then . else null end), hold: (.hold == true)} else null end) as $pg
    | ($sum.gates | if type == "array" then [.[]? | select(type == "array" and length == 3 and (.[0] | type == "string" and test("^[a-z0-9][a-z0-9._-]{0,39}$"))
        and (.[1] | IN("p", "f", "w", "i")) and (.[2] | type == "number" and . >= 0))][0:12] | if length == 0 then null else . end else null end) as $gates
    | (($sum.vt // "") | if type == "string" and length <= 150 and test("^[a-z0-9]{1,6}=[0-9]+(,[a-z0-9]{1,6}=[0-9]+)*$") then . else null end) as $vt
    | (($sum.tsize // "") | if test("^[sml]$") then . else null end) as $hsize
    | (($sum.tsize_src // "") | if test("^(human|plan|triage)$") then . else null end) as $hsrc
    | (($sum.plan_gate | if type == "object" then .size else null end // "") | if IN("s", "m", "l") then . else null end) as $gsize
    | (($sum.size | if type == "string" then ascii_downcase else "" end) | if IN("s", "m", "l") then . else null end) as $psize
    # size: @ai size or triage first (record-run tsize), then the size of the plan (plan.json) or of the plan gate
    | (if $hsize != null and $hsrc != null then {s: $hsize, src: $hsrc}
       elif $psize != null then {s: $psize, src: "plan"}
       elif $gsize != null then {s: $gsize, src: "plan"}
       else null end) as $sz
    | ([$agents[]?.task | select(type == "string")] | map(. as $t | $tnode[$t] // empty) | first // ([$tnode[]] | first)) as $node
    | {
        v: 1,
        finished: .status.completionTime,
        run: .metadata.name,
        uid: .metadata.uid,
        pipeline: (.spec.pipelineRef.name // .metadata.labels["tekton.dev/pipeline"]),
        repo: $p["repo-full-name"],
        kind: (if $p["pr-number"] != null then "pr" elif $p.issue != null then "issue" else null end),
        number: $number,
        mode: ($p.mode // $p["event-type"]),
        author: ($p["comment-author"] // $p["issue-author"]),
        created: .metadata.creationTimestamp,
        started: .status.startTime,
        queued_s: secs(.metadata.creationTimestamp; .status.startTime),
        duration_s: secs(.status.startTime; .status.completionTime),
        total_s: secs(.metadata.creationTimestamp; .status.completionTime),
        result: (
          if $c.status == "True" then (if $sum.awaiting_go then "awaiting_go" elif $sum.skipped then "skipped" else "succeeded" end)
          elif ($c.reason // "") == "PipelineRunTimeout" then "timeout"
          elif ($c.reason // "") | test("Cancel|Stopped") then "cancelled"
          # Cancelled on purpose (dispatcher: superseded by a newer review, spec.status CancelledRunFinally), then the finally record-run
          # ran out of time and the PipelineRun ended Failed: still cancelled, not failed/other (asf#761, 2026-12-21)
          elif (.spec.status // "") | test("Cancel|Stopped") then "cancelled"
          elif ([$items[] | select(ptask == "authorize") | .status.conditions[0].status] == ["False"]) and ($evicted or $oomk or $podstart | not) then "unauthorized"
          else "failed" end),
        reason: $c.reason,
        no_push: (if ($sum.no_push // "" | IN("no_change", "factory_config", "fetch_failed", "conflict", "moved", "push_failed")) then $sum.no_push else null end),
        no_change_class: (
          # The class the run wrote (out/no-change-class); a run that wrote none gets one from what the log knows (asf, 2026-12-30: only the
          # ci-fix paths wrote it, so most runs that ended without a change had none): why the push failed, or the plan that accepted nothing
          if ($sum.no_change_class // "" | test("^[a-z0-9][a-z0-9-]{0,39}$")) then $sum.no_change_class
          elif ($sum.pushed // "") != "" or ($sum.pr_url // "") != "" then null
          elif $sum.no_push == "push_failed" then "push-failed"
          elif $sum.no_push == "moved" then "push-moved"
          elif $sum.no_push == "conflict" then "push-conflict"
          elif $sum.no_push == "fetch_failed" then "fetch-failed"
          elif $sum.no_push == "factory_config" then "factory-config"
          elif $sum.skipped and ($sum.skip_reason // "") == "plan-no-changes" then "plan-no-changes"
          elif $sum.no_push == "no_change" and $c.status == "True" and ($sum.skipped | not) then "agent-no-diff"
          else null end),
        skip_reason: (if $sum.skipped then ($sum.skip_reason // "" | if test("^[a-z0-9][a-z0-9-]{0,39}$") then . else null end) else null end),
        tasks: ([$items[] | select(ptask != "record-run")
          | {(ptask): ({r: .status.conditions[0].reason, s: secs(.status.startTime; .status.completionTime),
              p: secs(.status.startTime; ((.status.steps // [])[0] | (.running.startedAt // .terminated.startedAt // null))),
              n: ($nodes[.status.podName // ""] // null)}
              | with_entries(select(.value != null)))}] | add),
        agents: (if $agents == [] then null else $agents end),
        claude: ([$agents[] | select(any(.ran[]?; startswith("claude")))]
          | if length == 0 then null else {tasks: length, s: (map(.s // 0) | add)} end),
        fallbacks: ([$agents[] | select(.fallback != null)] | if length == 0 then null else length end),
        tokens: $sum.tokens,
        tools: $sum.tools,
        pr_url: $sum.pr_url,
        pushed: $sum.pushed,
        workspace_mb: $sum.ws_mb,
        verify_failed: $sum.verify_failed,
        gates: $gates,
        vt: $vt,
        fail: (if $cls == "" then null else ({cls: $cls} + (if $gate != "" then {gate: $gate} else {} end)) end),
        image: $image,
        origin: (if $origin == "" then null else $origin end),
        observe: $observe,
        factory_config: $fc,
        diff_gate: $dg,
        plan_gate: $pg,
        plan_esc: $pesc,
        rv: $rv,
        skills: $sk,
        initiator: $init,
        size: $sz.s,
        size_src: $sz.src,
        node: $node,
        truncated: $sum.truncated
      }
    | with_entries(select(.value != null))' "$1"
}

# run_log_usage <entries file: one entry per line, or a JSON array> [repo [issue]]: tokens per task as a JSON array,
# biggest first. A task is an issue with its pull requests: the runs on the issue, the runs on the pull requests its
# runs opened (pr_url), the independent reviews and fix rounds among them. A pull request nobody knows an issue for
# is a task of its own (key repo#pr<number>). Fields: task, repo, number, runs, s (run time), tokens {i, o, r, cr,
# cw, t, usd}, by_pipeline {name: t}. Runs without tokens count as runs. Entries come from the R2 bucket (runs/...json).
run_log_usage() {
  jq -s --arg repo "${2:-}" --arg n "${3:-}" '
    (map(if type == "array" then .[] else . end)) as $e
    | ([$e[] | select(.kind == "issue" and .pr_url != null)
        | (.pr_url | capture("/pull/(?<p>[0-9]+)$")?) as $m | select($m != null)
        | {key: "\(.repo)#pr\($m.p)", value: "\(.repo)#\(.number)"}] | from_entries) as $pr_issue
    | [$e[] | . + {task: (if .kind == "issue" then "\(.repo)#\(.number)"
                          else ($pr_issue["\(.repo)#pr\(.number)"] // "\(.repo)#pr\(.number)") end)}]
    | group_by(.task)
    | map({task: .[0].task, repo: .[0].repo, number: (.[0].task | capture("#(?<n>(pr)?[0-9]+)$").n),
           runs: length, s: (map(.duration_s // 0) | add),
           tokens: ({i: (map(.tokens.i // 0) | add), o: (map(.tokens.o // 0) | add), r: (map(.tokens.r // 0) | add),
                     cr: (map(.tokens.cr // 0) | add), cw: (map(.tokens.cw // 0) | add), t: (map(.tokens.t // 0) | add),
                     usd: ((map(.tokens.usd // 0) | add) * 10000 | round / 10000)}),
           by_pipeline: (group_by(.pipeline) | map({key: (.[0].pipeline // "?"), value: (map(.tokens.t // 0) | add)}) | from_entries)})
    | map(select(($repo == "" or .repo == $repo) and ($n == "" or .number == $n)))
    | sort_by(-.tokens.t)' "$1"
}

# _run_log_hmac <hex key> <data>: HMAC-SHA256 of data, hex
_run_log_hmac() { printf '%s' "$2" | openssl dgst -sha256 -mac HMAC -macopt "hexkey:$1" | sed 's/^.* //'; }

# run_log_put <entry file>: uploads one entry (S3 PutObject, AWS Signature V4). Prints the object key; 1 on failure.
# RUN_LOG_DATE (yyyymmddThhmmssZ) only for tests.
run_log_put() {
  local file="$1" uid day
  uid="$(jq -r .uid "$file")"; day="$(jq -r '.finished[0:10]' "$file")"
  [ -n "$uid" ] && [ "$uid" != null ] && [ ${#day} -eq 10 ] || { echo "run log: entry without uid or finish time" >&2; return 1; }
  run_log_put_key "$file" "runs/${day:0:4}/${day:5:2}/${day:8:2}/${uid}.json" application/json
}
# run_log_put_key <file> <key> <content type>: PUT of one object into the bucket; prints the key
run_log_put_key() {
  local file="$1" key="$2" ctype="$3" url host path amzdate date scope hash creq sts k sig code attempt
  url="${RUN_LOG_URL%/}/${key}"
  host="$(printf '%s' "$url" | sed -E 's|^https?://([^/]+).*|\1|')"
  path="/$(printf '%s' "$url" | sed -E 's|^https?://[^/]+/||')"
  hash="$(openssl dgst -sha256 < "$file" | sed 's/^.* //')"
  for attempt in 1 2 3 4; do
    amzdate="${RUN_LOG_DATE:-$(date -u +%Y%m%dT%H%M%SZ)}"; date="${amzdate:0:8}"
    scope="${date}/${RUN_LOG_REGION:-auto}/s3/aws4_request"
    creq="$(printf 'PUT\n%s\n\nhost:%s\nx-amz-content-sha256:%s\nx-amz-date:%s\n\nhost;x-amz-content-sha256;x-amz-date\n%s' \
      "$path" "$host" "$hash" "$amzdate" "$hash")"
    sts="$(printf 'AWS4-HMAC-SHA256\n%s\n%s\n%s' "$amzdate" "$scope" "$(printf '%s' "$creq" | openssl dgst -sha256 | sed 's/^.* //')")"
    k="$(printf '%s' "AWS4${RUN_LOG_SECRET_ACCESS_KEY}" | od -An -tx1 | tr -d ' \n')"
    k="$(_run_log_hmac "$k" "$date")"; k="$(_run_log_hmac "$k" "${RUN_LOG_REGION:-auto}")"
    k="$(_run_log_hmac "$k" s3)"; k="$(_run_log_hmac "$k" aws4_request)"
    sig="$(_run_log_hmac "$k" "$sts")"
    [ -n "${RUN_LOG_DEBUG:-}" ] && { echo "$sig"; return 0; }
    code="$(curl -q -sS -o /tmp/run-log-resp.txt -w '%{http_code}' --max-time 30 -X PUT --data-binary "@${file}" \
      -H "Content-Type: ${ctype}" -H "x-amz-content-sha256: ${hash}" -H "x-amz-date: ${amzdate}" \
      -H "Authorization: AWS4-HMAC-SHA256 Credential=${RUN_LOG_ACCESS_KEY_ID}/${scope}, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=${sig}" \
      "$url" || true)"
    if [ "$code" = 200 ]; then printf '%s\n' "$key"; return 0; fi
    echo "run log: PUT ${key}: HTTP ${code:-000} $(head -c 300 /tmp/run-log-resp.txt 2>/dev/null)" >&2
    case "$code" in 400|401|403|404) return 1 ;; esac
    sleep $((attempt * 5))
  done
  return 1
}

# run_log_loki <entry file>: pushes one entry to Grafana Cloud Loki as one log line (the viewer: Explore and the run-time
# dashboard in infrastructure/grafana). LOKI_URL (https://logs-prod-<n>.grafana.net/loki/api/v1/push, empty = off),
# LOKI_USER and LOKI_TOKEN (access policy token, logs:write only). Labels stay few (service_name, pipeline, result, repo);
# the rest is in the line as JSON, without the author. The same entry pushed twice is dropped by Loki (same time and line).
# Fail-open: returns 1 and says why on stderr, the caller does not stop on it. Needs jq and curl.
run_log_loki() { _run_log_loki_to cloud "${LOKI_BUDGET_S:-30}" "$1" "${LOKI_URL:-}" "${LOKI_USER:-}" "${LOKI_TOKEN:-}"; }

# run_log_loki_own <entry file>: the same entry to the own Loki (loki-sysclay, https://loki.majowka.me), where the factory alert rules read
# (Grafana Cloud Loki is full since 2026-12-24: the stream factory-run was missing in loki-sysclay, so runs-failing, run-slow, cost-day,
# the scorer rules saw no data). LOKI_OWN_URL (base URL, /loki/api/v1/push is added; empty = off), LOKI_OWN_USER, LOKI_OWN_PASSWORD (basic auth).
# Own time budget (LOKI_OWN_BUDGET_S, default 10 s: the pruner has a fixed deadline and archives and cleans up after the push) and own failure: a Loki that is down never blocks the push to the other one, and neither stops the caller.
run_log_loki_own() { [ -n "${LOKI_OWN_URL:-}" ] || return 0; _run_log_loki_to own "${LOKI_OWN_BUDGET_S:-10}" "$1" "${LOKI_OWN_URL%/}/loki/api/v1/push" "${LOKI_OWN_USER:-}" "${LOKI_OWN_PASSWORD:-}"; }

declare -gA _loki_spent_by=() _loki_said_by=()
# run_log_loki_own_batch <entry file>...: all the entries of one pruner pass to the own Loki in few requests (CHUNK lines, default 150) instead of
# one request per entry: the own Loki answers in 1-17 s per request (2026-12-27), so one request per entry let through 2 of about 24. Returns 0 only
# when every request got a 2xx (or the own Loki is off), so the caller marks an entry as delivered only then; the same entries pushed again are
# not duplicated (same stream, same time, same line). Per stream the lines go in ascending time, and the chunks by finish time.
run_log_loki_own_batch() {
  [ -n "${LOKI_OWN_URL:-}" ] && [ -n "${LOKI_OWN_USER:-}" ] && [ -n "${LOKI_OWN_PASSWORD:-}" ] || return 0
  [ "$#" -gt 0 ] || return 0
  local chunk="${LOKI_OWN_CHUNK:-150}" budget="${LOKI_OWN_BUDGET_S:-10}" url="${LOKI_OWN_URL%/}/loki/api/v1/push" t0=$SECONDS cu cp code try tries="${LOKI_TRIES:-3}" ok=0 n=0
  cu="${LOKI_OWN_USER//\\/\\\\}"; cu="${cu//\"/\\\"}"; cp="${LOKI_OWN_PASSWORD//\\/\\\\}"; cp="${cp//\"/\\\"}"
  local sorted=() f
  while IFS= read -r f; do sorted+=("$f"); done < <(for f in "$@"; do printf '%s %s\n' "$(jq -r '.finished // ""' "$f")" "$f"; done | sort | cut -d' ' -f2-)
  while [ "$n" -lt "${#sorted[@]}" ]; do
    jq -cs '[.[] | select(.finished != null) | (.finished | sub("\\.[0-9]+"; "") | fromdateiso8601) as $sec
        | {labels: {service_name: "factory-run", pipeline: (.pipeline // "unknown"), result: (.result // "unknown"), repo: (.repo // "unknown")},
           sec: $sec, line: (del(.author) | tojson)}]
      | group_by(.labels) | map({stream: .[0].labels, values: (sort_by(.sec) | map([((.sec | tostring) + "000000000"), .line]))}) | {streams: .}' \
      "${sorted[@]:$n:$chunk}" > /tmp/loki-batch-body.json || { echo "loki (own): could not build the batch" >&2; return 1; }
    try=1; ok=0
    while :; do
      code="$(printf 'user = "%s:%s"\n' "$cu" "$cp" | curl -q -sS -o /tmp/loki-resp.txt -w '%{http_code}' --connect-timeout 5 --max-time 60 \
        -X POST -K - -H 'Content-Type: application/json' --data-binary @/tmp/loki-batch-body.json "$url" || true)"
      case "$code" in 2*) ok=1; break ;; esac
      echo "loki (own): batch push HTTP ${code:-000} (attempt $try/$tries) $(head -c 200 /tmp/loki-resp.txt 2>/dev/null)" >&2
      case "${code:-000}" in 000|408|429|5*) ;; *) break ;; esac
      [ "$try" -lt "$tries" ] && [ $(( SECONDS - t0 )) -lt "${LOKI_OWN_BATCH_BUDGET_S:-$(( budget * 6 ))}" ] || break
      sleep $(( try * 2 )); try=$(( try + 1 ))
    done
    [ "$ok" = 1 ] || { echo "loki (own): GAVE UP on a batch of ${#sorted[@]} entries (from entry $n), last HTTP ${code:-000}; R2 has the entries" >&2; return 1; }
    n=$(( n + chunk ))
  done
  return 0
}

# _run_log_loki_to <destination tag> <budget seconds> <entry file> <push URL> <user> <token>
_run_log_loki_to() {
  local dest="$1" budget="$2" file="$3" url="$4" user="$5" token="$6" ns code t0 cu cp
  [ -n "$url" ] && [ -n "$user" ] && [ -n "$token" ] || return 0
  # Time budget for all pushes of one job (LOKI_BUDGET_S, default 30 s), so a slow Loki cannot eat the time the job needs to prune
  if [ "${_loki_spent_by[$dest]:-0}" -ge "$budget" ]; then
    [ -n "${_loki_said_by[$dest]:-}" ] || echo "loki ($dest): time budget spent, the rest of the entries are not pushed (R2 has them)" >&2
    _loki_said_by[$dest]=1; return 1
  fi
  ns="$(date -u -d "$(jq -r .finished "$file")" +%s 2>/dev/null)" || { echo "loki ($dest): entry without finish time" >&2; return 1; }
  jq -c --arg ns "${ns}000000000" '{streams: [{stream: {service_name: "factory-run", pipeline: (.pipeline // "unknown"),
      result: (.result // "unknown"), repo: (.repo // "unknown")}, values: [[$ns, (del(.author) | tojson)]]}]}' "$file" > /tmp/loki-body.json
  # curl config format: a backslash or a double quote in the user or the password must be escaped, or curl drops it (a valid password could not log in)
  cu="${user//\\/\\\\}"; cu="${cu//\"/\\\"}"; cp="${token//\\/\\\\}"; cp="${cp//\"/\\\"}"
  t0=$SECONDS
  # Up to LOKI_TRIES attempts (default 3) with a backoff of 2 s, 4 s...: a one-off HTTP 000 (connect failure) or 429/5xx must not
  # lose the entry. Other 4xx are final. The budget is checked between attempts, so one entry can overrun LOKI_BUDGET_S by up to one sleep plus one attempt (about 14 s at most); the sleeps count into it.
  local try=1 tries="${LOKI_TRIES:-3}"
  while :; do
    # credentials through stdin (-K -), not in the argument list (visible in /proc)
    code="$(printf 'user = "%s:%s"\n' "$cu" "$cp" | curl -q -sS -o /tmp/loki-resp.txt -w '%{http_code}' --connect-timeout 5 --max-time 10 \
      -X POST -K - -H 'Content-Type: application/json' --data-binary @/tmp/loki-body.json "$url" || true)"
    case "$code" in 2*) _loki_spent_by[$dest]=$(( ${_loki_spent_by[$dest]:-0} + SECONDS - t0 )); return 0 ;; esac
    echo "loki ($dest): push HTTP ${code:-000} (attempt $try/$tries) $(head -c 200 /tmp/loki-resp.txt 2>/dev/null)" >&2
    case "${code:-000}" in 000|408|429|5*) ;; *) break ;; esac
    # 429 "limit: 0 bytes/sec": the stack accepts no logs at all (Grafana Cloud free limit of 50 GB, until the end of the month), so a retry cannot
    # help and 3 tries cost about 8 s per entry. Give up on this destination for the rest of the job at once (2026-12-27: the cloud retries ate
    # the time of the pruner job). A normal 429 (rate limit with a real number) is still retried.
    if [ "${code:-000}" = 429 ] && grep -qE 'limit: 0 bytes/sec' /tmp/loki-resp.txt 2>/dev/null; then
      echo "loki ($dest): the destination accepts no logs (limit 0): not retrying, skipping it for the rest of this job" >&2
      _loki_spent_by[$dest]=$(( budget + 1 )); _loki_said_by[$dest]=1; return 1
    fi
    [ "$try" -lt "$tries" ] || break
    [ $(( ${_loki_spent_by[$dest]:-0} + SECONDS - t0 )) -lt "$budget" ] || break
    sleep $(( try * 2 )); try=$(( try + 1 ))
  done
  _loki_spent_by[$dest]=$(( ${_loki_spent_by[$dest]:-0} + SECONDS - t0 ))
  echo "loki ($dest): GAVE UP pushing $(jq -r '.uid // "?"' "$file") after $try attempt(s), last HTTP ${code:-000}; R2 has the entry, this Loki does not" >&2
  return 1
}
