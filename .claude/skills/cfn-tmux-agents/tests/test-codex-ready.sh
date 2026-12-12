#!/usr/bin/env bash
# cfn-tmux-agents: send and spawn --prompt on a codex lane wait for the Codex
# ready marker (placeholder "Ask Codex to do anything", no Working line).
# Request (MDTWII 2026-12-11): the start of text sent to a fresh codex pane was
# lost ("026-12-11/BRIEF_codex.md"); callers slept ~15 s before sending.
# Fake engine: tests/fake-engine-codex.sh (drops typeahead until its delay ends).
# Run: $HOME/.claude/skills/cfn-tmux-agents/tests/test-codex-ready.sh

set -euo pipefail
SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SKILL_DIR/../../cfn-scripts/lib/safe-rm.sh" || exit 1  # cfn_safe_rm_tmp
source "$SKILL_DIR/tests/lib-sockets.sh" || exit 1
tt_sock_init || exit 1
EXE="$SKILL_DIR/execute.sh"
TD=$(mktemp -d) || exit 1
PASS=0 FAIL=0
cleanup() { tt_sock_cleanup; cfn_safe_rm_tmp "$TD"; }
trap cleanup EXIT
ok()  { PASS=$((PASS+1)); echo "  PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL: $1"; }

unset OPENAI_API_KEY MAILBOX_SESSION TMUX_AGENTS_MAILBOX_SESSION
export TMUX_AGENTS_CODEX_MAIL=0 TMUX_AGENTS_BANNER_TIMEOUT=8 TMUX_AGENTS_TRUST_TIMEOUT=1 TMUX_AGENTS_AUTH_TIMEOUT=1
mkdir -p "$TD/repo" "$TD/bin"
printf 'codex=true\n' > "$TD/repo/CLAUDE.md"
git -C "$TD/repo" init -q
cp "$SKILL_DIR/tests/fake-engine-codex.sh" "$TD/bin/codex"; chmod +x "$TD/bin/codex"

spawn() { # NAME [--prompt TEXT]  (env passes through)
  local n="$1"; shift
  "$EXE" spawn "$n" --engine codex --bin "$TD/bin/codex" --banner-regex 'OpenAI Codex' --cwd "$TD/repo" "$@" 2>&1
}
SOCKF() { echo "tmux-agents-$1"; }
TEXT="026-12-11/BRIEF_codex.md please read this brief fully"

echo "== codex ready-wait tests =="

# 1. send waits for the marker; the full text lands
L=cxr-send-$$; export FAKE_LOG="$TD/log-send"; : > "$FAKE_LOG"
FAKE_READY_DELAY=4 spawn "$L" >/dev/null || true
OUT=$(TA_READY_TIMEOUT=30 "$EXE" send "$L" "$TEXT" 2>&1) && rc=0 || rc=$?
sleep 1
[ "$rc" = 0 ] && ok "send to a not-yet-ready codex lane exits 0" || bad "send rc=$rc: ${OUT:0:300}"
grep -qxF -- "$TEXT" "$FAKE_LOG" && ok "full text landed, start intact" || bad "log holds: $(cat "$FAKE_LOG")"
"$EXE" kill "$L" >/dev/null 2>&1 || true

# 2. marker never shows: clear error, non-zero, nothing typed
L=cxr-never-$$; export FAKE_LOG="$TD/log-never"; : > "$FAKE_LOG"
FAKE_READY_NEVER=1 spawn "$L" >/dev/null || true
OUT=$(TA_READY_TIMEOUT=3 "$EXE" send "$L" "$TEXT" 2>&1) && rc=0 || rc=$?
[ "$rc" != 0 ] && ok "send exits non-zero when the marker never shows (rc=$rc)" || bad "send exited 0: ${OUT:0:300}"
case "$OUT" in *"$L"*"not ready after 3s"*TA_READY_TIMEOUT*) ok "error names the lane and the timeout" ;; *) bad "error text: ${OUT:0:300}" ;; esac
[ ! -s "$FAKE_LOG" ] && ok "nothing was typed" || bad "log: $(cat "$FAKE_LOG")"
"$EXE" kill "$L" >/dev/null 2>&1 || true

