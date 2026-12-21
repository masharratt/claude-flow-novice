#!/usr/bin/env bash
# tests/test-desktop-work.sh
# Desktop "work" layout: one tmux session per project, one window per Claude chat, a snapshot
# timer that records every chat (Claude and Codex), and an automatic restore after reboot that
# resumes each chat.
# Offline: a private tmux socket (-L) and a fake claude that registers itself the way the real
# one does (~/.claude/sessions/<pid>.json with pid, sessionId, cwd, procStart). Never touches the
# default tmux socket or real chats.
set -euo pipefail
PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
D="$PROJECT_ROOT/.claude/cfn-scripts/desktop-work"
WORK="$D/work.sh"

# shellcheck source=../.claude/cfn-scripts/lib/safe-rm.sh
source "$PROJECT_ROOT/.claude/cfn-scripts/lib/safe-rm.sh"

command -v tmux >/dev/null 2>&1 || { echo "SKIP: tmux not installed"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq not installed"; exit 0; }

TEST_TMP=$(mktemp -d "${TMPDIR:-/tmp}/desktop-work.XXXXXX") || exit 1
TEST_TMP=$(cd -P "$TEST_TMP" && pwd -P) || exit 1
SOCK="dwtest-$$"
cleanup() {
  tmux -L "$SOCK" kill-server >/dev/null 2>&1 || true
  cfn_safe_rm_tmp "$TEST_TMP"
}
trap cleanup EXIT

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); echo "  ok   $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; [ -n "${2:-}" ] && echo "       $2"; return 0; }
check_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected [$3] got [$2]"; fi; }
check_has() { case "$2" in *"$3"*) pass "$1" ;; *) fail "$1" "missing [$3] in [$2]" ;; esac; }
check_lacks() { case "$2" in *"$3"*) fail "$1" "unexpected [$3] in [$2]" ;; *) pass "$1" ;; esac; }

H="$TEST_TMP/home"; mkdir -p "$H"
SESS="$TEST_TMP/sessions"; mkdir -p "$SESS"
STATE="$TEST_TMP/state"
BOOT="$TEST_TMP/boot_id"; echo boot-1 > "$BOOT"
LOG="$TEST_TMP/claude-calls"; : > "$LOG"
PROJ="$TEST_TMP/projects"; mkdir -p "$PROJ/Alpha" "$PROJ/beta-two/sub"

# Fake claude: logs its argv and cwd, registers like the real CLI, then waits.
BIN="$TEST_TMP/bin"; mkdir -p "$BIN"
cat > "$BIN/fake-claude" <<EOF
#!/usr/bin/env bash
id=""; prev=""
for a in "\$@"; do [ "\$prev" = --resume ] && id="\$a"; prev="\$a"; done
[ -n "\$id" ] || id="new-\$\$"
printf '%s|%s\n' "\$PWD" "\$*" >> "$LOG"
ps=\$(awk '{print \$22}' /proc/\$\$/stat)
printf '{"pid":%s,"sessionId":"%s","cwd":"%s","procStart":"%s","kind":"interactive"}\n' "\$\$" "\$id" "\$PWD" "\$ps" > "$SESS/\$\$.json"
exec sleep 600
EOF
chmod +x "$BIN/fake-claude"

export WORK_TMUX_SOCKET="$SOCK" WORK_SESSIONS_DIR="$SESS" WORK_STATE_DIR="$STATE" \
  WORK_BOOT_ID_FILE="$BOOT" WORK_CLAUDE="$BIN/fake-claude" WORK_PROJECTS_DIR="$PROJ" \
  WORK_STAGGER=0 WORK_WAIT_MOUNTS="" WORK_MOUNT_TIMEOUT=1 WORK_NO_ATTACH=1 WORK_SHELL=bash
t() { tmux -L "$SOCK" "$@"; }
work() { set +e; OUT=$(HOME="$H" bash "$WORK" "$@" 2>&1); RC=$?; set -e; }
# Wait until N fake claudes have registered.
wait_chats() { local _; for _ in $(seq 50); do [ "$(find "$SESS" -name '*.json' | wc -l)" -ge "$1" ] && return 0; sleep 0.1; done; return 1; }
windows() { t list-windows -a -F '#{session_name}:#{window_name}' 2>/dev/null | sort | tr '\n' ' '; }

