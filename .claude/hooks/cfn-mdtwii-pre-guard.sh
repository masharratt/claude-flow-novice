#!/usr/bin/env bash
# cfn-mdtwii-pre-guard.sh - PreToolUse (Bash|Edit|Write|MultiEdit|TaskStop).
#
# One dispatcher for the MDTWII memory-rule guards H1 H2 H3 H4 H5 H6 H7 H10 H12 H13 H15
# (rows of MEMORY_AUDIT_2026-12-13.md section 2a). One function per row lives in
# cfn-mdtwii-guards-lib.py; each returns early when its row does not apply.
# Block = exit 2 with a stderr message naming the rule, the incident and the right tool.
#
# Cheap on unrelated calls: a bash substring prefilter exits before python starts.
# Fail-open: missing python3, a malformed payload or any rule error allows the call.
# Tests: tests/test-mdtwii-guards.sh
set -uo pipefail

INPUT=$(cat 2>/dev/null) || exit 0
case "$INPUT" in
  *tmux*|*worktree*|*"rm "*|*"rm\t"*|*cmd.exe*|*explorer.exe*|*wslview*|*dashboard*|*checkout*|*switch*|*cargo*|*test*|*playwright*|*build*|*gate*|*lanes.tsv*|*kill*|*spawn*|*TaskStop*|*task_id*) ;;
  *) exit 0 ;;
esac
command -v python3 >/dev/null 2>&1 || exit 0
HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
printf '%s' "$INPUT" | python3 -I "$HOOK_DIR/cfn-mdtwii-guards-lib.py" pre
exit $?
