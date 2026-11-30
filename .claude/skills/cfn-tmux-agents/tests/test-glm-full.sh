#!/usr/bin/env bash
# cfn-tmux-agents: opt-in engine glm-full (2026-11-29).
#
# Request (MDTWII master, relaying a user ruling): GLM lanes may run WITHOUT
# the zai-fence.sh wrapper when explicitly chosen. --engine glm-full runs
# claude against z.ai with the same token mechanism as glm, no fence, Claude's
# Bash sandbox off, but keeps the Edit/Write deny list, MAILBOX_SESSION=<lane>
# and the safe-bin rm guard first on PATH. Never the default; plain glm must
# stay fenced. The z.ai token never appears on a command line.
# Run: $HOME/.claude/skills/cfn-tmux-agents/tests/test-glm-full.sh

set -euo pipefail

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../../../cfn-scripts/lib/safe-rm.sh
source "$SKILL_DIR/../../cfn-scripts/lib/safe-rm.sh" || exit 1  # cfn_safe_rm_tmp
# shellcheck source=lib-sockets.sh
source "$SKILL_DIR/tests/lib-sockets.sh" || exit 1
tt_sock_init || exit 1
EXE="$SKILL_DIR/execute.sh"
SAFE_BIN="$(cd "$SKILL_DIR/../../cfn-scripts/safe-bin" && pwd)"
SOCK="tagents-glmfull-$$"
SENT="zai-sentinel-glmfull-$$-abcdefghijklmnop"
export TMUX_AGENTS_BANNER_TIMEOUT=6
export TMUX_AGENTS_TRUST_TIMEOUT=1
export TMUX_AGENTS_AUTH_TIMEOUT=1

TD=$(mktemp -d) || exit 1
export TMUX_AGENTS_OUTBOX_ROOT="$TD/out"
PASS=0 FAIL=0 TOTAL=0
cleanup() {
  tmux -L "$SOCK" kill-server 2>/dev/null || true
  tt_sock_cleanup
  cfn_safe_rm_tmp "$TD"
}
trap cleanup EXIT
ok()  { TOTAL=$((TOTAL+1)); PASS=$((PASS+1)); echo "  PASS: $1"; }
bad() { TOTAL=$((TOTAL+1)); FAIL=$((FAIL+1)); echo "  FAIL: $1"; }
settings_of() {
  python3 -c 'import re,sys; m=re.search(r"--settings \x27([^\x27]*)\x27", sys.argv[1]); print(m.group(1).replace(chr(92)+chr(34), chr(34)) if m else "")' "$1"
}
jq_py() { python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(json.dumps(eval(sys.argv[2])))' "$1" "$2" 2>/dev/null || echo "<bad-json>"; }
has_all() {
  python3 -c 'import json,sys; d=json.loads(sys.argv[1]); got=set(eval(sys.argv[2])); print("missing="+json.dumps([x for x in sys.argv[3:] if x not in got]))' "$@" 2>/dev/null || echo "missing=<bad-json>"
}

echo "== cfn-tmux-agents glm-full tests (socket: $SOCK) =="
REPO="$TD/repo"
mkdir -p "$REPO" && git -C "$REPO" init -q

# 1. dry run: unfenced, sandbox off, deny list, MAILBOX_SESSION, safe-bin
rc=0; OUT=$(env -u MAILBOX_SESSION FLEET_ZAI_TOKEN="$SENT" "$EXE" spawn gf-lane --socket "$SOCK" \
  --engine glm-full --cwd "$REPO" --dry-run 2>&1) || rc=$?
[ "$rc" -eq 0 ] && ok "glm-full dry-run plans (rc 0)" || bad "glm-full dry-run rc=$rc: ${OUT:0:300}"
case "$OUT" in *zai-fence.sh*) bad "glm-full still runs inside zai-fence: ${OUT:0:300}" ;; *) ok "glm-full: no zai-fence wrapper" ;; esac
case "$OUT" in *"exec "*"claude --model glm-5.3-flash --permission-mode bypassPermissions"*) ok "glm-full execs claude directly with the glm model" ;;
  *) bad "glm-full pane command wrong: ${OUT:0:400}" ;; esac