echo "== snapshot"
# GIVEN two chats in project Alpha and one in beta-two/sub, plus a plain shell window
t new-session -d -s alpha -n Master -c "$PROJ/Alpha" "$BIN/fake-claude --resume id-a1"
t new-window -t alpha: -n Desk -c "$PROJ/Alpha" "bash -c '$BIN/fake-claude --resume id-a2'"
t new-window -t alpha: -n shell -c "$PROJ/Alpha"
# A one-window session from the old dsp layout (named with a tag) joins its project's session on restore.
t new-session -d -s alpha-4d -n Look -c "$PROJ/Alpha" "$BIN/fake-claude --resume id-a3"
t new-session -d -s beta-two -n Work -c "$PROJ/beta-two/sub" "$BIN/fake-claude --resume id-b1"
wait_chats 4 || fail "fake claudes registered"
# A stale registration whose process is gone must be ignored.
printf '{"pid":999999,"sessionId":"id-dead","cwd":"/x","procStart":"1"}\n' > "$SESS/999999.json"

work snapshot
check_eq "first snapshot: exit 0" "$RC" "0"
SNAP="$STATE/snapshot.json"
check_eq "snapshot written" "$([ -f "$SNAP" ] && echo yes)" "yes"
check_eq "records 4 chats, not the shell window" "$(jq '.chats | length' "$SNAP" 2>/dev/null)" "4"
check_eq "chat ids in window order" "$(jq -r '[.chats[].session_id] | join(",")' "$SNAP" 2>/dev/null)" "id-a1,id-a2,id-a3,id-b1"
check_eq "records old session name" "$(jq -r '.chats[] | select(.session_id=="id-a3") | .session' "$SNAP" 2>/dev/null)" "alpha-4d"
check_eq "nested claude (pane runs a shell) found" "$(jq -r '.chats[] | select(.session_id=="id-a2") | .window' "$SNAP" 2>/dev/null)" "Desk"
check_eq "records claude cwd" "$(jq -r '.chats[] | select(.session_id=="id-b1") | .cwd' "$SNAP" 2>/dev/null)" "$PROJ/beta-two/sub"
check_eq "records tmux session" "$(jq -r '.chats[] | select(.session_id=="id-b1") | .session' "$SNAP" 2>/dev/null)" "beta-two"
check_lacks "stale registration ignored" "$(cat "$SNAP" 2>/dev/null)" "id-dead"


echo "== snapshot guards"
cp "$SNAP" "$TEST_TMP/good.json" 2>/dev/null || echo '{"chats":[]}' > "$TEST_TMP/good.json"
# New boot, restore has not run yet: a good snapshot must not be replaced.
echo boot-2 > "$BOOT"
t kill-window -t alpha:Desk
work snapshot
check_eq "before restore this boot: snapshot kept" "$(jq '.chats | length' "$SNAP")" "4"
check_has "says why it skipped" "$OUT" "restore"
echo boot-1 > "$BOOT"; echo boot-1 > "$STATE/restored-boot"
work snapshot
check_eq "after restore this boot: snapshot follows live chats" "$(jq '.chats | length' "$SNAP")" "3"
check_eq "previous snapshot kept" "$(jq '.chats | length' "$STATE/snapshot.prev.json" 2>/dev/null)" "4"
# Nothing running: never overwrite with an empty snapshot.
t kill-server; sleep 0.3
work snapshot
check_eq "no chats: exit 0" "$RC" "0"
check_eq "no chats: snapshot not emptied" "$(jq '.chats | length' "$SNAP")" "3"
check_has "no chats: says so" "$OUT" "no chats"

echo "== restore"
cp "$TEST_TMP/good.json" "$SNAP"
find "$SESS" -name '*.json' -delete; : > "$LOG"
echo boot-3 > "$BOOT"
work restore
check_eq "restore: exit 0" "$RC" "0"
wait_chats 4 || fail "restored chats registered" "$(cat "$LOG")"
check_eq "one session per project, one window per chat" "$(windows)" "alpha:Desk alpha:Look alpha:Master beta-two:Work "
check_has "resumes the old conversation with skip-permissions" "$(cat "$LOG")" "$PROJ/Alpha|--dangerously-skip-permissions --resume id-a1"
check_has "starts in the chat's own folder" "$(cat "$LOG")" "$PROJ/beta-two/sub|--dangerously-skip-permissions --resume id-b1"
check_eq "marks restore done for this boot" "$(cat "$STATE/restored-boot" 2>/dev/null)" "boot-3"
check_eq "snapshot untouched by restore" "$(jq '.chats | length' "$SNAP")" "4"

