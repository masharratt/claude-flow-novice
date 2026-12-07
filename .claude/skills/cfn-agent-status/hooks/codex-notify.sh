#!/usr/bin/env bash
# codex-notify.sh: Codex notify hook -> agent status.
#   codex-notify.sh [--chain PROG] NAME JSON
# Codex calls its notify program after every turn with one JSON argument. An
# agent-turn-complete is classified by last-assistant-message (done | waiting |
# stuck); other types are ignored. Codex takes ONE notify program, so a lane
# launched through cfn-mailbox's codex-mail.sh passes --chain codex-mail.sh and
# this script hands the same arguments on (codex-mail.sh --notify NAME JSON keeps
# the mailbox idle state). CFN_AGENT_STATUS_CODEX_CHAIN is the same as --chain.
# Start of turn -> working comes from codex's hooks.json (UserPromptSubmit) via
# claude-hook.sh with CFN_AGENT_ENGINE=codex (SKILL.md).
set -u
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
chain="${CFN_AGENT_STATUS_CODEX_CHAIN:-}"
if [ "${1:-}" = --chain ]; then chain="${2:-}"; shift 2; fi
name="${1:-}" payload="${2:-}"

report() {
  # shellcheck source=../lib/status.sh
  . "$SELF_DIR/../lib/status.sh" || return 0
  as_gate || return 0
  as_init || return 0
  local type msg cwd session
  type=$(jq -r '.type // ""' <<<"$payload" 2>/dev/null)
  [ "$type" = agent-turn-complete ] || return 0
  msg=$(jq -r '."last-assistant-message" // ""' <<<"$payload" 2>/dev/null)
  cwd=$(jq -r '.cwd // ""' <<<"$payload" 2>/dev/null)
  if as_valid_name "$name"; then session="$name"
  else session=$(as_session_name codex "$(jq -r '."thread-id" // ""' <<<"$payload" 2>/dev/null)"); fi
  as_classify "$msg" "$([ "$(as_field "$session" .turn_handoff)" = true ] && echo 1 || echo 0)"
  as_transition codex "$session" "$AS_C_STATE" "$AS_C_DETAIL" "${cwd:-$PWD}"
}
report
if [ -n "$chain" ] && [ -f "$chain" ]; then exec bash "$chain" --notify "$name" "$payload"; fi
exit 0
