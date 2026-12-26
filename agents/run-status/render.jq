# Renders the status comment of every issue / pull request that has a run of the factory.
# Input (one object): {runs: [...], taskruns: [...], notes: [...], now: <epoch>, namespace: "<ns>"}
#   runs, taskruns: the reduced objects of run-status.sh (reduce_runs, reduce_taskruns); notes: [{pod, ann: {...}}].
# Output: [{target, repo, number, active, runs: [names], finished: [names], stage, body}], one per target with an authorized run.
def ts: if . == null or . == "" then null else (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) end;
def dur: (. // 0 | floor) as $s
  | if $s < 60 then "<1 min" elif $s < 3600 then "\($s / 60 | floor) min"
    else "\($s / 3600 | floor) h \(($s % 3600) / 60 | floor) min" end;
# Time since $t for something still running, in whole clock minutes, so every running duration of the comment
# changes at the same poll (one edit a minute, not one per duration)
def since($now; $t): ((($now / 60) | floor) - (($t / 60) | floor)) * 60;
def cell: tostring | gsub("[\r\n]+"; " ") | gsub("\\|"; "\\|") | .[0:300];
def oneline: tostring | gsub("[\r\n]+"; " ") | gsub("\\s+"; " ") | .[0:400];

# Stage of a step: the pipelines share step names (prepare, plan, agent, verify, publish)
def stage($task; $step):
  if $task == "report-failure" or $task == "record-run" then null
  elif $task == "verify" then "verify"
  elif $step == "plan" then "plan"
  elif $step == "agent" then "implement"
  elif $step == "publish" then "publish"
  else "start" end;
def stage_order: ["start", "plan", "implement", "verify", "publish"];
def stage_label($pipeline):
  {start: "Start", plan: "Plan", implement: "Implementation", verify: "Verify",
   publish: (if $pipeline == "pr-comment-agent" then "Push and reply" else "Pull request" end)}[.];
# Agent tasks (agent-run.sh) whose engine is shown in a stage
def stage_tasks: {plan: ["plan"], implement: ["implement", "ci-fix"], verify: ["fix", "review"]}[.] // [];
# Why a run failed in a way that may pass (failure-class of auto-resume, run-resume.sh in agent-config)
def resume_reason: {evicted: "the pod was evicted or its node went away", "image-pull": "the agent image could not be pulled", network: "GitHub was not reachable from the node (clone, push or API call cut off)", "pod-start": "the pod could not start its container (a Secret, ConfigMap or key was not available on the node)",
  "rate-limit": "the model provider kept answering with its rate limit", quota: "the model provider's usage limit was used up",
  provider: "the model provider was not reachable or answered with a server error",
  stalled: "the agent produced no output and changed no file for too long"}[.] // .;
# The decision of report-failure (result `resume`, a JSON string); {} when there is none or it cannot be read
def resume_plan: if . == null or . == "" then {} else (try fromjson catch {}) | if type == "object" then . else {} end end;
def hhmm: todate | .[11:16] + " UTC";
def icon: {done: ":white_check_mark:", running: ":hourglass_flowing_sand:", failed: ":x:", pending: ":white_circle:",
  skipped: ":heavy_minus_sign:"}[.] // ":white_circle:";

def step_state:
  if .running then "running"
  elif .terminated then
    (if (.terminationReason // .terminated.reason // "") == "Skipped" then "skipped"
     elif (.terminated.exitCode // 1) == 0 then "done" else "failed" end)
  else "pending" end;

def logs_link($base; $ns; $run; $from; $to):
  # Grafana Explore on the pod logs of the run (Loki keeps them after the pods are gone); empty when FACTORY_LOGS_URL is not set.
  # Datasource: loki-sysclay (uid eg89ftrit4su8b); Grafana Cloud Loki has no pod logs of the k3s cluster (26.12: 0 lines of ai-factory)
  if ($base // "") == "" then ""
  else
    ({a: {datasource: "eg89ftrit4su8b",
          queries: [{refId: "A", expr: "{namespace=\"\($ns)\", pod=~\"\($run)-.+-pod\"}", queryType: "range",
                     datasource: {type: "loki", uid: "eg89ftrit4su8b"}}],
          range: {from: (($from - 300) * 1000 | floor | tostring), to: (($to + 900) * 1000 | floor | tostring)}}} | tojson | @uri) as $panes
    | "[pod logs in Grafana](\($base | rtrimstr("/"))/explore?schemaVersion=1&orgId=1&panes=\($panes))"
  end;

.now as $now | .namespace as $ns | .logs_url as $logsurl | .notes as $notes | .runs as $allruns
# A TaskRun started on its own (no PipelineRun label) has no run: from_entries rejects a null key
| (.taskruns | map(select(.run != null)) | group_by(.run) | map({key: .[0].run, value: .}) | from_entries) as $trs
| [.runs[] | select(.shown != false and (.pending | not) and .repo != null and .number != null and .number != "")
  | . as $run
  | ($trs[$run.name] // []) as $tr
  # Authorized: the authorize task succeeded. Until then nothing is shown (a stranger's comment gets no answer).
  | select(any($tr[]; .task == "authorize" and .cond.status == "True"))
  | ($tr | map(select(.task != null) | {key: .task, value: .}) | from_entries) as $bytask
  | ([$tr[].pod | select(. != null)]) as $pods
  | ([$notes[] | select(.pod as $p | $pods | index($p))]) as $mynotes
  | ($mynotes | map(.ann) | add // {}) as $ann
  | ($run.done != null) as $finished
  | ($run.cond.status == "True") as $ok
  # One row per step of the pipeline, from the spec (steps not started yet) and the TaskRuns
  | [ ($run.tasks | if length > 0 then . else [$tr[] | select(.task != null) | {name: .task, steps: .specSteps}] end)[]
      | . as $t | ($bytask[$t.name]) as $x
      | ((if ($t.steps | length) > 0 then $t.steps elif $x and ($x.specSteps | length) > 0 then $x.specSteps else [""] end)[]) as $s
      | stage($t.name; $s) as $st | select($st != null)
      | (($x.steps // []) | map(select(.name == $s)) | .[0]) as $ss
      | {stage: $st, task: $t.name,
         state: (if $ss then ($ss | step_state)
                 elif $x and $x.cond.status == "False" then "failed"
                 elif $x and $x.cond.status == "True" then "done"
                 else "pending" end),
         start: (($ss.running.startedAt // $ss.terminated.startedAt) | ts),
         end: ($ss.terminated.finishedAt | ts),
         message: (if $x and $x.cond.status == "False" then $x.cond.message else null end)}
    ] as $rows
  | [stage_order[] as $st | ($rows | map(select(.stage == $st))) as $r | select($r | length > 0)
      | {key: $st,
         state: ([$r[].state] as $s
           | if $s | index("failed") then "failed"
             elif all($s[]; . == "done" or . == "skipped") then (if all($s[]; . == "skipped") then "skipped" else "done" end)
             elif $s | index("running") then "running"
             elif $s | index("done") then "running"
             else "pending" end),
         start: ([$r[].start | select(. != null)] | min),
         end: ([$r[].end | select(. != null)] | max),
         message: ([$r[].message | select(. != null)] | first)}] as $stages0
  # A finished run: steps that never started did not run; a failed run without a failed step failed in the first open one
  | (if $finished and ($ok | not) and (any($stages0[]; .state == "failed") | not)
     then ([$stages0[] | select(.state != "done" and .state != "skipped") | .key] | first) as $k
       | $stages0 | map(if .key == $k then .state = "failed" else . end)
     else $stages0 end) as $stages1
  | ($stages1 | map(if $finished and (.state == "pending" or .state == "running") then .state = "skipped" else . end)) as $stages
  # Waiting: the time between the end of the stage before (the start of the run for the first) and the start of this stage is
  # not work of the stage but time in the queue (a pod Pending for a node, a free slot): shown per stage, and in the heading
  # as the part of the total that is not work, so the stages and the waiting add up to the total of the run
  | (($run.start | ts) as $r0 | (($run.done | ts) // $now) as $rend
     | reduce $stages[] as $s ({prev: $r0, seenpending: false, open: false, out: []};
         (if $s.start != null and .prev != null then ([$s.start - .prev, 0] | max)
          elif $s.start == null and $s.state == "pending" and ($finished | not) and (.seenpending | not) and (.open | not) and .prev != null
            then ([$now - .prev, 0] | max)
          else 0 end) as $w
         | .out += [$s + {wait: $w, working: (if $s.start != null then ([(($s.end // $rend) - $s.start), 0] | max) else 0 end)}]
         | .seenpending = (.seenpending or ($s.start == null and $s.state == "pending"))
         | .open = (.open or ($s.state == "running"))
         | .prev = (if $s.end != null then ([.prev, $s.end] | max) else .prev end))
     | .out) as $stages
  # The last stage that runs is where the run is now (Start stays open while its pod runs the plan and the agent)
  | ([$stages[] | select(.state == "running")] | last) as $current
  | ([$stages[] | select(.state == "failed")] | first) as $failedstage
  | ($run.start | ts) as $t0
  | ($run.done | ts) as $t1
  # Working (the stages) and waiting (the rest of the total) in the heading of a run that has ended; empty under 1 minute of waiting
  | (if $finished and $t0 != null and $t1 != null then
       ([$stages[].working] | add // 0) as $work | ([($t1 - $t0) - $work, 0] | max) as $wait
       | if $wait >= 60 then " (working \($work | dur) · waiting \($wait | dur))" else "" end
     else "" end) as $split
  | ($ann["ai-factory/pr-url"] // "") as $pr
  # The verify task never fails (a red build ends in a draft pull request), so its step state is "done": the note says
  # whether the result is clean (the texts are the run_note verify calls of task-verify-build.yaml)
  | (($ann["ai-factory/verify"] // "")
     | if test("^(build red|build killed|the agent was refused)") then "build red"
       elif test("still asks for changes|self-review did not finish|no valid regression test") then "review remarks"
       else "" end) as $unclean
  # The newest note of a pod that is still running says what the step is doing right now
  # (an empty activity of the newest note clears it: no fallback to what an earlier step of another pod said)
  | ([$mynotes[] | select(.ann | has("ai-factory/activity"))] | sort_by(.ann["ai-factory/updated"] // "") | last
      | .ann["ai-factory/activity"] // "") as $activity
  | (($bytask["report-failure"].resume // null) | resume_plan) as $plan
  | ($run.resume // {}) as $rs
  # A resumed run says which resume it is and why the run before it failed
  | (if ($rs.attempt // "") != "" then
       "\n\n:repeat: Resume \($rs.attempt) of \(if ($rs.max // "") != "" then $rs.max else "?" end)"
       + (if ($rs.class // "") != "" then ": \($rs.class | resume_reason)" else "" end)
       + (if ($rs.of // "") != "" then " (run `\($rs.of)` failed)" else "" end)
     else "" end) as $resumed
  # A failed run: whether the factory resumes it by itself
  | (if $finished and ($ok | not) and ($plan.class // "") != "" then
       # Newer runs of the same issue / PR: the resume of this run, or another run that supersedes it (the dispatcher then
       # skips the resume)
       ([$allruns[] | select(.repo == $run.repo and (.number | tostring) == ($run.number | tostring) and .created > $run.created)]) as $newer
       | ([$newer[] | select((.resume.of // "") == $run.name)] | first) as $resumedas
       | "\n\n" + (if $resumedas then
         ":repeat: Resumed as `\($resumedas.name)` (resume \($plan.attempt) of \($plan.max)): \($plan.class | resume_reason)."
       elif ($newer | length) > 0 then
         ":heavy_minus_sign: Not resumed: a newer run for this \(if $run.pipeline == "pr-comment-agent" then "pull request" else "issue" end) replaces it."
       elif $plan.after then
         ":hourglass_flowing_sand: The factory resumes this run by itself (resume \($plan.attempt) of \($plan.max)) at about "
         + "\(($plan.after | ts) // $now | hhmm): \($plan.class | resume_reason)."
       elif $plan.too_long then
         ":no_entry: Not resumed automatically: \($plan.class | resume_reason)"
         # retry_after_s was counted from the failure: shown as the time of the reset, not as a wait that never changes
         + (if ($plan.retry_after_s // 0) > 0 then ", and it resets only at about \((($t1 // $now) + $plan.retry_after_s) | todate | .[0:10] + " " + .[11:16]) UTC"
            else " with no known reset" end)
         + ". Comment `@ai` to try again later."
       elif $plan.exhausted then
         ":no_entry: Not resumed again: \($plan.class | resume_reason), and the automatic resumes (\($plan.max)) are used up."
         + " Comment `@ai` to try again."
       else "" end)
     else "" end) as $resumenote
  | {target: "\($run.repo)#\($run.number)", repo: $run.repo, number: ($run.number | tostring), name: $run.name,
     kind: (if $run.pipeline == "pr-comment-agent" then "pull request" else "issue" end),
     created: $run.created, active: ($finished | not), finished: $finished,
     # What the comment says apart from the running durations: the comment is edited only when this changes
     stage: {run: $run.name, finished: $finished, ok: $ok, reason: ($run.cond.reason // ""),
       stages: [$stages[] | {key, state}], pr: $pr, pushed: ($ann["ai-factory/pushed"] // ""),
       verify: ($ann["ai-factory/verify"] // ""), activity: $activity, resumenote: $resumenote,
       engines: [$ann | to_entries[] | select(.key | test("^ai-factory/(engine|calls|tools)-")) | "\(.key)=\(.value)"] | sort},
     text: (
       ( if $finished | not then
           ":hourglass_flowing_sand: **Running**\(if $current then ": \($current.key | stage_label($run.pipeline))" else "" end)"
           + " · \(since($now; $t0 // $now) | dur) so far"
         elif $ok and ($ann["ai-factory/no-change"] // "") != "" then
           ":information_source: **Finished without changes** in \((($t1 // $now) - ($t0 // $t1 // $now)) | dur): \($ann["ai-factory/no-change"])"
         elif $ok then
           (if $unclean == "build red" then ":warning: **Finished, build red**"
            elif $unclean == "review remarks" then ":warning: **Finished, self-review has remarks**"
            else ":white_check_mark: **Finished**" end)
           + " in \((($t1 // $now) - ($t0 // $t1 // $now)) | dur)\($split)"
           + (if $pr != "" then " · pull request: \($pr)" else "" end)
         elif ($run.cond.reason // "") | test("Cancel") then
           ":no_entry: **Cancelled** after \((($t1 // $now) - ($t0 // $t1 // $now)) | dur)\($split)"
         else
           ":x: **Failed**\(if $failedstage then " at \($failedstage.key | stage_label($run.pipeline))" else "" end)"
           + " after \((($t1 // $now) - ($t0 // $t1 // $now)) | dur)\($split)"
         end )
       + $resumed
       + "\n\n| | Stage | Details |\n|---|---|---|\n"
       + ([ $stages[] | . as $s
            | ([ (($s.key | stage_tasks)[] as $k | $ann["ai-factory/engine-\($k)"] // empty
                  | "\(if $s.key == "verify" then "\($k): " else "" end)\(.)"
                  + ($ann["ai-factory/calls-\($k)"] // "1" | if . != "1" then " ×\(.)" else "" end)),
                 ((($s.key | stage_tasks)[] as $k | $ann["ai-factory/tools-\($k)"] // empty
                    | "\(if $s.key == "verify" then "\($k): " else "" end)\(.)")),
                 (if $s.wait >= 60 then (if $s.start == null then "waiting \($s.wait | dur) so far" else "waited \($s.wait | dur) for a pod or slot" end) else empty end),
                 (if $s.start then
                    (if $s.state == "running" then "running \(since($now; $s.start) | dur)"
                     elif $s.end then ($s.end - $s.start | dur) else empty end)
                  else empty end),
                 (if $s.key == "verify" and $s.state != "running" then ($ann["ai-factory/verify"] // empty) else empty end),
                 (if $s.key == "publish" and $pr != "" then $pr else empty end),
                 (if $s.key == "publish" and ($ann["ai-factory/pushed"] // "") != "" then
                    "pushed [\($ann["ai-factory/pushed"])](https://github.com/\($run.repo)/commit/\($ann["ai-factory/pushed"]))" else empty end),
                 (if $current and $s.key == $current.key and $activity != "" then "_\($activity)_" else empty end),
                 (if $s.state == "failed" and $s.message then "`\($s.message | oneline | gsub("`"; "'"))`" else empty end)
               ] | map(cell) | join(" · ")) as $d
            | "| \(if $unclean != "" and $s.key == "verify" and $s.state == "done" then ":warning:" else $s.state | icon end) | \($s.key | stage_label($run.pipeline)) | \($d) |"
          ] | join("\n"))
       + (if $finished and ($ok | not) then
            "\n\n\(if $failedstage.message == null and $run.cond.message then "`\($run.cond.message | oneline | gsub("`"; "'"))`\n\n" else "" end)"
            + (logs_link($logsurl; $ns; $run.name; ($run.created | ts // $now); ($t1 // $now)) as $l
               | if $l != "" then "Logs (kept in Loki): \($l). While the run is kept (about an hour): `tkn pipelinerun logs \($run.name) -n \($ns)`"
                 else "Logs while the run is kept (about an hour): `tkn pipelinerun logs \($run.name) -n \($ns)`" end)
          else "" end)
       + $resumenote
       + "\n\n<sub>Run `\($run.name)` (\($run.pipeline)\(if $run.mode != "" and $run.mode != "comment" then ", \($run.mode)" else "" end))"
       + (if ($run.comment // "") != "" then " for [this comment](https://github.com/\($run.repo)/issues/\($run.number)#issuecomment-\($run.comment))" else "" end)
       + "</sub>")}
  ]
| group_by(.target)
| map(sort_by(.created) | reverse
  # Every active run and the newest finished one; at most 3
  | (map(select(.active)) + (map(select(.finished)) | .[0:1])) as $shown
  | ($shown | sort_by(.created) | reverse | .[0:3]) as $shown
  | {target: .[0].target, repo: .[0].repo, number: .[0].number,
     active: any(.[]; .active),
     runs: map(.name), finished: map(select(.finished) | .name),
     stage: ($shown | map(.stage)),
     body: ("<!-- ai-factory:run-status -->\n### :robot: AI factory status\n\n"
       + ($shown | map(.text) | join("\n\n---\n\n"))
       + "\n\n<sub>This comment is edited while the factory works on this \(.[0].kind); it changes when a run moves to another stage.</sub>\n")})
