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
# Silent no-op unless CFN_LANE_OWNER is set or CFN_ROLE=worker. Never fails the turn.
set -u
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
payload=$(cat 2>/dev/null) || payload=""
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
