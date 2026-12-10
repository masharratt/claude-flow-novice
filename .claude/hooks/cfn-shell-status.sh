#!/usr/bin/env bash
# UserPromptSubmit hook: surface shell-watchdog state at the start of every
# user turn. Catches the exact failure the watchdog exists for: a background
# shell finished while the session was idle and its completion notification
# was missed. Reporting a dead-unwatched shell is its acknowledgement; the row
# is dropped. Live services are reported once, then left alone (scope
# decision: only finite task shells get the 15-min check loop).
set -u
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$DIR/cfn-shell-watch-common.sh"

INPUT=$(cat)
SESSION=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null)
[ -n "$SESSION" ] && [ "$SESSION" != "null" ] || exit 0

LEDGER=$(sw_ledger "$SESSION")
[ -f "$LEDGER" ] || exit 0

NOW=$(date +%s)
ROWS=$(cat "$LEDGER")
KEEP=""
LINES=""
RUN_LINES=""
RUN_PIDS=""
COUNT=0
while IFS=$'\t' read -r pid started kind cmd; do
  [ -n "${pid:-}" ] || continue
  MARKER=$(sw_marker "$SESSION" "$pid")
  MINS=$(( (NOW - started) / 60 ))
  if sw_alive "$pid"; then
    if [ "$kind" = "service" ]; then
      # Reported once = health-checked once; then left alone by design.
      [ "$COUNT" -lt 10 ] && LINES="${LINES}- SERVICE (checked once, left alone): pid $pid, ${MINS}m: $cmd"$'\n'
      COUNT=$((COUNT + 1))
      continue # drop row
    fi
    if [ -f "$MARKER" ]; then
      [ "$COUNT" -lt 10 ] && RUN_LINES="${RUN_LINES}- RUNNING (check armed): pid $pid, ${MINS}m: $cmd"$'\n'
    else
      [ "$COUNT" -lt 10 ] && RUN_LINES="${RUN_LINES}- RUNNING unwatched: pid $pid, ${MINS}m: $cmd. Arm the 15-min CronCreate check or collect before going idle."$'\n'
    fi
    RUN_PIDS="${RUN_PIDS}$pid "
    KEEP="$KEEP$pid"$'\t'"$started"$'\t'"$kind"$'\t'"$cmd"$'\n'
  else
    if [ ! -f "$MARKER" ]; then
      # Finished without acknowledgement: the missed-completion case.
      [ "$COUNT" -lt 10 ] && LINES="${LINES}- FINISHED (completion may have been missed): pid $pid: $cmd. Read its output now (BashOutput or the task output file)."$'\n'
    fi
    COUNT=$((COUNT + 1))
    rm -f "$MARKER"
    continue # drop row (reported = acknowledged)
  fi
  COUNT=$((COUNT + 1))
done <<< "$ROWS"

printf '%s' "$KEEP" > "$LEDGER"

# RUNNING rows repeat every turn; speak only when the running pid set changed since the
# last emit for this session, or 30+ min passed. FINISHED / SERVICE rows are one-shot
# (their row is dropped above), so they always emit, RUNNING rows riding along.
# State: <ledger-dir>/<session>.status = "<pid-set-hash> <last-emit-epoch>".
STATE="${LEDGER%.tsv}.status"
SET_HASH=$(printf '%s' "$RUN_PIDS" | tr ' ' '\n' | sort | cksum | cut -d' ' -f1)
[ -n "$RUN_PIDS" ] || SET_HASH="none"
LAST_HASH=""; LAST_EMIT=0
[ -f "$STATE" ] && read -r LAST_HASH LAST_EMIT < "$STATE" 2>/dev/null
case "$LAST_EMIT" in ''|*[!0-9]*) LAST_EMIT=0 ;; esac
RUN_EMIT=0
if [ -n "$RUN_LINES" ]; then
  if [ "$SET_HASH" != "$LAST_HASH" ] || [ $((NOW - LAST_EMIT)) -ge 1800 ]; then RUN_EMIT=1; fi
fi
if [ -n "$LINES" ] || [ "$RUN_EMIT" = 1 ]; then
  LINES="${RUN_LINES}${LINES}"
  LAST_EMIT=$NOW
else
  LINES=""
fi
printf '%s %s\n' "$SET_HASH" "$LAST_EMIT" > "$STATE" 2>/dev/null || true

if [ -n "$LINES" ]; then
  CTXT="CFN shell watchdog status:"$'\n'"$LINES"
  jq -cn --arg c "$CTXT" '{hookSpecificOutput: {hookEventName: "UserPromptSubmit", additionalContext: $c}}'
fi
exit 0