echo "== restore is idempotent"
: > "$LOG"
work restore
sleep 0.5
check_eq "second restore: exit 0" "$RC" "0"
check_eq "second restore starts nothing" "$(cat "$LOG")" ""
check_eq "same windows" "$(windows)" "alpha:Desk alpha:Look alpha:Master beta-two:Work "
check_has "reports skipped chats" "$OUT" "already running"

echo "== restore waits for disks, then goes anyway"
t kill-server; sleep 0.3; find "$SESS" -name '*.json' -delete; : > "$LOG"
set +e
OUT=$(HOME="$H" WORK_WAIT_MOUNTS="$TEST_TMP/not-a-mount" WORK_MOUNT_TIMEOUT=1 WORK_MOUNT_TRIGGER=true bash "$WORK" restore 2>&1); RC=$?
set -e
check_eq "missing disk: still exit 0" "$RC" "0"
check_has "missing disk: logged" "$OUT" "not mounted"
wait_chats 4 || fail "chats restored after disk timeout"
check_eq "missing disk: chats restored anyway" "$(windows)" "alpha:Desk alpha:Look alpha:Master beta-two:Work "
check_has "log file kept" "$(cat "$STATE/work.log" 2>/dev/null)" "not mounted"

echo "== restore with no snapshot"
mv "$SNAP" "$TEST_TMP/snap.bak"; echo boot-4 > "$BOOT"
work restore
check_eq "no snapshot: exit 0" "$RC" "0"
check_eq "no snapshot: still marks this boot done" "$(cat "$STATE/restored-boot")" "boot-4"
mv "$TEST_TMP/snap.bak" "$SNAP"

echo "== codex windows: snapshot"
# Fake codex: like the real CLI it holds its conversation file (rollout) open once a turn has
# run; a fresh window that has not run a turn has no file yet. It logs cwd, mail name, whether
# OPENAI_API_KEY reached it, and its argv. A subagent rollout is held open too, as real Codex does.
t kill-server >/dev/null 2>&1 || true; sleep 0.3; find "$SESS" -name '*.json' -delete; : > "$LOG"
CXR="$TEST_TMP/rollouts"; mkdir -p "$CXR"; CXLOG="$TEST_TMP/codex-calls"; : > "$CXLOG"
LNLOG="$TEST_TMP/launcher-calls"; : > "$LNLOG"
export CXR CXLOG LNLOG WORK_CODEX="$BIN/codex"
cat > "$BIN/codex" <<'EOF'
#!/usr/bin/env bash
id=""; prev=""
for a in "$@"; do [ "$prev" = resume ] && id="$a"; prev="$a"; done
[ -n "$id" ] || id="${FAKE_CODEX_ID:-}"
printf '%s|%s|%s|%s\n' "$PWD" "${MAILBOX_SESSION:-}" "${OPENAI_API_KEY:+KEY}" "$*" >> "$CXLOG"
if [ -n "$id" ]; then
  s="$CXR/rollout-2026-01-01T00-00-00-sub-$id.jsonl"
  printf '{"type":"session_meta","payload":{"id":"sub-%s","thread_source":"subagent"}}\n' "$id" > "$s"
  exec 8<"$s"
  f="$CXR/rollout-2026-01-01T00-00-00-$id.jsonl"
  [ -f "$f" ] || printf '{"type":"session_meta","payload":{"id":"%s","thread_source":"user"}}\n' "$id" > "$f"
  exec 7<"$f"
