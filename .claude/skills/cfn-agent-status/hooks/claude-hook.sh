#!/usr/bin/env bash
# claude-hook.sh: Claude Code hook (claude and glm lanes; codex with its
# Claude-shaped hooks.json and CFN_AGENT_ENGINE=codex) -> agent status.
# One script for every event; the payload's hook_event_name picks the branch:
#   UserPromptSubmit / PreToolUse / PostToolUse -> working
#   PreToolUse AskUserQuestion | ExitPlanMode  -> waiting (question / plan approval)
#   Notification permission_prompt | elicitation_dialog -> waiting; idle_prompt ->
#     waiting only when the lane was not already parked; an error banner -> stuck
#   Stop -> done | waiting | stuck by the last assistant message
#   StopFailure -> stuck; SessionEnd -> ended
# UserPromptSubmit / PreToolUse / PostToolUse(Failure) hand off to a detached copy of
# this script and return at once (CFN_AS_DETACHED=1 marks the copy; CFN_AGENT_STATUS_SYNC=1
# keeps everything inline for tests).
# Silent no-op unless CFN_LANE_OWNER is set or CFN_ROLE=worker. Never fails the turn.
set -u
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
payload=$(cat 2>/dev/null) || payload=""

# Fast path, before status.sh and jq: ungated calls exit here; hot events re-run this
# script detached so a slow status write (load, lock, disk) never delays or refuses a
# tool call. AS_EVENT_EPOCH carries the event time so as_transition can drop a late
# "working" write that a newer Stop already superseded.
{ [ -n "${CFN_LANE_OWNER:-}" ] || [ "${CFN_ROLE:-}" = worker ]; } || exit 0
if [ "${CFN_AS_DETACHED:-0}" != 1 ] && [ "${CFN_AGENT_STATUS_SYNC:-0}" != 1 ] \
  && [[ "$payload" =~ \"hook_event_name\"[[:space:]]*:[[:space:]]*\"([A-Za-z]+)\" ]]; then
  case "${BASH_REMATCH[1]}" in
    UserPromptSubmit|PreToolUse|PostToolUse|PostToolUseFailure)
      if [[ "${CFN_AGENT_STATUS_NOW:-}" =~ ^[0-9]+$ ]]; then ev_epoch="$CFN_AGENT_STATUS_NOW"; else ev_epoch=$(date +%s); fi
      launcher=(nohup); command -v setsid >/dev/null 2>&1 && launcher=(setsid)
      printf '%s' "$payload" | CFN_AS_DETACHED=1 AS_EVENT_EPOCH="$ev_epoch" \
        "${launcher[@]}" bash "${BASH_SOURCE[0]}" >/dev/null 2>&1 &
      exit 0 ;;
  esac
fi
# shellcheck source=../lib/status.sh
. "$SELF_DIR/../lib/status.sh" || exit 0
as_gate || exit 0
as_init || exit 0

eval "$(jq -r '@sh "EV=\(.hook_event_name // "") SID=\(.session_id // "") CWD=\(.cwd // "")
  TOOL=\(.tool_name // "") NTYPE=\(.notification_type // "") NMSG=\(.message // "")
  LAST=\(.last_assistant_message // "") TPATH=\(.transcript_path // "")
  ERR=\((.error // "") | tostring) ERRD=\((.error_details // "") | tostring) REASON=\(.reason // "")
  QUESTION=\([.tool_input.questions[]?.question // empty] | join(" | "))
  PLAN=\(.tool_input.plan // "")
  FPATH=\(.tool_input.file_path // .tool_input.notebook_path // "")"' <<<"$payload" 2>/dev/null)" || exit 0
[ -n "${EV:-}" ] || exit 0

engine="${CFN_AGENT_ENGINE:-}"
if [ -z "$engine" ]; then
  case "${ANTHROPIC_BASE_URL:-}" in *z.ai*|*bigmodel*) engine=glm ;; *) engine=claude ;; esac
fi
session=$(as_session_name "$engine" "$SID")
CWD="${CWD:-$PWD}"
cur=$(as_field "$session" .state)

case "$EV" in
  UserPromptSubmit)
    AS_CLEAR_HANDOFF=1 as_transition "$engine" "$session" working "" "$CWD" ;;
  PreToolUse)
    case "$TOOL" in
      AskUserQuestion) as_transition "$engine" "$session" waiting "${QUESTION:-question open}" "$CWD" ;;
      ExitPlanMode) as_transition "$engine" "$session" waiting "plan approval: $PLAN" "$CWD" ;;
      *)
        if [ -n "$FPATH" ] && printf '%s\n' "$FPATH" | grep -Eq -- "$AS_HANDOFF_RE"; then
          AS_SET_HANDOFF=1 as_transition "$engine" "$session" working "" "$CWD"
        else
          as_transition "$engine" "$session" working "" "$CWD"
        fi ;;
    esac ;;
  PostToolUse|PostToolUseFailure)
    as_transition "$engine" "$session" working "" "$CWD" ;;
  Notification)
    if [ -n "$NMSG" ] && printf '%s\n' "$NMSG" | grep -Eq -- "$AS_ERROR_RE"; then
      as_transition "$engine" "$session" stuck "$NMSG" "$CWD"
    else
      case "$NTYPE" in
        permission_prompt|elicitation_dialog)
          as_transition "$engine" "$session" waiting "$NMSG" "$CWD" ;;
        idle_prompt)
          case "$cur" in waiting|'done'|stuck|ended) ;; *) as_transition "$engine" "$session" waiting "idle: $NMSG" "$CWD" ;; esac ;;
      esac
    fi ;;
  Stop)
    [ -n "$LAST" ] || LAST=$(as_last_claude_message "$TPATH")
    ho=0; [ "$(as_field "$session" .turn_handoff)" = true ] && ho=1
    as_classify "$LAST" "$ho"
    as_transition "$engine" "$session" "$AS_C_STATE" "$AS_C_DETAIL" "$CWD" ;;
  StopFailure)
    as_transition "$engine" "$session" stuck "error: $ERR${ERRD:+ ($ERRD)}" "$CWD" ;;
  SessionEnd)
    as_transition "$engine" "$session" ended "session ended${REASON:+ ($REASON)}" "$CWD" ;;
esac
exit 0
