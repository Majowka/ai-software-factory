#!/usr/bin/env bash
# scrub-markers.sh FILE: neutralises HTML comments (`<!--` becomes `&lt;!--`) in text an agent wrote (.agent-summary.md) before the pipeline
# posts it under the factory identity. The factory reads its own control markers (`<!-- factory:ci-rerun-pending SHA -->`, ci-rerun, ci-sweep, ...)
# from bot comments with contains(), so agent prose (which follows pull request text) must not be able to carry one. The text stays readable.
# The pipelines add their own markers AFTER this step. A missing file is fine; an unreadable one is emptied (nothing unscrubbed is posted).
f="${1:-}"
[ -n "$f" ] && [ -f "$f" ] || exit 0
if ! sed -i -e 's/\r//g' -e 's/<!--/\&lt;!--/g' "$f" 2>/dev/null; then : > "$f"; exit 1; fi