fi
sleep 600 & wait
EOF
chmod +x "$BIN/codex"
# Fake codex-mail.sh launcher: runs codex in the foreground with its own flags, like the real one.
cat > "$BIN/codex-mail.sh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "\$LNLOG"
name=""; [ "\$1" = --name ] && { name=\$2; shift 2; }; [ "\$1" = -- ] && shift
MAILBOX_SESSION="\$name" "$BIN/codex" -c notify=x "\$@"
EOF
chmod +x "$BIN/codex-mail.sh"
wait_codex() { local _; for _ in $(seq 50); do [ "$(wc -l < "$CXLOG")" -ge "$1" ] && return 0; sleep 0.1; done; return 1; }
echo boot-5 > "$BOOT"; echo boot-5 > "$STATE/restored-boot"
# A: resumed desk with mail name, flags and a start prompt. Lives in session "desks", folder Alpha.
t new-session -d -s desks -n astra-a -c "$PROJ/Alpha" "env MAILBOX_SESSION=desk-a $BIN/codex resume cx-a1 -m astra -c x=1 -s danger-full-access 'go on'; exec bash"
# B: fresh codex that has run a turn; --add-dir must come back as writable roots (resume rejects it).
t new-window -t desks: -n astra-b -c "$PROJ/beta-two" "FAKE_CODEX_ID=cx-b1 $BIN/codex -m astra --add-dir /tmp/extra 'first prompt'"
# C: codex exec is a one-shot job, not a chat.
t new-window -t desks: -n job -c "$PROJ/Alpha" "FAKE_CODEX_ID=cx-c1 $BIN/codex exec 'do stuff'"
# D: started through the mail launcher.
t new-window -t desks: -n mail-d -c "$PROJ/Alpha" "$BIN/codex-mail.sh --name desk-d -- resume cx-d1 -m astra"
# E: fresh window with no turn yet: nothing to resume.
t new-window -t desks: -n fresh -c "$PROJ/Alpha" "$BIN/codex -m astra"
# Plus one claude chat, to show both kinds share one snapshot.
t new-window -t desks: -n claude -c "$PROJ/Alpha" "$BIN/fake-claude --resume id-c9"
wait_codex 5 || fail "fake codex windows started" "$(cat "$CXLOG")"
wait_chats 1 || fail "claude in codex test registered"
work snapshot
check_eq "codex snapshot: exit 0" "$RC" "0"
check_eq "codex: records chats with a conversation (A B D + claude)" "$(jq -r '[.chats[].session_id] | sort | join(",")' "$SNAP" 2>/dev/null)" "cx-a1,cx-b1,cx-d1,id-c9"
check_eq "codex: kind recorded" "$(jq -r '.chats[] | select(.session_id=="cx-a1") | .kind' "$SNAP" 2>/dev/null)" "codex"
check_eq "codex: main thread, not the subagent" "$(jq -r '.chats[] | select(.window=="astra-b") | .session_id' "$SNAP" 2>/dev/null)" "cx-b1"
check_eq "codex: mail name recorded" "$(jq -r '.chats[] | select(.session_id=="cx-a1") | .mailbox' "$SNAP" 2>/dev/null)" "desk-a"
check_eq "codex: flags kept, prompt and resume id dropped" "$(jq -c '.chats[] | select(.session_id=="cx-a1") | .args' "$SNAP" 2>/dev/null)" '["-m","astra","-c","x=1","-s","danger-full-access"]'
check_eq "codex: launcher recorded" "$(jq -r '.chats[] | select(.session_id=="cx-d1") | .launcher' "$SNAP" 2>/dev/null)" "$BIN/codex-mail.sh"
check_eq "codex: cwd recorded" "$(jq -r '.chats[] | select(.session_id=="cx-b1") | .cwd' "$SNAP" 2>/dev/null)" "$PROJ/beta-two"

echo "== codex windows: restore"
t kill-server; sleep 0.3; find "$SESS" -name '*.json' -delete; : > "$LOG"; : > "$CXLOG"; : > "$LNLOG"
echo boot-6 > "$BOOT"
set +e; OUT=$(HOME="$H" OPENAI_API_KEY=sk-test bash "$WORK" restore 2>&1); RC=$?; set -e
check_eq "codex restore: exit 0" "$RC" "0"
wait_codex 3 || fail "codex windows restored" "$(cat "$CXLOG")"
wait_chats 1 || fail "claude restored next to codex"
CX=$(cat "$CXLOG")
check_has "A resumed with its flags, in its folder, with its mail name" "$CX" "$PROJ/Alpha|desk-a||resume cx-a1 -m astra -c x=1 -s danger-full-access"
check_lacks "start prompt not replayed" "$CX" "go on"
check_has "B resumed, add-dir turned into writable roots" "$CX" "$PROJ/beta-two|||resume cx-b1 -m astra -c sandbox_workspace_write.writable_roots=[\"/tmp/extra\"]"
check_lacks "OPENAI_API_KEY never reaches codex" "$CX" "|KEY|"
check_has "D restarted through its mail launcher" "$(cat "$LNLOG")" "--name desk-d -- resume cx-d1 -c notify=x -m astra"
check_lacks "exec job not restored" "$CX" "cx-c1"
check_has "codex windows keep their session and name" "$(windows)" "desks:astra-a desks:astra-b"
check_has "claude chat restored too" "$(cat "$LOG")" "--resume id-c9"

