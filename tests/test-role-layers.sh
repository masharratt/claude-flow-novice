#!/usr/bin/env bash
# Tests for the layered CFN rules (2026-12-04 context-bloat pass).
#
# Core rules live in .claude/global/CLAUDE.md and load for every session,
# subagent and worker lane. Main-chat rules (talking to the user, delegation,
# decision protocol) live in .claude/global/layers/main-chat.md and are injected
# by cfn-role-layer-inject.sh at SessionStart, except when CFN_ROLE=worker.
#
# Run: bash tests/test-role-layers.sh

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="$REPO_ROOT/.claude/hooks/cfn-role-layer-inject.sh"
CORE="$REPO_ROOT/.claude/global/CLAUDE.md"
LAYER="$REPO_ROOT/.claude/global/layers/main-chat.md"
ENGINES="$REPO_ROOT/.claude/cfn-config/engines.env"

# shellcheck source=../.claude/cfn-scripts/lib/safe-rm.sh
source "$REPO_ROOT/.claude/cfn-scripts/lib/safe-rm.sh" || exit 1  # cfn_safe_rm_tmp
WORK="$(mktemp -d "${TMPDIR:-/tmp}/cfn-role-layers.XXXXXX")" || exit 1
trap 'cfn_safe_rm_tmp "$WORK"' EXIT

PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); echo "ok: $1"; }
bad()  { FAIL=$((FAIL + 1)); echo "FAIL: $1"; }

[ -f "$HOOK" ] && ok "hook exists" || bad "hook missing: $HOOK"
[ -f "$LAYER" ] && ok "main-chat layer exists" || bad "layer missing: $LAYER"

# 1. main chat (no CFN_ROLE): layer text injected, exit 0, no stderr
ERR="$WORK/err"; OUT=$(echo '{"hook_event_name":"SessionStart","source":"startup"}' | env -u CFN_ROLE bash "$HOOK" 2>"$ERR"); RC=$?
[ "$RC" = 0 ] && ok "main: exit 0" || bad "main: exit $RC"
[ ! -s "$ERR" ] && ok "main: no stderr" || bad "main: stderr: $(cat "$ERR")"
case "$OUT" in *"Decision Protocol"*) ok "main: decision protocol injected" ;; *) bad "main: decision protocol missing" ;; esac
case "$OUT" in *"Communication Style"*) ok "main: comms style injected" ;; *) bad "main: comms style missing" ;; esac

# 2. compaction re-fires SessionStart: layer must be injected again
OUT=$(echo '{"hook_event_name":"SessionStart","source":"compact"}' | env -u CFN_ROLE bash "$HOOK" 2>/dev/null)
case "$OUT" in *"Decision Protocol"*) ok "compact: layer re-injected" ;; *) bad "compact: layer missing" ;; esac

# 3. worker lane: nothing injected
OUT=$(echo '{"hook_event_name":"SessionStart","source":"startup"}' | CFN_ROLE=worker bash "$HOOK" 2>/dev/null); RC=$?
[ "$RC" = 0 ] && ok "worker: exit 0" || bad "worker: exit $RC"
[ -z "$OUT" ] && ok "worker: silent" || bad "worker: injected ${#OUT} chars"

# 4. layer file missing: fail open with a one-line pointer, never stderr/exit!=0
TMP="$WORK/copy"; mkdir -p "$TMP/hooks"; cp "$HOOK" "$TMP/hooks/"
OUT=$(echo '{}' | env -u CFN_ROLE bash "$TMP/hooks/cfn-role-layer-inject.sh" 2>"$ERR"); RC=$?
[ "$RC" = 0 ] && ok "missing layer: exit 0" || bad "missing layer: exit $RC"
case "$OUT" in *"main-chat.md"*) ok "missing layer: pointer printed" ;; *) bad "missing layer: no pointer: $OUT" ;; esac

# 5. hook reached through a symlinked hooks dir (how ~/.claude/hooks works)
TMP="$WORK/link"; mkdir -p "$TMP"; ln -s "$REPO_ROOT/.claude/hooks" "$TMP/hooks"
OUT=$(echo '{}' | env -u CFN_ROLE bash "$TMP/hooks/cfn-role-layer-inject.sh" 2>/dev/null)
case "$OUT" in *"Decision Protocol"*) ok "symlinked hooks dir resolves layer" ;; *) bad "symlinked hooks dir: layer not found" ;; esac

# 6. sizes: layer stays under the 10k-char hook-output cap; core stays small
LB=$(wc -c < "$LAYER" 2>/dev/null || echo 0); CB=$(wc -c < "$CORE")
[ "$LB" -gt 0 ] && [ "$LB" -lt 9500 ] && ok "layer size $LB < 9500" || bad "layer size $LB (cap 9500)"
[ "$CB" -lt 8000 ] && ok "core size $CB < 8000" || bad "core size $CB (cap 8000)"

# 7. core keeps every safety rule; main-chat-only rules moved out
for h in "Test Database Safety" "Provider Ban" "Security" "Git Workflow" "Test Output Capture" "Worker and Subagent Contract"; do
  grep -q "$h" "$CORE" && ok "core has: $h" || bad "core missing: $h"
done
for h in "Communication Style" "Decision Protocol" "Agent Usage" "Owner Stance"; do
  grep -q "$h" "$CORE" && bad "core still has main-chat section: $h" || ok "core dropped: $h"
done

# 8. engines: every claude-CLI worker engine marks itself a worker
for e in claude-sub claude-haiku glm glm-open; do
  row=$(grep -E "^$e \| " "$ENGINES" | head -1)
  set_field=$(printf '%s' "$row" | awk -F'|' '{v=$4; gsub(/^ +| +$/, "", v); print v}')
  case ",$set_field," in *",CFN_ROLE=worker,"*) ok "engine $e sets CFN_ROLE=worker" ;; *) bad "engine $e set field: '$set_field'" ;; esac
done

echo
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
