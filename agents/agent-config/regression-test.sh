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
is_test_path() {
  printf '%s\n' "$1" | grep -qE '(^|/)(tests?|__tests__|spec|testdata)/|(^|/)test_[^/]*\.py$|_test\.(py|go)$|(Test|Tests|IT)\.(java|kt)$|\.(test|spec)\.[cm]?[jt]sx?$'
}
REGRESSION_TEST_RULES="This issue is a bug. Before changing the code, find the root cause and write a regression test that reproduces the bug through the real code path (no mock or fake of the component that breaks). The test must fail on the current code and pass after your fix; run it both ways. Then write .agent-regression-test.txt in the repository root with one line 'command: <shell command, run from the repository root, that runs only the new test(s)>'. The pipeline runs that command on the base commit with your new test files copied in (it must fail) and on your change (it must pass), and removes the file from the commit. It runs in the same environment as the verify build (the verify script's Python virtualenv first on PATH, no Postgres, Redis or MQTT unless the verify script starts them), so the test must run there; prefer a unit-level test of the real code path over one that needs external services."