JS=$(settings_of "$OUT")
[ "$(jq_py "$JS" 'd["sandbox"]["enabled"]')" = false ] && ok "glm-full: Claude Bash sandbox off" || bad "glm-full: sandbox block wrong: ${JS:0:200}"
m=$(has_all "$JS" 'd["permissions"]["deny"]' "Edit(/$REPO/.git/hooks/**)" "Edit(/$REPO/.git/config)" \
  "Edit(/$REPO/.claude/settings.json)" "Edit(/$REPO/.claude/hooks/**)" "Edit(/$HOME/.claude/**)" \
  "Edit(/$HOME/.ssh/**)" "Edit(/$HOME/.bashrc)" "Edit(/$HOME/.profile)")
[ "$m" = "missing=[]" ] && ok "glm-full: Edit/Write deny list kept" || bad "glm-full: permissions.deny $m"
case "$OUT" in *"MAILBOX_SESSION=gf-lane"*) ok "glm-full: MAILBOX_SESSION=<lane>" ;; *) bad "glm-full: no MAILBOX_SESSION: ${OUT:0:300}" ;; esac
case "$OUT" in *"export PATH=$SAFE_BIN:"*) ok "glm-full: safe-bin rm guard first on PATH" ;; *) bad "glm-full: no safe-bin on PATH: ${OUT:0:400}" ;; esac
case "$OUT" in *"read -rs ANTHROPIC_AUTH_TOKEN"*) ok "glm-full: token via silent prompt like glm" ;; *) bad "glm-full: no silent token prompt: ${OUT:0:300}" ;; esac
case "$OUT" in *"ANTHROPIC_BASE_URL=https://api.z.ai/api/anthropic"*) ok "glm-full: talks to z.ai" ;; *) bad "glm-full: z.ai base url missing: ${OUT:0:300}" ;; esac
case "$OUT" in *"$SENT"*) bad "glm-full: dry-run printed the token" ;; *) ok "glm-full: token absent from dry-run output" ;; esac
case "$OUT" in *WARN*glm-full*fence*) ok "glm-full: warns it runs unfenced" ;; *) bad "glm-full: no unfenced warning: ${OUT:0:300}" ;; esac

# 2. --model passes through
OUT=$(FLEET_ZAI_TOKEN="$SENT" "$EXE" spawn gf-m --socket "$SOCK" --engine glm-full --model glm-5.4 --cwd "$REPO" --dry-run 2>&1) || true
case "$OUT" in *"--model glm-5.4"*) ok "glm-full: --model passes through" ;; *) bad "glm-full: --model lost: ${OUT:0:300}" ;; esac
case "$OUT" in *"--model glm-5.3-flash"*) bad "glm-full: registry model kept alongside --model" ;; *) ok "glm-full: registry model replaced" ;; esac

# 3. never the default
OUT=$("$EXE" spawn gf-d --socket "$SOCK" --cwd "$REPO" --dry-run 2>&1) || true
case "$OUT" in *"api.z.ai"*|*"glm-5"*) bad "default engine is a glm engine: ${OUT:0:300}" ;; *"--model sonnet"*) ok "default engine stays claude-sub" ;; *) bad "default engine unexpected: ${OUT:0:300}" ;; esac

# 4. no token -> 66, as glm
NH="$TD/nohome"; mkdir -p "$NH/.claude"; ln -s "$HOME/.claude/cfn-config" "$NH/.claude/cfn-config"
rc=0; env -u FLEET_ZAI_TOKEN -u ZAI_TOKEN -u TMUX_AGENTS_ZAI_TOKEN HOME="$NH" "$EXE" spawn gf-nt --socket "$SOCK" \
  --engine glm-full --cwd "$REPO" --dry-run >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 66 ] && ok "glm-full without a token exits 66" || bad "glm-full without token rc=$rc"

# 5. --bin must be claude: a fence or another program is refused (deny list would be lost)
rc=0; OUT=$(FLEET_ZAI_TOKEN="$SENT" "$EXE" spawn gf-b --socket "$SOCK" --engine glm-full --bin /bin/cat --cwd "$REPO" --dry-run 2>&1) || rc=$?
[ "$rc" -eq 66 ] && ok "glm-full refuses a non-claude --bin (66)" || bad "glm-full --bin /bin/cat rc=$rc: ${OUT:0:200}"