# 3. spawn --prompt on a codex engine waits the same way
L=cxr-spawn-$$; export FAKE_LOG="$TD/log-spawn"; : > "$FAKE_LOG"
OUT=$(FAKE_READY_DELAY=4 TA_READY_TIMEOUT=30 spawn "$L" --prompt "$TEXT") && rc=0 || rc=$?
sleep 1
[ "$rc" = 0 ] && ok "spawn --prompt exits 0" || bad "spawn rc=$rc: ${OUT:0:400}"
grep -qxF -- "$TEXT" "$FAKE_LOG" && ok "spawn --prompt text landed whole" || bad "log holds: $(cat "$FAKE_LOG")"
"$EXE" kill "$L" >/dev/null 2>&1 || true

# 4. spawn --prompt times out clearly
L=cxr-spto-$$; export FAKE_LOG="$TD/log-spto"; : > "$FAKE_LOG"
OUT=$(FAKE_READY_NEVER=1 TA_READY_TIMEOUT=3 spawn "$L" --prompt "$TEXT") && rc=0 || rc=$?
[ "$rc" != 0 ] && ok "spawn --prompt exits non-zero on ready timeout" || bad "spawn exited 0"
case "$OUT" in *"lane '$L' not ready after 3s"*) ok "spawn error names lane and timeout" ;; *) bad "spawn error: ${OUT:0:400}" ;; esac
"$EXE" kill "$L" >/dev/null 2>&1 || true

# 5. send to a busy lane types at once (codex queues input while Working)
L=cxr-busy-$$; export FAKE_LOG="$TD/log-busy"; : > "$FAKE_LOG"
FAKE_BUSY=1 spawn "$L" >/dev/null || true
for _ in $(seq 1 50); do "$EXE" capture "$L" 2>/dev/null | grep -q 'Working (' && break; sleep 0.2; done
T0=$SECONDS
OUT=$(TA_READY_TIMEOUT=30 "$EXE" send "$L" "$TEXT" 2>&1) && rc=0 || rc=$?
EL=$((SECONDS - T0)); sleep 1
[ "$rc" = 0 ] && [ "$EL" -le 8 ] && ok "send to a busy codex lane returns at once (${EL}s)" || bad "busy send rc=$rc ${EL}s: ${OUT:0:300}"
grep -qxF -- "$TEXT" "$FAKE_LOG" && ok "text queued whole on the busy lane" || bad "busy log: $(cat "$FAKE_LOG")"
"$EXE" kill "$L" >/dev/null 2>&1 || true

# 6. predicates
source "$SKILL_DIR/../../cfn-scripts/lib/tui-prompt.sh"
source "$SKILL_DIR/lib/common.sh" 2>/dev/null || true
_ta_codex_screen_up $'OpenAI Codex\nWorking (3s - esc to interrupt)\n> ' && ok "up: working line" || bad "up: working line"
_ta_codex_screen_up $'OpenAI Codex\n> half typed te' && ok "up: prompt line with partial text" || bad "up: partial text"
_ta_codex_screen_up $'│ >_ OpenAI Codex (v0.177)\n' && bad "up: banner box counted" || ok "banner-only is not up"
_ta_codex_screen_up '' && bad "up: empty screen counted" || ok "empty screen is not up"

# 7. spawn predicate: a Working line means not ready
_ta_codex_screen_ready $'Ask Codex to do anything\n> ' && ok "placeholder alone is ready" || bad "placeholder not ready"
_ta_codex_screen_ready $'Working (3s • esc to interrupt)\nAsk Codex to do anything' && bad "Working line counted as ready" || ok "Working line is not ready"
_ta_codex_screen_ready $'OpenAI Codex\n' && bad "banner alone counted as ready" || ok "banner alone is not ready"

echo "== results: $PASS/$((PASS+FAIL)) passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
