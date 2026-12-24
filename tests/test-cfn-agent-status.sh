#!/usr/bin/env bash
# tests/test-cfn-agent-status.sh
# cfn-agent-status: agents report their own state through session hooks.
# Offline: fake hook payloads per engine (claude, glm, codex, gemini/agy), a fake
# mailbox.sh and a fake cfn-tasks record their argv; the status dir is a temp dir.
set -uo pipefail
PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SKILL="$PROJECT_ROOT/.claude/skills/cfn-agent-status"
CLI="$SKILL/cli/cfn-agent-status"
H_CLAUDE="$SKILL/hooks/claude-hook.sh"
H_CODEX="$SKILL/hooks/codex-notify.sh"
H_AGY="$SKILL/hooks/agy-hook.sh"

# shellcheck source=../.claude/cfn-scripts/lib/safe-rm.sh
source "$PROJECT_ROOT/.claude/cfn-scripts/lib/safe-rm.sh"
TEST_TMP=$(mktemp -d "${TMPDIR:-/tmp}/agent-status.XXXXXX") || exit 1
TEST_TMP=$(cd -P "$TEST_TMP" && pwd -P) || exit 1
trap 'cfn_safe_rm_tmp "$TEST_TMP"' EXIT

PASS=0 FAIL=0
pass() { PASS=$((PASS + 1)); echo "  ok   $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; [ -n "${2:-}" ] && echo "       $2"; }
check_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected [$3] got [$2]"; fi; }
check_has() { case "$2" in *"$3"*) pass "$1" ;; *) fail "$1" "missing [$3] in [$2]" ;; esac; }
check_lacks() { case "$2" in *"$3"*) fail "$1" "unexpected [$3] in [$2]" ;; *) pass "$1" ;; esac; }

