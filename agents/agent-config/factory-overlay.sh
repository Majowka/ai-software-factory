# factory_overlay_json: the export JSON on stdout. 0 read; 2 no factory configuration in this run (no FACTORY_CONFIG);
# 3 the bundle changed since it was loaded; 4 the loader is not in this image (a reviewer image older than the loader)
factory_overlay_json() {
  [ -n "${FACTORY_CONFIG:-}" ] || return 2
  local py="${FACTORY_CONFIG_PY:-/opt/factory/factory_config.py}" c="${AGENT_CONFIG_DIR:-/config}"
  [ -f "$py" ] || return 4
  python3 "$py" export "${FACTORY_BUNDLE_DIR:-/workspace/factory}" --expect "$FACTORY_CONFIG" \
    --operator "$c/factory-config.env" --operator "$c/review.env" --operator "$c/routing.env" 2>/dev/null || return 3
}
# factory_enforce: 0 when the operator's mode is enforce (read from the operator's file, never from the bundle)
factory_enforce() { grep -qE '^[[:space:]]*FACTORY_CONFIG_MODE=["'"'"']?enforce' "${AGENT_CONFIG_DIR:-/config}/factory-config.env" 2>/dev/null; }
# factory_route <TASK> <bug> <log>: engine, models and OpenCode variant of one agent task from `engines`. Sets fc_engine,
# fc_model_claude, fc_model_opencode, fc_variant (empty = routing.env) in mode enforce; logs them in mode observe.
# A value from `default` is used for a task only when the operator's list for that task (FACTORY_ALLOWED_*_<TASK>)
# allows it too. Labels and AGENT_ENGINE_FIXED still win (agent-run.sh applies them afterwards).
factory_route() {
  fc_engine=""; fc_model_claude=""; fc_model_opencode=""; fc_variant=""
  local task="$1" bug="${2:-}" log="${3:-/dev/null}" json rc=0 out
  json="$(factory_overlay_json)" || rc=$?
  [ "$rc" = 2 ] && return 0
  if [ "$rc" != 0 ]; then
    echo "Factory configuration: $([ "$rc" = 4 ] && echo "no loader in this image" || echo "the bundle changed since it was loaded"); engines from routing.env" | tee -a "$log"
    return 0
  fi
  out="$(jq -r --arg t "$(printf '%s' "$task" | tr '[:upper:]' '[:lower:]')" --arg bug "$bug" \
    --arg ac "$(. "${AGENT_CONFIG_DIR:-/config}/factory-config.env" 2>/dev/null; v="FACTORY_ALLOWED_MODELS_CLAUDE_${task}"; printf '%s' "${!v-__unset__}")" \
    --arg ao "$(. "${AGENT_CONFIG_DIR:-/config}/factory-config.env" 2>/dev/null; v="FACTORY_ALLOWED_MODELS_OPENCODE_${task}"; printf '%s' "${!v-__unset__}")" \
    --arg av "$(. "${AGENT_CONFIG_DIR:-/config}/factory-config.env" 2>/dev/null; v="FACTORY_ALLOWED_VARIANTS_OPENCODE_${task}"; printf '%s' "${!v-__unset__}")" '
    (.config.engines // {}) as $e
    | (if $bug != "" and $t == "implement" then ["implement_bug", "implement"] else [$t] end) as $keys
    # The value for the task, else default when the task list of the operator (if any) allows it
    | def pickv($m; $allowed): ([$keys[] as $k | $m[$k] // empty] | first) // (($m.default // null)
        | if . != null and $allowed != "__unset__" and ((" " + $allowed + " ") | contains(" " + . + " ") | not) then null else . end);
    [.mode,
     ([$keys[] as $k | $e.tasks[$k]? // empty] | first) // $e.default // "",
     pickv($e.models.claude // {}; $ac) // "",
     pickv($e.models.opencode // {}; $ao) // "",
     pickv($e.variants.opencode // {}; $av) // ""] | join("|")' <<<"$json" 2>/dev/null)" || return 0
  # "|" separates (no tab: read would merge empty fields); no value can hold it (models and variants match the loader's MODEL)
  local mode e mc mo v
  IFS='|' read -r mode e mc mo v <<<"$out"
  [ -n "$e$mc$mo$v" ] || return 0
  local what="engine ${e:-(routing.env)}, claude model ${mc:-(routing.env)}, opencode model ${mo:-(routing.env)}, variant ${v:-(routing.env)}"
  if [ "$mode" = enforce ]; then
    fc_engine="$e"; fc_model_claude="$mc"; fc_model_opencode="$mo"; fc_variant="$v"
    echo "Factory configuration: ${task} uses ${what}" | tee -a "$log"
  else
    echo "Factory configuration (${mode}): ${task} would use ${what}" | tee -a "$log"
  fi
}
# factory_review_settings: the review section for review-publish.sh (after review.env). Mode enforce: blocking
# severities as the union with AUTO_REVIEW_BLOCKING, AUTO_REVIEW_FIX_ROUNDS the lower of the two, advice adds the
# repository to REVIEW_ADVICE_REPOS (class B for protected paths, the approve-gate's checks for an approval). A bundle
# that cannot be read in mode enforce sets FACTORY_REVIEW_HOLD (auto-merge stays off).
factory_review_settings() {
  FACTORY_REVIEW_HOLD=""
  local json rc=0 r
  json="$(factory_overlay_json)" || rc=$?
  [ "$rc" = 2 ] && return 0
  if [ "$rc" != 0 ]; then
    if factory_enforce; then FACTORY_REVIEW_HOLD="factory configuration: the review settings could not be read"; fi
    echo "Factory configuration: $([ "$rc" = 4 ] && echo "no loader in this image" || echo "the bundle changed since it was loaded"); review settings of review.env"
    return 0
  fi
  r="$(jq -c '.config.review // {}' <<<"$json")"
  [ "$r" != '{}' ] || return 0
  if [ "$(jq -r .mode <<<"$json")" != enforce ]; then
    echo "Factory configuration ($(jq -r .mode <<<"$json")): review $(jq -c 'del(.focus) + (if .focus then {focus: "\(.focus | length) chars"} else {} end)' <<<"$r")"
    return 0
  fi
  local b f
  b="$(jq -r '.blocking // [] | join(" ")' <<<"$r")"
  [ -z "$b" ] || AUTO_REVIEW_BLOCKING="$(printf '%s\n' $AUTO_REVIEW_BLOCKING $b | grep -xE 'blocker|major|minor' | sort -u | tr '\n' ' ' | sed 's/ $//')"
  f="$(jq -r '.fix_rounds // empty' <<<"$r")"
  if [[ "$f" =~ ^[0-9]+$ ]] && [ "$f" -lt "${AUTO_REVIEW_FIX_ROUNDS:-1}" ]; then AUTO_REVIEW_FIX_ROUNDS="$f"; fi
  if [ "$(jq -r '.advice // false' <<<"$r")" = true ] && ! printf ' %s ' $REVIEW_ADVICE_REPOS | grep -qiF " ${REPO_FULL_NAME} "; then
    REVIEW_ADVICE_REPOS="${REVIEW_ADVICE_REPOS:+$REVIEW_ADVICE_REPOS }${REPO_FULL_NAME}"
  fi
  echo "Factory configuration: review blocking '${AUTO_REVIEW_BLOCKING}', fix rounds ${AUTO_REVIEW_FIX_ROUNDS}$(printf ' %s ' $REVIEW_ADVICE_REPOS | grep -qiF " ${REPO_FULL_NAME} " && echo ', advice on')"
}
# factory_review_focus: review.focus of the file on stdout in mode enforce (nothing otherwise); logged in observe on stderr
factory_review_focus() {
  local json
  json="$(factory_overlay_json)" || return 0
  jq -e '.config.review.focus // empty' <<<"$json" >/dev/null 2>&1 || return 0
  if [ "$(jq -r .mode <<<"$json")" = enforce ]; then jq -r .config.review.focus <<<"$json"
  else echo "Factory configuration ($(jq -r .mode <<<"$json")): review focus of $(jq -r '.config.review.focus | length' <<<"$json") chars not used" >&2; fi
}
# factory_split_size: M or L, the size from which triage sends an issue to the requirements agent (L without a file;
# the file's triage.split_size in mode enforce, logged on stderr in observe)
factory_split_size() {
  local json s
  json="$(factory_overlay_json)" || { echo L; return 0; }
  s="$(jq -r '.config.triage.split_size // empty' <<<"$json")"
  case "$s" in M|L) ;; *) echo L; return 0 ;; esac
  if [ "$(jq -r .mode <<<"$json")" = enforce ]; then echo "$s"
  else echo "Factory configuration ($(jq -r .mode <<<"$json")): triage split size ${s} not used" >&2; echo L; fi
}
