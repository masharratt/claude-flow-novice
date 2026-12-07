#!/usr/bin/env bash
# agy-hook.sh: Antigravity CLI (agy, gemini lanes) hooks.json handler -> agent status.
# agy reads a hook's stdout as its decision: "{}" from a PreToolUse hook DENIES
# the tool (measured live, agy 1.5.25), empty stdout fails open. So this script
# never writes to stdout.
#   SessionStart / PreInvocation / PostToolUse -> working
#   PreToolUse ask_question -> waiting (question); a handoff-file path -> handoff flag
#   Stop NO_TOOL_CALL | TERMINAL_STEP_TYPE | INJECTED_RESPONSE -> done | waiting | stuck
#     by the last model response in transcriptPath
#   Stop ERROR | MAX_* -> stuck; USER_CANCELED -> waiting
# agy has no permission-prompt or session-end event: permission waits show up as
# stuck-by-silence and a closed pane as ended (cfn-agent-status check).
set -u
exec >/dev/null
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
payload=$(cat 2>/dev/null) || payload=""
# shellcheck source=../lib/status.sh
. "$SELF_DIR/../lib/status.sh" || exit 0
as_gate || exit 0
as_init || exit 0

eval "$(jq -r '@sh "EV=\(.hookEventName // "") CID=\(.conversationId // "") CWD=\(.cwd // "")
  TOOL=\(.toolCall.name // "") TR=\(.terminationReason // "") ERR=\(.error // "")
  TPATH=\(.transcriptPath // "") INV=\(.invocationNum // "")
  ARGSTR=\([.toolCall.args // {} | to_entries[] | select(.key != "toolSummary") | .value | select(type == "string")] | join(" | "))"' <<<"$payload" 2>/dev/null)" || exit 0
[ -n "${EV:-}" ] || exit 0
session=$(as_session_name gemini "$CID")
CWD="${CWD:-$PWD}"

case "$EV" in
  SessionStart) as_transition gemini "$session" working "" "$CWD" ;;
  PreInvocation)
    if [ "$INV" = 0 ]; then AS_CLEAR_HANDOFF=1 as_transition gemini "$session" working "" "$CWD"
    else as_transition gemini "$session" working "" "$CWD"; fi ;;
  PreToolUse)
    case "$TOOL" in
      ask_question) as_transition gemini "$session" waiting "${ARGSTR:-question open}" "$CWD" ;;
      *)
        if printf '%s\n' "$ARGSTR" | tr '|' '\n' | sed 's/^ *//; s/ *$//' | grep -Eq -- "$AS_HANDOFF_RE"; then
          AS_SET_HANDOFF=1 as_transition gemini "$session" working "" "$CWD"
        else
          as_transition gemini "$session" working "" "$CWD"
        fi ;;
    esac ;;
  PostToolUse) as_transition gemini "$session" working "" "$CWD" ;;
  Stop)
    case "$TR" in
      ERROR|MAX_*) as_transition gemini "$session" stuck "$TR${ERR:+: $ERR}" "$CWD" ;;
      USER_CANCELED) as_transition gemini "$session" waiting "cancelled by user" "$CWD" ;;
      *)
        if [ -n "$ERR" ]; then as_transition gemini "$session" stuck "$TR: $ERR" "$CWD"
        else
          ho=0; [ "$(as_field "$session" .turn_handoff)" = true ] && ho=1
          as_classify "$(as_last_agy_message "$TPATH")" "$ho"
          as_transition gemini "$session" "$AS_C_STATE" "$AS_C_DETAIL" "$CWD"
        fi ;;
    esac ;;
esac
exit 0
