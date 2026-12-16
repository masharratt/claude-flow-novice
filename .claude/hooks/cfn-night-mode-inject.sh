#!/usr/bin/env bash
# Night mode context injection.
# Registered under SessionStart AND UserPromptSubmit; branches on payload shape:
#   hook_event_name present -> trust it
#   else .prompt present     -> UserPromptSubmit
#   else                     -> SessionStart
#
# Flag ON  + SessionStart: plain stdout = "NIGHT MODE ACTIVE (since <ts>). Full contract:"
#                          + SKILL.md body read at runtime, frontmatter stripped.
#                          (SessionStart re-fires on resume AND compaction.)
# Flag ON  + UserPromptSubmit: JSON hookSpecificOutput.additionalContext (~60-token reminder),
#                          first prompt per session_id only (and the same for the review reminder).
# Flag OFF + pending-review marker: review reminder in the event-correct shape
#                                   (plain text for SessionStart, JSON for UserPromptSubmit).
#                                   Never in worker lanes (CFN_ROLE=worker).
# Flag OFF + no marker: silent. jq missing: fail-open exit 0.
set -uo pipefail

command -v jq >/dev/null 2>&1 || exit 0

BASE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKILL_MD="$BASE/skills/cfn-night-mode/SKILL.md"
NIGHT_DIR="${CFN_NIGHT_MODE_DIR:-$HOME/.claude}"
FLAG="$NIGHT_DIR/.night-mode-active"
PENDING="$NIGHT_DIR/.night-mode-pending-review"

INPUT=$(cat)

EVENT=$(printf '%s' "$INPUT" | jq -r '.hook_event_name // empty' 2>/dev/null)
if [ -z "$EVENT" ]; then
    if printf '%s' "$INPUT" | jq -e 'has("prompt")' >/dev/null 2>&1; then
        EVENT="UserPromptSubmit"
    else
        EVENT="SessionStart"
    fi
fi

FLAG_TS=""
[ -f "$FLAG" ] && FLAG_TS=$(cat "$FLAG")

emit_ups(){ # emit_ups <context-text> -> valid UserPromptSubmit JSON via jq -n
    jq -n --arg ctx "$1" \
        '{hookSpecificOutput:{hookEventName:"UserPromptSubmit",additionalContext:$ctx}}'
}

# Once per session: the UserPromptSubmit text speaks on the first prompt only.
# State file ups-<session_id> under the cache dir; no session_id -> always speak.
# Returns 0 when the caller may speak (and records it), 1 when already spoken.
# $1 = key "<kind>-<cksum of flag/marker contents>": night mode re-armed (new flag
# timestamp) or a new pending-review marker speaks again; kinds never share state.
ups_first_prompt(){
    local sid state_dir key
    key="$1"
    sid=$(printf '%s' "$INPUT" | jq -rj '.session_id // empty' 2>/dev/null | tr -c 'A-Za-z0-9._-' '_')
    [ -n "$sid" ] || return 0
    state_dir="${XDG_CACHE_HOME:-$HOME/.cache}/cfn-night-mode"
    [ -f "$state_dir/ups-$sid-$key" ] && return 1
    { mkdir -p "$state_dir" && : > "$state_dir/ups-$sid-$key"; } 2>/dev/null || true
    return 0
}

skill_body(){
    # strip YAML frontmatter, then leading blank lines
    awk 'NR==1 && $0=="---" {fm=1; next}
         fm==1   && /^---[[:space:]]*$/ {fm=0; next}
         fm==1 {next}
         {print}' "$SKILL_MD" 2>/dev/null | awk 'NF && !started {started=1} started {print}'
}

if [ -n "$FLAG_TS" ]; then
    case "$EVENT" in
        SessionStart)
            BODY="$(skill_body)"
            if [ -z "$(printf '%s' "$BODY" | tr -d '[:space:]')" ]; then
                # cfn: fallback paragraph if SKILL.md moved/renamed; upgrade trigger = skill path change
                BODY="(night-mode contract file missing; core rules: no AskUserQuestion, no plan stalls, choose the most conservative reversible option, never widen scope, defer destructive ops as blocking proposed decisions, log every decision under slug night-<date>, commit finished work; git push only to the project's night-mode-push-allow list (plain fast-forward), never force, delete or rewrite.)"
            fi
            printf 'NIGHT MODE ACTIVE (since %s). Full contract:\n\n%s\n' "$FLAG_TS" "$BODY"
            ;;
        *)
            REMINDER=$(printf 'Night mode is ON: no AskUserQuestion, no plan stalls; no user is awake to answer. Decide with the most conservative reversible option; never widen scope. Never execute destructive ops: DB DELETE/DROP/TRUNCATE, deploys, unlisted git push, force/reset/clean, credential changes, new Anthropic provider calls. Defer those as blocking proposed decisions instead. Log every choice now with decision-log record.sh (slug night-%s) and continue. Commit finished work; git push only to the night-mode-push-allow list of the project (plain fast-forward), never force, delete or rewrite. Full contract was injected at session start.' "$(date +%F)")
            ups_first_prompt "night-$(printf '%s' "$FLAG_TS" | cksum | cut -d' ' -f1)" && emit_ups "$REMINDER"
            ;;
    esac
    exit 0
fi

# flag off: only the pending-review reminder may speak, and only in a main session: the report is the user's
if [ -f "$PENDING" ] && [ "${CFN_ROLE:-}" != worker ]; then
    MARKER_TS="$(cat "$PENDING" 2>/dev/null || echo unknown)"
    PRE='Night mode ended ('
    MID=') so decisions await review: run bash $HOME/.claude/skills/cfn-night-mode/night-mode.sh report to see what was decided overnight. Show it to the user; run report --ack only when the user says they have reviewed it, never on your own.'
    REMINDER="${PRE}${MARKER_TS}${MID}"
    case "$EVENT" in
        SessionStart) printf '%s\n' "$REMINDER" ;;
        *)            ups_first_prompt "review-$(printf '%s' "$MARKER_TS" | cksum | cut -d' ' -f1)" && emit_ups "$REMINDER" ;;
    esac
fi

exit 0
