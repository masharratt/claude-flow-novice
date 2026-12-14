#!/usr/bin/env bash
# cfn-mdtwii-post-check.sh - PostToolUse (Write|Edit|MultiEdit).
#
# One dispatcher for the MDTWII memory-rule checks H8 (PASS first line), H9 (LANDED receipt
# heading) and H14 (handoff path in BRIEF files). Rules live in cfn-mdtwii-guards-lib.py.
# Feedback is {"decision":"block","reason":...} JSON on stdout, exit 0 (the file is already written).
# Only Write/Edit are covered: a Bash redirect that writes these files cannot be detected reliably.
# Fail-open. Tests: tests/test-mdtwii-guards.sh
set -uo pipefail

INPUT=$(cat 2>/dev/null) || exit 0
case "$INPUT" in
  *REVIEW*|*LANDED_*|*BRIEF_*) ;;
  *) exit 0 ;;
esac
command -v python3 >/dev/null 2>&1 || exit 0
HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
printf '%s' "$INPUT" | python3 -I "$HOOK_DIR/cfn-mdtwii-guards-lib.py" post
exit 0
