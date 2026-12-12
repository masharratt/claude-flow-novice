#!/usr/bin/env bash
# cfn-tmux-agents exact-target tests (2026-12-12, MDTWII tools desk).
# When a lane is missing, tmux's -t NAME falls back to a PREFIX match, so
# 'kill rev-lane-x --socket S' killed rev-lane-x-r2. Every command must treat the
# absent lane as not found (rc 65) and leave the longer lane alone.
# Real tmux on private sockets inside a private TMUX_TMPDIR.
# Run: $HOME/.claude/skills/cfn-tmux-agents/tests/test-exact-target.sh

set -euo pipefail

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../../../cfn-scripts/lib/safe-rm.sh
source "$SKILL_DIR/../../cfn-scripts/lib/safe-rm.sh" || exit 1
EXE="$SKILL_DIR/execute.sh"
FAKE="$SKILL_DIR/tests/fake-engine.sh"
unset TMUX_AGENTS_SOCKET

TD=$(mktemp -d) || exit 1
export TMUX_TMPDIR="$TD/tmux"
mkdir -p "$TMUX_TMPDIR" "$TD/out"
export TMUX_AGENTS_OUTBOX_ROOT="$TD/out"
SD="$TMUX_TMPDIR/tmux-$(id -u)"
case "$SD" in
  "/tmp/tmux-$(id -u)"|"${TMPDIR:-/tmp}/tmux-$(id -u)") echo "refusing: real socket dir ($SD)" >&2; exit 2 ;;
esac

PASS=0 FAIL=0 TOTAL=0
cleanup() {
  local s
  for s in "$SD"/*; do
    [ -S "$s" ] || continue
    tmux -S "$s" kill-server 2>/dev/null || true
  done
  cfn_safe_rm_tmp "$TD"
}
trap cleanup EXIT
ok()  { TOTAL=$((TOTAL+1)); PASS=$((PASS+1)); echo "  PASS: $1"; }
bad() { TOTAL=$((TOTAL+1)); FAIL=$((FAIL+1)); echo "  FAIL: $1"; }
has() { tmux -L "$1" has-session -t "=$2" 2>/dev/null; }
mk()  { tmux -L "$1" new-session -d -s "$2" "$FAKE"; }

# a) forced shared socket: r2 exists, x does not
S=shared-a
mk "$S" rev-lane-x-r2
sleep 0.3
rc=0; OUT=$("$EXE" kill rev-lane-x --socket "$S" 2>&1) || rc=$?
[ "$rc" -eq 65 ] && ok "a: kill absent lane on forced socket exits 65" || bad "a: rc=$rc: $OUT"
case "$OUT" in *"kill: no session 'rev-lane-x' on"*"(already gone)"*) ok "a: message says no session, already gone" ;; *) bad "a: message: $OUT" ;; esac
has "$S" rev-lane-x-r2 && ok "a: rev-lane-x-r2 still exists" || bad "a: rev-lane-x-r2 was killed"

# b) per-lane sockets, no --socket
mk tmux-agents-rev-lane-y-r2 rev-lane-y-r2
sleep 0.3
rc=0; OUT=$("$EXE" kill rev-lane-y 2>&1) || rc=$?
[ "$rc" -eq 65 ] && ok "b: kill absent lane (per-lane sockets) exits 65" || bad "b: rc=$rc: $OUT"
has tmux-agents-rev-lane-y-r2 rev-lane-y-r2 && ok "b: rev-lane-y-r2 still exists" || bad "b: rev-lane-y-r2 was killed"
# b2) longer lane on the legacy shared socket
mk tmux-agents rev-lane-z-r2
sleep 0.3
rc=0; OUT=$("$EXE" kill rev-lane-z 2>&1) || rc=$?
[ "$rc" -eq 65 ] && ok "b2: kill absent lane (legacy has longer) exits 65" || bad "b2: rc=$rc: $OUT"
has tmux-agents rev-lane-z-r2 && ok "b2: rev-lane-z-r2 still exists" || bad "b2: rev-lane-z-r2 was killed"

# c) send / capture / status to the absent lane never reach the longer one
rc=0; OUT=$("$EXE" send rev-lane-x "ghost-typed-text" --socket "$S" 2>&1) || rc=$?
[ "$rc" -eq 65 ] && ok "c: send to absent lane exits 65" || bad "c: send rc=$rc: $OUT"
sleep 0.5
tmux -L "$S" capture-pane -p -t '=rev-lane-x-r2:' | grep -q ghost-typed-text \
  && bad "c: text typed into rev-lane-x-r2" || ok "c: nothing typed into rev-lane-x-r2"
rc=0; "$EXE" capture rev-lane-x --socket "$S" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 65 ] && ok "c: capture absent lane exits 65" || bad "c: capture rc=$rc"
rc=0; "$EXE" status rev-lane-x --socket "$S" >/dev/null 2>&1 || rc=$?
[ "$rc" -ne 0 ] && ok "c: status absent lane is nonzero" || bad "c: status reported the longer lane alive"
# the real lane still takes text
"$EXE" send rev-lane-x-r2 "real-lane-text" --socket "$S" >/dev/null 2>&1 && ok "c: send to the real lane works" || bad "c: send to rev-lane-x-r2 failed"
sleep 0.5
tmux -L "$S" capture-pane -p -t '=rev-lane-x-r2:' | grep -q real-lane-text && ok "c: real lane got its text" || bad "c: real lane missing text"

# d) both exist: kill x kills only x
mk "$S" rev-lane-x
sleep 0.3
rc=0; "$EXE" kill rev-lane-x --socket "$S" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 0 ] && ok "d: kill rev-lane-x exits 0" || bad "d: rc=$rc"
has "$S" rev-lane-x && bad "d: rev-lane-x still alive" || ok "d: rev-lane-x gone"
has "$S" rev-lane-x-r2 && ok "d: rev-lane-x-r2 survives" || bad "d: rev-lane-x-r2 killed"

echo ""
echo "Results: $PASS passed, $FAIL failed, $TOTAL total"
[ "$FAIL" -eq 0 ]
