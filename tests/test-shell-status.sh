#!/usr/bin/env bash
# cfn-shell-status.sh (UserPromptSubmit): RUNNING-only status is emitted when the set of
# running pids changed since the last emit for the session, or 10+ min passed.
# FINISHED / SERVICE rows are one-shot news and always emit.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="$HERE/.claude/hooks/cfn-shell-status.sh"
. "$HERE/.claude/cfn-scripts/lib/safe-rm.sh"
WORK="$(mktemp -d /tmp/cfn-shell-status-test.XXXXXX)" || exit 1
export CFN_SHELL_WATCH_DIR="$WORK/watch"
SID="stat$$"
PASS=0; FAIL=0
PIDS=()
cleanup(){ for p in "${PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done; cfn_safe_rm_tmp "$WORK"; }
trap cleanup EXIT
ok(){ PASS=$((PASS+1)); echo "  ok: $1"; }
no(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 || { echo "FATAL: jq missing"; exit 1; }

mkdir -p "$CFN_SHELL_WATCH_DIR"
LEDGER="$CFN_SHELL_WATCH_DIR/$SID.tsv"
STATE="$CFN_SHELL_WATCH_DIR/$SID.status"
run(){ printf '{"session_id":"%s","hook_event_name":"UserPromptSubmit","prompt":"x"}' "${1:-$SID}" | bash "$HOOK" 2>/dev/null; }
spawn(){ sleep 300 & PIDS+=("$!"); SPAWNED=$!; }
row(){ printf '%s\t%s\ttask\tsleep 300\n' "$1" "$(date +%s)" >> "$LEDGER"; }

spawn; P1=$SPAWNED; row "$P1"
OUT1=$(run)
printf '%s' "$OUT1" | grep -q "RUNNING" && ok "first call with a running shell emits" || no "first emit (out=$OUT1)"
OUT2=$(run)
[ -z "$OUT2" ] && ok "unchanged set is silent" || no "unchanged set spoke ($OUT2)"
OUT2B=$(run)
[ -z "$OUT2B" ] && ok "still silent on third prompt" || no "third prompt spoke ($OUT2B)"

spawn; P2=$SPAWNED; row "$P2"
OUT3=$(run)
{ printf '%s' "$OUT3" | grep -q "pid $P2"; } && ok "new running pid re-emits" || no "changed set silent (out=$OUT3)"

# age the last emit past 10 minutes -> re-emit even though the set is unchanged
[ -f "$STATE" ] || no "state file missing at $STATE"
read -r H E < "$STATE"
# 9 min: still silent; 11 min: re-emits (window is 10 min so a compaction cannot hide it long)
printf '%s %s\n' "$H" "$(( $(date +%s) - 9*60 ))" > "$STATE"
OUT3B=$(run)
[ -z "$OUT3B" ] && ok "silent at 9 min" || no "spoke at 9 min ($OUT3B)"
printf '%s %s\n' "$H" "$(( $(date +%s) - 11*60 ))" > "$STATE"
OUT4=$(run)
printf '%s' "$OUT4" | grep -q "RUNNING" && ok "re-emits after 10 min window" || no "no re-emit after 10 min (out=$OUT4)"
OUT4B=$(run)
[ -z "$OUT4B" ] && ok "silent again right after the timed re-emit" || no "timed re-emit not recorded ($OUT4B)"

# finished unwatched shell is news: always emits even if the running set is unchanged
kill "$P2" 2>/dev/null; wait "$P2" 2>/dev/null
OUT5=$(run)
printf '%s' "$OUT5" | grep -q "FINISHED" && ok "finished shell emits" || no "finished silent (out=$OUT5)"

# other session has its own state
printf '%s\t%s\ttask\tsleep 300\n' "$P1" "$(date +%s)" > "$CFN_SHELL_WATCH_DIR/other.tsv"
OUTO=$(run other)
printf '%s' "$OUTO" | grep -q "RUNNING" && ok "other session speaks independently" || no "other session silent"

# fail open: garbage input exits 0 silently
GARB=$(printf 'not json' | bash "$HOOK" 2>&1); GRC=$?
{ [ "$GRC" = 0 ] && [ -z "$GARB" ]; } && ok "garbage input: exit 0, silent" || no "garbage rc=$GRC out=$GARB"

echo "----"; echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
