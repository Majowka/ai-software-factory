is_bug() {
  local labels rc=0
  labels="$(factory_labels)" || rc=$?
  [ "$rc" = 3 ] && return 0
  printf '%s\n' "$labels" | grep -qixE '(type[:/ -]*)?(kind/)?bug|defect|regression'
}
# factory_labels: the labels of the issue / PR of the run, one per line. Exit 3 = the bundle changed since it was loaded.
factory_labels() {
  if [ -n "${FACTORY_CONFIG:-}" ]; then
    python3 "${FACTORY_CONFIG_PY:-/opt/factory/factory_config.py}" labels "${FACTORY_BUNDLE_DIR:-/workspace/factory}" --expect "$FACTORY_CONFIG" 2>/dev/null
    return $?
  fi
  cat /workspace/agent-labels 2>/dev/null || true
}
# factory_size: "<s|m|l> <human|plan|triage>" of the task (Lease ai-factory/size, kept in the bundle by load-factory-config), or
# nothing. Exit 3 = the bundle changed since it was loaded (the caller routes as without a size).
factory_size() {
  [ -n "${FACTORY_CONFIG:-}" ] || return 0
  python3 "${FACTORY_CONFIG_PY:-/opt/factory/factory_config.py}" file "${FACTORY_BUNDLE_DIR:-/workspace/factory}" size --expect "$FACTORY_CONFIG" 2>/dev/null
}
# factory_size_scope: "run" when the size is a person's `@ai size` on the issue / pull request of this run (not inherited
# from the issue of a pull request), or nothing. Exit 3 = the bundle changed since it was loaded.
factory_size_scope() {
  [ -n "${FACTORY_CONFIG:-}" ] || return 0
  python3 "${FACTORY_CONFIG_PY:-/opt/factory/factory_config.py}" file "${FACTORY_BUNDLE_DIR:-/workspace/factory}" size-scope --expect "$FACTORY_CONFIG" 2>/dev/null | head -n 1
}
# docs_only_change: stdin = the changed paths. True when there is at least one and all are documentation: such a bug fix has
# no code a test could run, and asking for one held the run for a person (mm#8383).
docs_only_change() {
  local f n=0
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    # Markdown that steers agents (instructions, skills, prompts, agent config) is behaviour, not documentation.
    ! printf '%s\n' "$f" | grep -qiE '(^|/)(AGENTS|CLAUDE|GEMINI|SKILL)\.md$|(^|/)(\.claude|\.agents?|\.gemini|\.opencode|\.cursor|\.factory|\.github|skills?|prompts?)/' || return 1
    printf '%s\n' "$f" | grep -qE '\.(md|mdx|rst|adoc)$|^docs/.*\.(png|jpe?g|gif|svg|webp)$' || return 1
    n=$((n + 1))
  done
  [ "$n" -gt 0 ]
}
is_test_path() {
  printf '%s\n' "$1" | grep -qE '(^|/)(tests?|__tests__|spec|testdata)/|(^|/)test_[^/]*\.py$|_test\.(py|go)$|(Test|Tests|IT)\.(java|kt)$|\.(test|spec)\.[cm]?[jt]sx?$'
}
REGRESSION_TEST_RULES="This issue is a bug. Before changing the code, find the root cause and write a regression test that reproduces the bug through the real code path (no mock or fake of the component that breaks). The test must fail on the current code and pass after your fix; run it both ways. Then write .agent-regression-test.txt in the repository root with one line 'command: <shell command, run from the repository root, that runs only the new test(s)>'. The pipeline runs that command on the base commit with your new test files copied in (it must fail) and on your change (it must pass), and removes the file from the commit. It runs in the same environment as the verify build (the verify script's Python virtualenv first on PATH, no Postgres, Redis or MQTT unless the verify script starts them), so the test must run there; prefer a unit-level test of the real code path over one that needs external services."

# diff_mechanical_lines <diff file>: how many changed lines of a unified diff are 1:1 swaps of colour classes in a .ts/.tsx/.js/.jsx file
# (a removed and an added line that differ only inside quoted class lists, `text-gray-500` -> `text-muted-foreground`). The "big diff"
# limits of the self-review and of the review of a pull request leave them out: they counted a swapped line twice and sent token
# refactors to Sonnet. Any other difference on the line (code, a string that is not a class list) counts as before.
diff_mechanical_lines() {
  [ -s "$1" ] || { echo 0; return 0; }
  awk '
    # rest(list): the list without its colour classes (kept, in order: everything else); -1 = not a class list
    function rest(s,   n, t, i, out) {
      n = split(s, t, " "); if (!n) return -1
      out = ""
      for (i = 1; i <= n; i++) {
        if (t[i] !~ /^[a-z0-9!&\[-][]a-z0-9:\/\[().%!_&>=*#,-]*$/ || t[i] ~ /^\// || index(t[i], "//")) return -1
        if (t[i] ~ colour) hit = 1; else out = out " " t[i]
      }
      return out
    }
    function norm(s,   out, q, r, had) {
      out = ""; had = 0
      while (match(s, re)) {
        q = substr(s, RSTART + 1, RLENGTH - 2)
        start = RSTART; len = RLENGTH
        hit = 0; r = rest(q)
        if (r != -1 && hit) { out = out substr(s, 1, start - 1) "Q{" r "}"; had = 1 } else out = out substr(s, 1, start + len - 1)
        s = substr(s, start + len)
      }
      hit = had
      return out s
    }
    function flush(   i, a, h) {
      if (nm == np) for (i = 1; i <= nm; i++) { a = norm(M[i]); h = hit; if (a == norm(P[i]) && h && hit) n += 2 }
      nm = 0; np = 0
    }
    BEGIN {
      re = "\"[^\"]*\"|\047[^\047]*\047|\140[^\140]*\140"
      # a colour utility: prefix + palette shade, plain colour or theme token (not text-sm, border-2, shadow-lg)
      colour = "^([^ ]*:)?!?(bg|text|border(-[trblxy])?|ring|fill|stroke|from|to|via|shadow|outline|divide|placeholder|accent|caret|decoration)-((slate|gray|zinc|neutral|stone|swiss|red|orange|amber|yellow|lime|green|emerald|teal|cyan|sky|blue|indigo|violet|purple|fuchsia|pink|rose)-[0-9]+|white|black|transparent|current|inherit|(primary|secondary|muted|accent|destructive|success|warning|info|danger|foreground|background|card|popover|border|input|ring|surface|sidebar|chart)(-[a-z0-9]+)*)(\\/[0-9]+)?!?$"
    }
    /^diff --git / { flush(); inhunk = 0; code = ($NF ~ /\.(tsx|jsx|ts|js)$/); next }
    /^@@/ { flush(); inhunk = 1; next }
    !inhunk || !code { next }
    /^-/ { if (np) flush(); M[++nm] = substr($0, 2); next }
    /^\+/ { P[++np] = substr($0, 2); next }
    { flush() }
    END { flush(); print n + 0 }
  ' "$1"
}
