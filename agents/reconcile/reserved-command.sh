#!/usr/bin/env bash
# The one source of the reserved `@ai` command prefix (planning flow v6, section 1). Sourced by commands.sh (reconcile, jq
# `test`/`capture`), read by tekton/gen-reserved-command.py, which writes the same string into the CEL filters of
# tekton/eventlistener-new-issue.yaml (RE2): the exclusion in the conversation filters issue-comment and
# pr-conversation-comment, and the inclusion in the filter of trigger wake. agents/tests/commands-test.sh runs both
# engines (real RE2 and jq) on the patterns taken from that YAML.
#
# Reserved (never a run instruction, whatever the case of the word): `@ai size ...` (any continuation, so a typo gets a
# help reply instead of a run) and the exact forms of `go`: `go`, `go <hex7>`, `go!`, `go ahead|on|now` with an optional
# `.` or `!`. `@ai go through the logs ...` stays an ordinary instruction. `@ai` itself is case sensitive, as the
# `^@ai` filters always were (decision P4, see the pull request). Spaces are the explicit class [ \t\r\n\f] and the word
# end after `size` an explicit class instead of \s and \b: RE2 reads \s and \b as ASCII, Oniguruma (jq) as Unicode, and
# both engines must give the same answer. The pattern is anchored with \A ... \z (RE2 and Oniguruma both know them);
# `^` and `$` mean a line in Oniguruma and the whole text in RE2.
RESERVED_CMD_RE='\A@ai[ \t\r\n\f]+(?i:size(?:[^0-9A-Za-z_]|\z)|go(?:[ \t\r\n\f]+[0-9a-f]{7}|[ \t\r\n\f]*!|[ \t\r\n\f]+(?:ahead|on|now)[ \t\r\n\f]*[.!]?)?[ \t\r\n\f]*\z)'
# The one valid size command; the size is the capture group, case insensitive (the caller lower-cases it and checks it)
SIZE_CMD_RE='\A@ai[ \t\r\n\f]+(?i:size[ \t\r\n\f]+([sml]))[ \t\r\n\f]*\z'
# The approval forms of go: `go`, `go <hex7>` (the capture group: the sha7 of the plan, case insensitive), `go!`,
# `go ahead|on|now` with an optional `.` or `!`. The same forms as the go part of RESERVED_CMD_RE.
GO_CMD_RE='\A@ai[ \t\r\n\f]+(?i:go(?:[ \t\r\n\f]+([0-9a-f]{7})|[ \t\r\n\f]*!|[ \t\r\n\f]+(?:ahead|on|now)[ \t\r\n\f]*[.!]?)?)[ \t\r\n\f]*\z'
# Any comment that starts with `@ai go` as a word (the approval forms and instructions such as `@ai go ahead and refactor`):
# the scan reads these too, because for a task that waits for approval an instruction that starts with `go` gets one reply
# "this is not an approval" (the instruction itself is an ordinary one: the EventListener starts its run)
GO_ANY_RE='\A@ai[ \t\r\n\f]+(?i:go)(?:[^0-9A-Za-z_]|\z)'
# The first line is a valid size command and more text follows (`@ai size m` + a newline + anything): the scan answers with a
# specific hint (send the size alone) instead of the generic reply
SIZE_LINE_RE='\A@ai[ \t\r\n\f]+(?i:size[ \t\r\n\f]+[sml])[ \t\r]*\n'