echo "== codex windows: restore is idempotent"
: > "$CXLOG"; : > "$LNLOG"
work restore
sleep 0.5
check_eq "second restore starts no codex" "$(cat "$CXLOG")" ""
check_has "reports codex chats as running" "$OUT" "already running 4"

echo "== open (dsp/dspr): new window in the project's session"
t kill-server; sleep 0.3; find "$SESS" -name '*.json' -delete; : > "$LOG"
set +e
OUT=$(cd "$PROJ/Alpha" && HOME="$H" bash "$WORK" open -- "$BIN/fake-claude" --resume id-x 2>&1); RC=$?
set -e
check_eq "open with no session: exit 0" "$RC" "0"
check_eq "creates the project session" "$(t list-sessions -F '#{session_name}' 2>/dev/null | tr '\n' ' ')" "alpha "
set +e
OUT=$(cd "$PROJ/Alpha" && HOME="$H" bash "$WORK" open --name 3d -- "$BIN/fake-claude" --resume id-y 2>&1); RC=$?
set -e
check_eq "second open: exit 0" "$RC" "0"
check_eq "second chat is a window, not a new session" "$(t list-sessions -F '#{session_name}' | tr '\n' ' ')" "alpha "
check_eq "two windows in alpha" "$(t list-windows -t alpha -F x | wc -l | tr -d ' ')" "2"
check_has "tag becomes the window name" "$(windows)" "alpha:3d"
# An existing project session is reused, even from a subfolder (no duplicate session).
set +e
OUT=$(cd "$PROJ/beta-two/sub" && HOME="$H" bash "$WORK" open -- "$BIN/fake-claude" --resume id-z 2>&1)
OUT=$(cd "$PROJ/beta-two" && HOME="$H" bash "$WORK" open -- "$BIN/fake-claude" --resume id-w 2>&1)
set -e
check_eq "subfolder chat joins the project session" "$(t list-sessions -F '#{session_name}' | tr '\n' ' ')" "alpha beta-two "
wait_chats 2 || fail "opened chats registered"
check_has "opened in the current folder" "$(cat "$LOG")" "$PROJ/Alpha|--resume id-y"

echo "== project list"
work list
check_has "lists projects folder" "$OUT" "Alpha"
check_has "lists beta-two" "$OUT" "beta-two"
check_has "shows open chat count" "$OUT" "2 chats"

echo "== install (temp HOME, no systemd)"
H2="$TEST_TMP/home2"; mkdir -p "$H2"
printf 'set -g history-limit 5000\n' > "$H2/.tmux.conf"
set +e
OUT=$(HOME="$H2" WORK_NO_SYSTEMD=1 bash "$D/install.sh" 2>&1); RC=$?
set -e
check_eq "install: exit 0" "$RC" "0"
check_eq "work command linked" "$(readlink "$H2/.local/bin/work" 2>/dev/null)" "$WORK"
check_has "tmux mouse mode on (click tabs)" "$(cat "$H2/.tmux.conf")" "set -g mouse on"
check_has "existing tmux.conf kept" "$(cat "$H2/.tmux.conf")" "history-limit 5000"
check_eq "tmux.conf backed up" "$(find "$H2" -maxdepth 1 -name '.tmux.conf.bak-*' | wc -l | tr -d ' ')" "1"
check_has "units copied" "$(ls "$H2/.config/systemd/user" 2>/dev/null | tr '\n' ' ')" "work-restore.service work-snapshot.service work-snapshot.timer"
set +e
OUT=$(HOME="$H2" WORK_NO_SYSTEMD=1 bash "$D/install.sh" 2>&1); RC=$?
set -e
check_eq "install twice: mouse line once" "$(grep -c 'set -g mouse on' "$H2/.tmux.conf")" "1"
H3="$TEST_TMP/home3"; mkdir -p "$H3"
set +e; HOME="$H3" WORK_NO_SYSTEMD=1 bash "$D/install.sh" >/dev/null 2>&1; set -e
check_has "no tmux.conf: created with mouse on" "$(cat "$H3/.tmux.conf" 2>/dev/null)" "set -g mouse on"

echo "== units"
check_has "snapshot timer every 2 minutes" "$(cat "$D/work-snapshot.timer" 2>/dev/null)" "OnUnitActiveSec=2min"
check_has "restore runs at login" "$(cat "$D/work-restore.service" 2>/dev/null)" "WantedBy=default.target"
check_has "restore leaves tmux running when the unit ends" "$(cat "$D/work-restore.service" 2>/dev/null)" "KillMode=process"

echo
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
