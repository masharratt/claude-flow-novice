#!/usr/bin/env bash
# cfn-role-layer-inject.sh - SessionStart hook: inject the main-chat rules layer.
#
# The always-loaded ~/.claude/CLAUDE.md holds only core rules (safety, git,
# tests, worker contract). Rules for the interactive main session (talking to
# Michael, delegation, decision protocol, planning) live in
# .claude/global/layers/main-chat.md and are printed here, so subagents and
# worker lanes never pay for them.
#
#   CFN_ROLE=worker  -> silent (set by engines.env for claude/glm worker lanes)
#   otherwise        -> print the layer (SessionStart re-fires on resume,
#                       clear and compact, so the layer survives compaction)
#   layer missing    -> one-line pointer, exit 0 (fail open: only style rules
#                       are lost; safety rules stay in CLAUDE.md)
set -uo pipefail

cat >/dev/null 2>&1 || true   # drain the hook payload; not needed

[ "${CFN_ROLE:-}" = "worker" ] && exit 0

# Resolve through the ~/.claude/hooks reverse symlink to the repo .claude dir.
SELF=$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")
BASE=$(cd "$(dirname "$SELF")/.." 2>/dev/null && pwd -P)
LAYER="${CFN_MAIN_CHAT_LAYER:-$BASE/global/layers/main-chat.md}"

if [ -r "$LAYER" ]; then
    cat "$LAYER"
else
    printf 'CFN main-chat layer not found at %s (expected .claude/global/layers/main-chat.md in the CFN repo). Read it if it exists elsewhere; core rules in CLAUDE.md still apply.\n' "$LAYER"
fi
exit 0