# 6. plain glm still fenced, even with --bin claude
OUT=$(FLEET_ZAI_TOKEN="$SENT" "$EXE" spawn g-plain --socket "$SOCK" --engine glm --cwd "$REPO" --dry-run 2>&1) || true
case "$OUT" in *"zai-fence.sh claude "*) ok "plain glm still runs inside zai-fence" ;; *) bad "plain glm lost its fence: ${OUT:0:300}" ;; esac
cat > "$TD/claude" <<'FAKE'
#!/usr/bin/env bash
exit 0
FAKE
chmod +x "$TD/claude"
OUT=$(FLEET_ZAI_TOKEN="$SENT" "$EXE" spawn g-bin --socket "$SOCK" --engine glm --bin "$TD/claude" --cwd "$REPO" --dry-run 2>&1) || true
case "$OUT" in *"zai-fence.sh $TD/claude "*) ok "plain glm --bin claude stays inside zai-fence" ;; *) bad "plain glm --bin escaped the fence: ${OUT:0:300}" ;; esac

# 7. live launch with a fake claude: token in env only, never in argv or pane text
cat > "$TD/claude" <<'FAKE'
#!/usr/bin/env bash
case "${ANTHROPIC_AUTH_TOKEN:-}" in zai-sentinel-*) t=tok-ok ;; *) t=tok-missing ;; esac
first=${PATH%%:*}
fence=no; [ -n "${ZAI_FENCE_ACTIVE:-}${ZAI_FENCE_ROOT:-}" ] && fence=yes
printf 'GF-BANNER %s mbx=%s pathfirst=%s fence=%s url=%s\n' "$t" "${MAILBOX_SESSION:-unset}" "$first" "$fence" "${ANTHROPIC_BASE_URL:-unset}"
exec sleep 30
FAKE
chmod +x "$TD/claude"
OUT=$(env -u MAILBOX_SESSION FLEET_ZAI_TOKEN="$SENT" "$EXE" spawn gf-live --socket "$SOCK" --engine glm-full \
  --bin "$TD/claude" --banner-regex 'GF-BANNER' --cwd "$REPO" 2>&1) || true
sleep 0.3
CAP=$(tmux -L "$SOCK" capture-pane -p -J -S -200 -t gf-live 2>/dev/null || true)
PSOUT=$(ps -axww -o command=)
case "$CAP" in *"tok-ok"*) ok "live glm-full: token reaches the engine env" ;; *) bad "live: token missing: out=${OUT:0:300} pane=${CAP:0:300}" ;; esac
case "$CAP" in *"mbx=gf-live"*) ok "live glm-full: MAILBOX_SESSION=gf-live" ;; *) bad "live: mbx wrong: ${CAP:0:300}" ;; esac
case "$CAP" in *"pathfirst=$SAFE_BIN "*) ok "live glm-full: safe-bin first on PATH" ;; *) bad "live: PATH head wrong: ${CAP:0:300}" ;; esac
case "$CAP" in *"url=https://api.z.ai/api/anthropic"*) ok "live glm-full: z.ai base url set" ;; *) bad "live: base url wrong: ${CAP:0:300}" ;; esac
case "$CAP" in *"$SENT"*) bad "live: token visible in the pane (typed command)" ;; *GF-BANNER*) ok "live glm-full: token absent from the typed pane command" ;; *) bad "live: pane empty, check examined nothing" ;; esac
case "$OUT" in *"$SENT"*) bad "live: token printed by spawn" ;; *) ok "live glm-full: token absent from spawn output" ;; esac
case "$PSOUT" in *"$SENT"*) bad "live: token visible in a process argv" ;; *) ok "live glm-full: token absent from every argv" ;; esac
case "$PSOUT" in *"zai-fence.sh"*"$TD/claude"*) bad "live: glm-full ran inside zai-fence" ;; *) ok "live glm-full: not wrapped in zai-fence" ;; esac

echo "== results: $PASS/$TOTAL passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