BIN="$TEST_TMP/bin"; mkdir -p "$BIN"
MAIL_LOG="$TEST_TMP/mail.log"; TASK_LOG="$TEST_TMP/tasks.log"; CHAIN_LOG="$TEST_TMP/chain.log"
cat > "$BIN/mailbox.sh" <<EOF
#!/usr/bin/env bash
[ -n "\${FAKE_MAIL_SLEEP:-}" ] && sleep "\$FAKE_MAIL_SLEEP"
{ printf 'MAIL session=%s' "\${MAILBOX_SESSION:-}"; for a in "\$@"; do printf ' [%s]' "\${a//$'\\n'/ | }"; done; echo; } >> "$MAIL_LOG"
EOF
cat > "$BIN/cfn-tasks" <<EOF
#!/usr/bin/env bash
echo "TASKS \$*" >> "$TASK_LOG"
EOF
cat > "$BIN/codex-mail.sh" <<EOF
#!/usr/bin/env bash
echo "CHAIN \$*" >> "$CHAIN_LOG"
EOF
# fake tmux: a pane listed in $TEST_TMP/live-panes answers (alive); anything else fails.
cat > "$BIN/tmux" <<EOF
#!/usr/bin/env bash
pane=""; while [ \$# -gt 0 ]; do [ "\$1" = -t ] && pane="\$2"; shift; done
grep -qxF -- "\$pane" "$TEST_TMP/live-panes" 2>/dev/null && { echo 0; exit 0; }
exit 1
EOF
chmod +x "$BIN"/*
: > "$TEST_TMP/live-panes"

export CFN_AGENT_STATUS_DIR="$TEST_TMP/status"
export CFN_AGENT_STATUS_MAILBOX="$BIN/mailbox.sh"
export CFN_AGENT_STATUS_TASKS="$BIN/cfn-tasks"
export CFN_AGENT_STATUS_MAIL_OWNER=michael
export CFN_AGENT_STATUS_SYNC=1
export CFN_AGENT_STATUS_POLICY="$TEST_TMP/no-policy.env"
export PATH="$BIN:$PATH"
unset CFN_LANE_OWNER CFN_TASK_ID CFN_ROLE MAILBOX_SESSION TMUX TMUX_PANE ANTHROPIC_BASE_URL CFN_AGENT_ENGINE CFN_AGENT_STATUS_NOW
NOW=1800000000
SD="$CFN_AGENT_STATUS_DIR"

# run_hook HOOK JSON [ENV...]: one hook call with the clock at $NOW.
run_hook() { local h="$1" p="$2"; shift 2; printf '%s' "$p" | env CFN_AGENT_STATUS_NOW="$NOW" "$@" bash "$h"; }
field() { jq -r "$2" "$SD/$1.json" 2>/dev/null; }
mails() { if [ -f "$MAIL_LOG" ]; then wc -l < "$MAIL_LOG" | tr -d ' '; else echo 0; fi; }
LANE=(MAILBOX_SESSION=lane-a CFN_LANE_OWNER=michael/s/boss)

echo "== gate"
run_hook "$H_CLAUDE" '{"hook_event_name":"UserPromptSubmit","session_id":"s1","cwd":"/tmp","prompt":"hi"}' MAILBOX_SESSION=lane-z
check_eq "no owner and no worker role: hook writes nothing" "$(find "$SD" -name '*.json' 2>/dev/null | wc -l | tr -d ' ')" "0"

echo "== claude: working, waiting (AskUserQuestion), dedupe"
run_hook "$H_CLAUDE" '{"hook_event_name":"UserPromptSubmit","session_id":"s1","cwd":"/tmp","prompt":"go"}' "${LANE[@]}"
check_eq "UserPromptSubmit -> working" "$(field lane-a .state)" "working"
check_eq "engine claude" "$(field lane-a .engine)" "claude"
check_eq "owner from env" "$(field lane-a .owner)" "michael/s/boss"
check_eq "owner_source env" "$(field lane-a .owner_source)" "env"
check_eq "schema v1" "$(field lane-a .v)" "1"
check_eq "seq starts at 1" "$(field lane-a .seq)" "1"
check_eq "session name from MAILBOX_SESSION" "$(field lane-a .session)" "lane-a"
check_eq "no mail for working" "$(mails)" "0"

ASK='{"hook_event_name":"PreToolUse","session_id":"s1","cwd":"/tmp","tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Ship to staging or prod?","options":[]}]}}'
run_hook "$H_CLAUDE" "$ASK" "${LANE[@]}"
check_eq "AskUserQuestion -> waiting" "$(field lane-a .state)" "waiting"
check_eq "detail is the question" "$(field lane-a .detail)" "Ship to staging or prod?"
check_eq "one mail" "$(mails)" "1"
m=$(cat "$MAIL_LOG" 2>/dev/null)
check_has "mail to owner" "$m" "[send] [michael/s/boss]"
check_has "waiting mails kind ask" "$m" "[--kind] [ask]"
check_has "mail body names session" "$m" "session: lane-a"
check_has "mail body names state" "$m" "state: waiting"
check_has "mail body has answer command" "$m" "answer: "
check_has "mail signed as the lane" "$m" "session=lane-a"
check_eq "events.jsonl has two lines" "$(wc -l < "$SD/events.jsonl" 2>/dev/null | tr -d ' ')" "2"
NOW=$((NOW + 300))
run_hook "$H_CLAUDE" "$ASK" "${LANE[@]}"
check_eq "same question again: no second mail (dedupe)" "$(mails)" "1"

echo "== claude: back to working, done by marker, flap guard"
NOW=$((NOW + 10))
run_hook "$H_CLAUDE" '{"hook_event_name":"PreToolUse","session_id":"s1","cwd":"/tmp","tool_name":"Bash","tool_input":{"command":"ls"}}' "${LANE[@]}"
check_eq "PreToolUse Bash -> working" "$(field lane-a .state)" "working"
check_eq "working mails nothing" "$(mails)" "1"
NOW=$((NOW + 300))
run_hook "$H_CLAUDE" '{"hook_event_name":"Stop","session_id":"s1","cwd":"/tmp","last_assistant_message":"All 12 tests pass.\nREADY"}' "${LANE[@]}"
check_eq "Stop with READY -> done" "$(field lane-a .state)" "done"
check_eq "done mailed" "$(mails)" "2"
check_has "done mails kind fyi" "$(tail -n 1 "$MAIL_LOG" 2>/dev/null)" "[--kind] [fyi]"
NOW=$((NOW + 20))
run_hook "$H_CLAUDE" '{"hook_event_name":"Notification","session_id":"s1","cwd":"/tmp","notification_type":"permission_prompt","message":"Claude needs your permission to use Bash"}' "${LANE[@]}"
check_eq "permission_prompt -> waiting" "$(field lane-a .state)" "waiting"
check_eq "permission ask is the detail" "$(field lane-a .detail)" "Claude needs your permission to use Bash"
check_eq "flap guard: no mail within 60 s of the last" "$(mails)" "2"
check_has "suppressed mail logged in events" "$(tail -n 1 "$SD/events.jsonl" 2>/dev/null)" '"mail":"suppressed-flap"'

echo "== claude: Stop reads transcript tail; question / no question"
TR="$TEST_TMP/transcript.jsonl"
printf '%s\n' '{"type":"user","message":{"role":"user","content":"go"}}' \
  '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"I found two options.\nShould I proceed with option B?"}]}}' > "$TR"
NOW=$((NOW + 100))
run_hook "$H_CLAUDE" "{\"hook_event_name\":\"Stop\",\"session_id\":\"s1\",\"cwd\":\"/tmp\",\"transcript_path\":\"$TR\"}" "${LANE[@]}"
check_eq "question at turn end -> waiting" "$(field lane-a .state)" "waiting"
check_eq "detail is the question line" "$(field lane-a .detail)" "Should I proceed with option B?"
NOW=$((NOW + 100))
run_hook "$H_CLAUDE" '{"hook_event_name":"Stop","session_id":"s1","cwd":"/tmp","last_assistant_message":"Edited three files."}' "${LANE[@]}"
check_eq "no marker no question -> waiting" "$(field lane-a .state)" "waiting"
check_eq "detail says turn ended" "$(field lane-a .detail)" "turn ended, no question"
NOW=$((NOW + 100))
run_hook "$H_CLAUDE" '{"hook_event_name":"Stop","session_id":"s1","cwd":"/tmp","last_assistant_message":"Review done.\nVerdict: FAIL (2 blockers)"}' "${LANE[@]}"
check_eq "verdict line -> done" "$(field lane-a .state)" "done"

echo "== claude: handoff file, idle after done, stuck, ended"
NOW=$((NOW + 100))
run_hook "$H_CLAUDE" '{"hook_event_name":"UserPromptSubmit","session_id":"s1","cwd":"/tmp","prompt":"next"}' "${LANE[@]}"
run_hook "$H_CLAUDE" '{"hook_event_name":"PreToolUse","session_id":"s1","cwd":"/tmp","tool_name":"Write","tool_input":{"file_path":"/r/handoffs/WS01-HANDOFF.md","content":"x"}}' "${LANE[@]}"
NOW=$((NOW + 100))
run_hook "$H_CLAUDE" '{"hook_event_name":"Stop","session_id":"s1","cwd":"/tmp","last_assistant_message":"Wrote it up."}' "${LANE[@]}"
check_eq "handoff file written this turn -> done" "$(field lane-a .state)" "done"
NOW=$((NOW + 100))
run_hook "$H_CLAUDE" '{"hook_event_name":"Notification","session_id":"s1","cwd":"/tmp","notification_type":"idle_prompt","message":"Claude is waiting for your input"}' "${LANE[@]}"
check_eq "idle_prompt after done keeps done" "$(field lane-a .state)" "done"
NOW=$((NOW + 100))
before=$(mails)
run_hook "$H_CLAUDE" '{"hook_event_name":"StopFailure","session_id":"s1","cwd":"/tmp","error":"rate_limit","error_details":"usage limit reached"}' "${LANE[@]}"
check_eq "StopFailure -> stuck" "$(field lane-a .state)" "stuck"
check_has "stuck detail carries the error" "$(field lane-a .detail)" "rate_limit"
check_has "stuck mails kind ask" "$(tail -n 1 "$MAIL_LOG" 2>/dev/null)" "[--kind] [ask]"
check_eq "stuck mailed" "$(mails)" "$((before + 1))"
NOW=$((NOW + 100))
run_hook "$H_CLAUDE" '{"hook_event_name":"Stop","session_id":"s1","cwd":"/tmp","last_assistant_message":"API Error: 529 {\"type\":\"overloaded_error\"}"}' "${LANE[@]}"
check_eq "API Error banner as last message -> stuck" "$(field lane-a .state)" "stuck"
NOW=$((NOW + 100))
run_hook "$H_CLAUDE" '{"hook_event_name":"SessionEnd","session_id":"s1","cwd":"/tmp","reason":"exit"}' "${LANE[@]}"
check_eq "SessionEnd -> ended" "$(field lane-a .state)" "ended"
check_has "ended mails kind fyi" "$(tail -n 1 "$MAIL_LOG" 2>/dev/null)" "[--kind] [fyi]"
check_eq "no temp files left behind" "$(find "$SD" -name '*.tmp*' 2>/dev/null | wc -l | tr -d ' ')" "0"

echo "== glm, fallback owner, task id, tmux pane, session-id name"
run_hook "$H_CLAUDE" '{"hook_event_name":"UserPromptSubmit","session_id":"s2","cwd":"/tmp"}' MAILBOX_SESSION=lane-g CFN_LANE_OWNER=boss ANTHROPIC_BASE_URL=https://api.z.ai/api/anthropic
check_eq "z.ai base url -> engine glm" "$(field lane-g .engine)" "glm"
REPO="$TEST_TMP/proj-x"; mkdir -p "$REPO"; git -C "$REPO" init -q
NOW=$((NOW + 100))
run_hook "$H_CLAUDE" "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"s3\",\"cwd\":\"$REPO\",\"tool_name\":\"AskUserQuestion\",\"tool_input\":{\"questions\":[{\"question\":\"Which DB?\"}]}}" MAILBOX_SESSION=lane-f CFN_ROLE=worker CFN_TASK_ID=T-7 TMUX=/tmp/sockx,123,0 TMUX_PANE=%5
check_eq "fallback owner <project>-master" "$(field lane-f .owner)" "proj-x-master"
check_eq "owner_source fallback" "$(field lane-f .owner_source)" "fallback"
check_has "bare owner mailed as <mail owner>/s/<name>" "$(tail -n 1 "$MAIL_LOG" 2>/dev/null)" "[michael/s/proj-x-master]"
check_eq "task id recorded" "$(field lane-f .task_id)" "T-7"
check_has "cfn-tasks evidence written" "$(cat "$TASK_LOG" 2>/dev/null)" "evidence T-7 agent_state=waiting"
check_eq "tmux socket recorded" "$(field lane-f .tmux.socket)" "/tmp/sockx"
check_eq "tmux pane recorded" "$(field lane-f .tmux.pane)" "%5"
check_has "answer command types into the pane" "$(tail -n 1 "$MAIL_LOG" 2>/dev/null)" "tmux -S /tmp/sockx send-keys -t %5"
check_eq "no task id -> null" "$(field lane-a .task_id)" "null"
check_eq "no tmux -> null" "$(field lane-a .tmux)" "null"
run_hook "$H_CLAUDE" '{"hook_event_name":"UserPromptSubmit","session_id":"abcdef1234567","cwd":"/tmp"}' CFN_LANE_OWNER=boss
check_eq "no MAILBOX_SESSION: name from session id" "$( [ -f "$SD/claude-abcdef12.json" ] && echo yes)" "yes"

echo "== codex notify"
NOW=$((NOW + 100))
env CFN_AGENT_STATUS_NOW="$NOW" CFN_LANE_OWNER=michael/s/boss CFN_AGENT_STATUS_CODEX_CHAIN="$BIN/codex-mail.sh" \
  bash "$H_CODEX" lane-c '{"type":"agent-turn-complete","thread-id":"t1","turn-id":"u1","cwd":"/tmp","input-messages":["go"],"last-assistant-message":"Patch applied.\nHANDOFF: docs/h.md"}'
check_eq "codex turn complete with HANDOFF -> done" "$(field lane-c .state)" "done"
check_eq "engine codex" "$(field lane-c .engine)" "codex"
check_has "chains to codex-mail.sh --notify" "$(cat "$CHAIN_LOG" 2>/dev/null)" "CHAIN --notify lane-c"
NOW=$((NOW + 100))
env CFN_AGENT_STATUS_NOW="$NOW" CFN_LANE_OWNER=michael/s/boss \
  bash "$H_CODEX" lane-c '{"type":"agent-turn-complete","last-assistant-message":"Do you want me to also update the README?"}'
check_eq "codex question -> waiting" "$(field lane-c .state)" "waiting"
NOW=$((NOW + 100))
env CFN_AGENT_STATUS_NOW="$NOW" CFN_LANE_OWNER=michael/s/boss \
  bash "$H_CODEX" lane-c '{"type":"something-else"}'
check_eq "other codex notify types ignored" "$(field lane-c .state)" "waiting"
NOW=$((NOW + 100))
run_hook "$H_CLAUDE" '{"hook_event_name":"UserPromptSubmit","session_id":"cx","cwd":"/tmp"}' MAILBOX_SESSION=lane-c CFN_LANE_OWNER=michael/s/boss CFN_AGENT_ENGINE=codex
check_eq "codex hooks.json UserPromptSubmit -> working" "$(field lane-c .state)" "working"
check_eq "CFN_AGENT_ENGINE keeps codex" "$(field lane-c .engine)" "codex"

echo "== gemini (agy hooks.json)"
AGY_TR="$TEST_TMP/agy-transcript.jsonl"
printf '%s\n' '{"step_index":0,"source":"USER","type":"USER_INPUT","content":"go"}' \
  '{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"Built the page.\nDONE"}' > "$AGY_TR"
AG=(MAILBOX_SESSION=lane-m CFN_LANE_OWNER=michael/s/boss)
out=$(run_hook "$H_AGY" '{"hookEventName":"PreInvocation","conversationId":"c1","cwd":"/tmp","invocationNum":0}' "${AG[@]}")
check_eq "PreInvocation -> working" "$(field lane-m .state)" "working"
check_eq "engine gemini" "$(field lane-m .engine)" "gemini"
check_eq "agy hook prints nothing (stdout JSON would steer agy)" "$out" ""
NOW=$((NOW + 100))
out=$(run_hook "$H_AGY" '{"hookEventName":"PreToolUse","conversationId":"c1","cwd":"/tmp","toolCall":{"id":"x","name":"ask_question","args":{"Question":"Pick A or B?"}}}' "${AG[@]}")
check_eq "ask_question -> waiting" "$(field lane-m .state)" "waiting"
check_eq "ask_question detail" "$(field lane-m .detail)" "Pick A or B?"
check_eq "PreToolUse prints nothing (empty = fail open, {} = deny)" "$out" ""
NOW=$((NOW + 100))
run_hook "$H_AGY" "{\"hookEventName\":\"Stop\",\"conversationId\":\"c1\",\"cwd\":\"/tmp\",\"terminationReason\":\"NO_TOOL_CALL\",\"error\":\"\",\"transcriptPath\":\"$AGY_TR\"}" "${AG[@]}" >/dev/null
check_eq "agy Stop, DONE in transcript -> done" "$(field lane-m .state)" "done"
NOW=$((NOW + 100))
run_hook "$H_AGY" '{"hookEventName":"Stop","conversationId":"c1","cwd":"/tmp","terminationReason":"ERROR","error":"RESOURCE_EXHAUSTED quota"}' "${AG[@]}" >/dev/null
check_eq "agy Stop ERROR -> stuck" "$(field lane-m .state)" "stuck"
check_has "agy error in detail" "$(field lane-m .detail)" "RESOURCE_EXHAUSTED"
NOW=$((NOW + 100))
run_hook "$H_AGY" '{"hookEventName":"Stop","conversationId":"c1","cwd":"/tmp","terminationReason":"USER_CANCELED","error":""}' "${AG[@]}" >/dev/null
check_eq "agy USER_CANCELED -> waiting" "$(field lane-m .state)" "waiting"
run_hook "$H_AGY" '{"hookEventName":"PreInvocation","conversationId":"c9","cwd":"/tmp"}' CFN_LANE_OWNER=boss >/dev/null
check_eq "agy name from conversation id" "$( [ -f "$SD/gemini-c9.json" ] && echo yes)" "yes"

echo "== reader API"
out=$(bash "$CLI" list --json); rc=$?
check_eq "list --json exit 0" "$rc" "0"
check_eq "list --json lists every session" "$(jq length <<<"$out" 2>/dev/null)" "$(ls "$SD"/*.json 2>/dev/null | wc -l | tr -d ' ')"
check_eq "list --state waiting" "$(bash "$CLI" list --state waiting --json 2>/dev/null | jq -r '[.[].session]|sort|join(",")' 2>/dev/null)" "lane-f,lane-m"
check_eq "list --owner" "$(bash "$CLI" list --owner proj-x-master --json 2>/dev/null | jq -r '.[].session' 2>/dev/null)" "lane-f"
check_has "plain list has a header" "$(bash "$CLI" list 2>/dev/null)" "SESSION"
bash "$CLI" list --state 'done' --owner nobody >/dev/null 2>&1; check_eq "no match exits 3" "$?" "3"
check_eq "show prints the record" "$(bash "$CLI" show lane-a 2>/dev/null | jq -r .state 2>/dev/null)" "ended"
bash "$CLI" show nope >/dev/null 2>&1; check_eq "show unknown exits 4" "$?" "4"
bash "$CLI" bogus >/dev/null 2>&1; check_eq "unknown command exits 2" "$?" "2"
bash "$CLI" wait lane-m --until waiting,done --timeout 2 >/dev/null 2>&1; check_eq "wait already in state exits 0" "$?" "0"
run_hook "$H_CLAUDE" '{"hook_event_name":"UserPromptSubmit","session_id":"s4","cwd":"/tmp"}' MAILBOX_SESSION=lane-w CFN_LANE_OWNER=boss
CFN_AGENT_STATUS_POLL=0.2 bash "$CLI" wait lane-w --until 'done' --timeout 1 >/dev/null 2>&1; rc=$?
check_eq "wait timeout exits 5" "$rc" "5"
( sleep 0.5; printf '%s' '{"hook_event_name":"Stop","session_id":"s4","cwd":"/tmp","last_assistant_message":"DONE"}' | env MAILBOX_SESSION=lane-w CFN_LANE_OWNER=boss bash "$H_CLAUDE" ) &
CFN_AGENT_STATUS_POLL=0.2 bash "$CLI" wait lane-w --until 'done' --timeout 5 >/dev/null 2>&1; check_eq "wait sees the change and exits 0" "$?" "0"
wait

echo "== check: stuck by silence, dead pane -> ended"
NOW=$((NOW + 100))
run_hook "$H_CLAUDE" '{"hook_event_name":"UserPromptSubmit","session_id":"s5","cwd":"/tmp"}' MAILBOX_SESSION=lane-s CFN_LANE_OWNER=boss
run_hook "$H_CLAUDE" '{"hook_event_name":"UserPromptSubmit","session_id":"s6","cwd":"/tmp"}' MAILBOX_SESSION=lane-d CFN_LANE_OWNER=boss TMUX=/tmp/sockd,1,0 TMUX_PANE=%9
run_hook "$H_CLAUDE" '{"hook_event_name":"UserPromptSubmit","session_id":"s7","cwd":"/tmp"}' MAILBOX_SESSION=lane-l CFN_LANE_OWNER=boss TMUX=/tmp/sockd,1,0 TMUX_PANE=%10
echo "%10" >> "$TEST_TMP/live-panes"
lane_mails() { grep -cE 'session=lane-[sdl] ' "$MAIL_LOG" 2>/dev/null || true; }
before=$(lane_mails)
CFN_AGENT_STATUS_NOW=$((NOW + 600)) bash "$CLI" check --stuck-after 30 >/dev/null 2>&1
check_eq "10 min quiet with 30 min limit: still working" "$(field lane-s .state)" "working"
check_eq "dead pane -> ended" "$(field lane-d .state)" "ended"
check_eq "live pane stays working" "$(field lane-l .state)" "working"
CFN_AGENT_STATUS_NOW=$((NOW + 1900)) bash "$CLI" check --stuck-after 30 >/dev/null 2>&1
check_eq "31 min quiet -> stuck" "$(field lane-s .state)" "stuck"
check_has "stuck-by-silence detail" "$(field lane-s .detail)" "no hook event for"
check_eq "check mailed ended + 2 stuck" "$(lane_mails)" "$((before + 3))"

echo "== check: done/waiting lanes nudged once after 30 min"
NOW=$((NOW + 100))
run_hook "$H_CLAUDE" '{"hook_event_name":"UserPromptSubmit","session_id":"n1","cwd":"/tmp"}' MAILBOX_SESSION=lane-n1 CFN_LANE_OWNER=boss
run_hook "$H_CLAUDE" '{"hook_event_name":"Stop","session_id":"n1","cwd":"/tmp","last_assistant_message":"DONE all merged"}' MAILBOX_SESSION=lane-n1 CFN_LANE_OWNER=boss
run_hook "$H_CLAUDE" '{"hook_event_name":"UserPromptSubmit","session_id":"n2","cwd":"/tmp"}' MAILBOX_SESSION=lane-n2 CFN_LANE_OWNER=boss
run_hook "$H_CLAUDE" '{"hook_event_name":"Stop","session_id":"n2","cwd":"/tmp","last_assistant_message":"Prepared two options.\nWhich database should I use?"}' MAILBOX_SESSION=lane-n2 CFN_LANE_OWNER=boss
nudges() { grep -E "session=$1 " "$MAIL_LOG" 2>/dev/null | grep -c "$2" || true; }
CFN_AGENT_STATUS_NOW=$((NOW + 600)) bash "$CLI" check >/dev/null 2>&1
check_eq "10 min old done lane: no nudge" "$(nudges lane-n1 'close it')" "0"
CFN_AGENT_STATUS_NOW=$((NOW + 1900)) bash "$CLI" check >/dev/null 2>&1
check_eq "done lane nudged once" "$(nudges lane-n1 'close it')" "1"
check_eq "waiting lane nudged once" "$(nudges lane-n2 'answer it')" "1"
check_has "waiting nudge carries the question" "$(grep 'session=lane-n2 ' "$MAIL_LOG" | grep 'answer it')" "Which database should I use?"
CFN_AGENT_STATUS_NOW=$((NOW + 4000)) bash "$CLI" check >/dev/null 2>&1
check_eq "second sweep does not nudge the done lane again" "$(nudges lane-n1 'close it')" "1"
check_eq "second sweep does not nudge the waiting lane again" "$(nudges lane-n2 'answer it')" "1"

# Request (mdtwii tools desk, 2026-12-22): about half of the "turn ended, no question" and "handoff
# file written" mails came from lanes that were working again within 10 minutes. Those two are held
# and mailed by the sweep only when the lane is still idle; everything else stays immediate.
echo "== hold: soft notices wait 10 minutes and are dropped when the lane resumes"
rm -f "$SD/.last-check"
soft() { run_hook "$H_CLAUDE" '{"hook_event_name":"Stop","session_id":"h","cwd":"/tmp","last_assistant_message":"Edited three files."}' MAILBOX_SESSION="$1" CFN_LANE_OWNER=michael/s/boss; }
busy() { run_hook "$H_CLAUDE" '{"hook_event_name":"UserPromptSubmit","session_id":"h","cwd":"/tmp","prompt":"go"}' MAILBOX_SESSION="$1" CFN_LANE_OWNER=michael/s/boss; }
said() { run_hook "$H_CLAUDE" "{\"hook_event_name\":\"Stop\",\"session_id\":\"h\",\"cwd\":\"/tmp\",\"last_assistant_message\":\"$2\"}" MAILBOX_SESSION="$1" CFN_LANE_OWNER=michael/s/boss; }
sweep() { CFN_AGENT_STATUS_NOW="$NOW" bash "$CLI" check >/dev/null 2>&1; }
sent() { grep -c "session=$1 " "$MAIL_LOG" 2>/dev/null || true; }
NOW=$((NOW + 5000)); busy lane-h0; soft lane-h0
check_eq "no sweep has run on this host: mailed at once, never lost" "$(sent lane-h0)" "1"
sweep
busy lane-h1; soft lane-h1
check_eq "no-question notice is held" "$(sent lane-h1)" "0"
check_has "hold logged in events" "$(grep '"lane-h1"' "$SD/events.jsonl" | tail -n 1)" '"mail":"held"'
NOW=$((NOW + 540)); sweep
check_eq "still held after 9 min" "$(sent lane-h1)" "0"
NOW=$((NOW + 60)); sweep
check_eq "mailed after 10 min idle" "$(sent lane-h1)" "1"
check_has "held mail has the usual body" "$(grep 'session=lane-h1 ' "$MAIL_LOG")" "detail: turn ended, no question"
check_has "held mail keeps kind ask" "$(grep 'session=lane-h1 ' "$MAIL_LOG")" "[--kind] [ask]"
check_has "release logged in events" "$(grep '"lane-h1"' "$SD/events.jsonl" | tail -n 1)" '"mail":"sent-after-hold"'
NOW=$((NOW + 300)); sweep
check_eq "mailed once" "$(sent lane-h1)" "1"
busy lane-h2; soft lane-h2; NOW=$((NOW + 60)); busy lane-h2; NOW=$((NOW + 900)); sweep
check_eq "lane resumed: held notice is dropped" "$(sent lane-h2)" "0"
soft lane-h2; NOW=$((NOW + 590)); sweep
check_eq "a new idle period starts its own 10 min" "$(sent lane-h2)" "0"
NOW=$((NOW + 10)); sweep
check_eq "and is mailed when it stays idle" "$(sent lane-h2)" "1"
busy lane-h3
run_hook "$H_CLAUDE" '{"hook_event_name":"PreToolUse","session_id":"h","cwd":"/tmp","tool_name":"Write","tool_input":{"file_path":"/r/X-HANDOFF.md","content":"x"}}' MAILBOX_SESSION=lane-h3 CFN_LANE_OWNER=michael/s/boss
said lane-h3 "Wrote it up."
check_eq "handoff notice is held" "$(field lane-h3 .state)/$(sent lane-h3)" "done/0"
NOW=$((NOW + 600)); sweep
check_has "handoff mailed after 10 min as fyi" "$(grep 'session=lane-h3 ' "$MAIL_LOG")" "[--kind] [fyi]"
busy lane-h4; said lane-h4 "Which port should I use?"
check_eq "a question is mailed at once" "$(sent lane-h4)" "1"
busy lane-h5; said lane-h5 "READY"
check_eq "READY is mailed at once" "$(sent lane-h5)" "1"
busy lane-h6; soft lane-h6; NOW=$((NOW + 5)); said lane-h6 "Which port should I use?"
check_eq "a question after a held notice is mailed at once" "$(sent lane-h6)" "1"
NOW=$((NOW + 600)); sweep
check_eq "and the held notice is gone" "$(grep 'session=lane-h6 ' "$MAIL_LOG" | grep -c 'no question' || true)" "0"
busy lane-h7; soft lane-h7; NOW=$((NOW + 2400)); sweep
check_eq "late sweep: one mail, not notice plus nudge" "$(sent lane-h7)" "1"
busy lane-h8; soft lane-h8
CFN_AGENT_STATUS_NOW=$((NOW + 900)) bash -c '. "$1/lib/status.sh"; as_init; f=$(as_file lane-h8); jq ".state=\"working\"" "$f" > "$f.x"; mv "$f.x" "$f"; as_release_held "$f" lane-h8 "$CFN_AGENT_STATUS_NOW"' _ "$SKILL"
check_eq "stale snapshot (lane is working now): nothing released" "$(sent lane-h8)" "0"
NOW=$((NOW + 1000)); busy lane-h9; soft lane-h9
check_eq "sweep stopped for 15+ min: mailed at once" "$(sent lane-h9)" "1"
printf 'HOLD_MIN=0\n' > "$TEST_TMP/hold0.env"; sweep; busy lane-h10
CFN_AGENT_STATUS_POLICY="$TEST_TMP/hold0.env" soft lane-h10
check_eq "HOLD_MIN=0 turns the hold off" "$(sent lane-h10)" "1"
rm -f "$SD/.last-check"

echo "== nudge: legacy records, carry-forward, stale state"
NOW=$((NOW + 5000))
run_hook "$H_CLAUDE" '{"hook_event_name":"UserPromptSubmit","session_id":"n3","cwd":"/tmp"}' MAILBOX_SESSION=lane-n3 CFN_LANE_OWNER=boss
run_hook "$H_CLAUDE" '{"hook_event_name":"Stop","session_id":"n3","cwd":"/tmp","last_assistant_message":"DONE legacy"}' MAILBOX_SESSION=lane-n3 CFN_LANE_OWNER=boss
jq 'del(.nudged_seq)' "$SD/lane-n3.json" > "$SD/lane-n3.tmp" && mv "$SD/lane-n3.tmp" "$SD/lane-n3.json"
CFN_AGENT_STATUS_NOW=$((NOW + 2500)) bash "$CLI" check >/dev/null 2>&1
check_eq "legacy record (no nudged_seq): first sweep sends no mail" "$(nudges lane-n3 'close it')" "0"
check_eq "legacy record is marked silently" "$(field lane-n3 '.nudged_seq == .seq')" "true"
run_hook "$H_CLAUDE" '{"hook_event_name":"UserPromptSubmit","session_id":"n4","cwd":"/tmp"}' MAILBOX_SESSION=lane-n4 CFN_LANE_OWNER=boss
run_hook "$H_CLAUDE" '{"hook_event_name":"Stop","session_id":"n4","cwd":"/tmp","last_assistant_message":"Plan ready.\nShall I use sqlite?"}' MAILBOX_SESSION=lane-n4 CFN_LANE_OWNER=boss
CFN_AGENT_STATUS_NOW=$((NOW + 2500)) bash "$CLI" check >/dev/null 2>&1
check_eq "fresh record is still nudged" "$(nudges lane-n4 'answer it')" "1"
NOW=$((NOW + 3000))
run_hook "$H_CLAUDE" '{"hook_event_name":"Stop","session_id":"n4","cwd":"/tmp","last_assistant_message":"Plan ready.\nShall I use postgres instead?"}' MAILBOX_SESSION=lane-n4 CFN_LANE_OWNER=boss
check_eq "same state, new detail keeps nudged_seq (no re-nudge)" "$(field lane-n4 '.nudged_seq == .seq')" "true"
CFN_AGENT_STATUS_NOW=$((NOW + 2500)) bash "$CLI" check >/dev/null 2>&1
check_eq "no second answer-it nudge for the same waiting turn" "$(nudges lane-n4 'answer it')" "1"
# a sweep holding a stale snapshot must not nudge a lane that has moved on
run_hook "$H_CLAUDE" '{"hook_event_name":"UserPromptSubmit","session_id":"n5","cwd":"/tmp"}' MAILBOX_SESSION=lane-n5 CFN_LANE_OWNER=boss
CFN_AGENT_STATUS_NOW=$((NOW + 9000)) bash -c '. "$1/lib/status.sh"; as_init; as_nudge "$(as_file lane-n5)" lane-n5 done 1 boss DONE "$CFN_AGENT_STATUS_NOW"' _ "$SKILL"
check_eq "stale snapshot (lane is working now): no nudge" "$(nudges lane-n5 'close it')" "0"
check_eq "stale as_nudge leaves no lock behind" "$(ls -d "$SD"/.lock-* 2>/dev/null | wc -l | tr -d ' ')" "0"

echo "== events rotation, hook budget"
head -c 400 /dev/zero | tr '\0' x > "$SD/events.jsonl"
run_hook "$H_CLAUDE" '{"hook_event_name":"UserPromptSubmit","session_id":"s8","cwd":"/tmp"}' MAILBOX_SESSION=lane-r CFN_LANE_OWNER=boss CFN_AGENT_STATUS_EVENTS_MAX_BYTES=100
check_eq "oversize events.jsonl rotated to .1" "$( [ -f "$SD/events.jsonl.1" ] && echo yes)" "yes"
check_eq "new events.jsonl holds one line" "$(wc -l < "$SD/events.jsonl" | tr -d ' ')" "1"
t0=$(date +%s)
printf '%s' '{"hook_event_name":"SessionEnd","session_id":"s8","cwd":"/tmp"}' | env CFN_AGENT_STATUS_SYNC=0 FAKE_MAIL_SLEEP=4 MAILBOX_SESSION=lane-r CFN_LANE_OWNER=boss bash "$H_CLAUDE"
t1=$(date +%s)
check_eq "hook returns under 2 s while the mail send is slow (backgrounded)" "$([ $((t1 - t0)) -lt 2 ] && echo yes || echo "no ($((t1 - t0)) s)")" "yes"
check_eq "state written before the mail" "$(field lane-r .state)" "ended"

echo "== spawn: cfn-tmux-agents --owner, cfn-fleet master owner"
TA="$PROJECT_ROOT/.claude/skills/cfn-tmux-agents/execute.sh"
SPW="$TEST_TMP/spawn-cwd"; mkdir -p "$SPW"
out=$(env MAILBOX_SESSION=boss-sess bash "$TA" spawn ow1 --socket "agst-$$" --bin "$BIN/codex-mail.sh" --cwd "$SPW" --dry-run 2>&1)
check_has "default owner = spawning session's mailbox name" "$out" "CFN_LANE_OWNER=boss-sess"
out=$(env MAILBOX_SESSION=boss-sess CFN_TASK_ID=T-9 bash "$TA" spawn ow2 --socket "agst-$$" --bin "$BIN/codex-mail.sh" --cwd "$SPW" --owner michael/s/other --dry-run 2>&1)
check_has "--owner wins" "$out" "CFN_LANE_OWNER=michael/s/other"
check_has "CFN_TASK_ID passed through" "$out" "CFN_TASK_ID=T-9"
out=$(env -u MAILBOX_SESSION bash "$TA" spawn ow3 --socket "agst-$$" --bin "$BIN/codex-mail.sh" --cwd "$SPW" --owner 'bad owner;rm' --dry-run 2>&1); rc=$?
check_eq "bad --owner refused (64)" "$rc" "64"
FH="$TEST_TMP/fakehome"; mkdir -p "$FH/.claude/cfn-config" "$FH/.claude/skills/cfn-mailbox"
ln -s "$HOME/.claude/cfn-config/engines.env" "$FH/.claude/cfn-config/engines.env"
cp "$BIN/codex-mail.sh" "$FH/.claude/skills/cfn-mailbox/codex-mail.sh"
ln -s "$SKILL" "$FH/.claude/skills/cfn-agent-status"
printf 'codex=true\n' > "$SPW/CLAUDE.md"
out=$(env HOME="$FH" MAILBOX_SESSION=boss bash "$TA" spawn cxl --socket "agst-$$" --engine codex --cwd "$SPW" --dry-run 2>&1 | grep 'send-keys -t cxl -l "unset')
check_has "codex lane: notify replaced by the status hook" "$out" "cfn-agent-status/hooks/codex-notify.sh"
check_has "codex lane: status hook chains to codex-mail.sh" "$out" '--chain\\"\,\\"'"$FH/.claude/skills/cfn-mailbox/codex-mail.sh"
FS="$PROJECT_ROOT/.claude/skills/cfn-fleet/lib/cmd-spawn.sh"
fn=$(sed -n '/^_spawn_mb_exports(){/,/^}/p' "$FS")
out=$(bash -c "$fn"'
_SPAWN_MB_NAME=proj-ws01 _SPAWN_MB_MASTER=michael/s/proj-master _SPAWN_MB_WS=WS01
CFN_TASK_ID=T-3 _spawn_mb_exports proj-ws01 /c /q')
check_has "fleet worker owner = master address" "$out" "CFN_LANE_OWNER=michael/s/proj-master"
check_has "fleet passes CFN_TASK_ID" "$out" "CFN_TASK_ID=T-3"
out=$(bash -c "$fn"'
_SPAWN_MB_NAME=proj-ws01 _SPAWN_MB_MASTER=michael/s/proj-master _SPAWN_MB_WS=WS01
unset CFN_TASK_ID; _spawn_mb_exports proj-ws01 /c /q')
check_lacks "no CFN_TASK_ID when unset" "$out" "CFN_TASK_ID"

echo "== claude: hot events write detached"
SLOW="$TEST_TMP/slowbin"; mkdir -p "$SLOW"
REAL_JQ=$(command -v jq)
printf '#!/usr/bin/env bash\nsleep 0.3\nexec "%s" "$@"\n' "$REAL_JQ" > "$SLOW/jq"; chmod +x "$SLOW/jq"
ms() { date +%s%N | cut -b1-13; }
PRE='{"hook_event_name":"PreToolUse","session_id":"s9","cwd":"/tmp","tool_name":"Bash","tool_input":{"command":"ls"}}'
t0=$(ms)
run_hook "$H_CLAUDE" "$PRE" MAILBOX_SESSION=lane-d CFN_LANE_OWNER=michael/s/boss PATH="$SLOW:$PATH" CFN_AGENT_STATUS_SYNC=0
t1=$(ms)
[ $((t1 - t0)) -lt 1000 ] && pass "gated PreToolUse returns in under 1 s with a slow jq" || fail "gated PreToolUse returns in under 1 s with a slow jq" "took $((t1 - t0)) ms"
st=""; for _ in $(seq 1 75); do st=$(field lane-d .state); [ "$st" = working ] && break; sleep 0.2; done
check_eq "detached write reaches working" "$st" "working"
t0=$(ms)
run_hook "$H_CLAUDE" "$PRE" MAILBOX_SESSION=lane-u PATH="$SLOW:$PATH" CFN_AGENT_STATUS_SYNC=0
t1=$(ms)
[ $((t1 - t0)) -lt 500 ] && pass "ungated call returns in under 0.5 s with a slow jq" || fail "ungated call returns in under 0.5 s with a slow jq" "took $((t1 - t0)) ms"
check_eq "ungated call writes nothing" "$(field lane-u .state)" ""

echo "== claude: stale detached working write is skipped"
run_hook "$H_CLAUDE" '{"hook_event_name":"Stop","session_id":"s8","cwd":"/tmp","last_assistant_message":"All 12 tests pass.\nREADY"}' MAILBOX_SESSION=lane-g CFN_LANE_OWNER=michael/s/boss
check_eq "setup: lane-g is done" "$(field lane-g .state)" "done"
PRE8='{"hook_event_name":"PreToolUse","session_id":"s8","cwd":"/tmp","tool_name":"Bash","tool_input":{"command":"ls"}}'
run_hook "$H_CLAUDE" "$PRE8" MAILBOX_SESSION=lane-g CFN_LANE_OWNER=michael/s/boss AS_EVENT_EPOCH=$((NOW - 1)) CFN_AS_DETACHED=1
check_eq "older detached working write leaves done" "$(field lane-g .state)" "done"
run_hook "$H_CLAUDE" "$PRE8" MAILBOX_SESSION=lane-g CFN_LANE_OWNER=michael/s/boss
check_eq "same call without AS_EVENT_EPOCH moves to working" "$(field lane-g .state)" "working"

echo "== a lane recorded as its own owner is never mailed to itself"
before=$(mails)
SELF_LANE=(MAILBOX_SESSION=lane-self CFN_LANE_OWNER=michael/s/lane-self)
run_hook "$H_CLAUDE" '{"hook_event_name":"UserPromptSubmit","session_id":"s9","cwd":"/tmp","prompt":"go"}' "${SELF_LANE[@]}"
run_hook "$H_CLAUDE" '{"hook_event_name":"PreToolUse","session_id":"s9","cwd":"/tmp","tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Which?","options":[]}]}}' "${SELF_LANE[@]}"
check_eq "self-owned lane is waiting" "$(field lane-self .state)" "waiting"
check_eq "no transition mail to itself" "$(mails)" "$before"
NOW=$((NOW + 3600)); CFN_AGENT_STATUS_NOW="$NOW" bash "$CLI" check >/dev/null
check_lacks "no nudge mail to itself" "$(cat "$MAIL_LOG")" "[send] [michael/s/lane-self]"

echo
echo "cfn-agent-status: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
