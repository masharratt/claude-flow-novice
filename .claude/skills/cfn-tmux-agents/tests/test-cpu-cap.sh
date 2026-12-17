#!/usr/bin/env bash
# cfn-tmux-agents: spawn --cpu-cap CORES starts the lane inside a CPU-capped
# systemd user scope named cfn-lane-<lane>.scope, from OUTSIDE the lane's sandbox.
#
# Request (mdtwii-simplify-desk, 2026-12-17): MDTWII's router caps CPU per job
# with systemd-run --user --scope, which needs the user D-Bus. Opening the bus to
# sandboxed lanes would let a lane run any program outside its sandbox
# (systemd-run --user without --scope), so Michael chose to cap the lane from
# outside at spawn instead (question tool, 2026-12-17 9:52 AM PST).
# Run: $HOME/.claude/skills/cfn-tmux-agents/tests/test-cpu-cap.sh

set -euo pipefail

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SKILL_DIR/../../cfn-scripts/lib/safe-rm.sh" || exit 1  # cfn_safe_rm_tmp
source "$SKILL_DIR/tests/lib-sockets.sh" || exit 1
tt_sock_init || exit 1
EXE="$SKILL_DIR/execute.sh"
SOCK="tagents-cpucap-$$"
export TMUX_AGENTS_BANNER_TIMEOUT=6
export TMUX_AGENTS_TRUST_TIMEOUT=1
export TMUX_AGENTS_AUTH_TIMEOUT=1

TD=$(mktemp -d) || exit 1
PASS=0 FAIL=0 TOTAL=0 SKIP=0
cleanup() {
  tmux -L "$SOCK" kill-server 2>/dev/null || true
  tt_sock_cleanup
  cfn_safe_rm_tmp "$TD"
}
trap cleanup EXIT
ok()  { TOTAL=$((TOTAL+1)); PASS=$((PASS+1)); echo "  PASS: $1"; }
bad() { TOTAL=$((TOTAL+1)); FAIL=$((FAIL+1)); echo "  FAIL: $1"; }

echo "== cfn-tmux-agents cpu-cap tests (socket: $SOCK) =="

# Engine: prints its cgroup and that cgroup's cpu.max, then idles.
cat > "$TD/eng" <<'FAKE'
#!/usr/bin/env bash
cg=$(sed -n 's/^0:://p' /proc/self/cgroup)
echo "CAP-BANNER cg=$cg max=$(cat "/sys/fs/cgroup$cg/cpu.max" 2>/dev/null || echo none)"
sleep 30
FAKE
chmod +x "$TD/eng"
# Fake systemd-run: logs each call; the probe (last word "true") obeys FAKE_PROBE_RC.
cat > "$TD/sdrun" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_LOG"
[ "${!#}" = true ] && exit "${FAKE_PROBE_RC:-0}"
while [ "$1" != -- ]; do shift; done; shift
exec "$@"
FAKE
chmod +x "$TD/sdrun"
mkdir -p "$TD/repo" && git -C "$TD/repo" init -q

spawn() { # NAME [env...] -- [spawn args...]: rc in SRC, output in SOUT
  local name="$1"; shift
  local -a envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ $# -gt 0 ] && shift
  SRC=0; SOUT=$(env ${envs[@]+"${envs[@]}"} "$EXE" spawn "$name" --socket "$SOCK" --bin "$TD/eng" --banner-regex 'CAP-BANNER' --cwd "$TD/repo" "$@" 2>&1) || SRC=$?
}
pane() { sleep 0.3; tmux -L "$SOCK" capture-pane -p -J -t "$1" 2>/dev/null | tr -d '\n' || true; }  # -J + no newlines: long lines wrap

# 1. dry-run names the scope and the quota.
spawn dry1 -- --cpu-cap 4 --dry-run
case "$SOUT" in *"--user --scope --quiet --collect --unit=cfn-lane-dry1 -p CPUQuota=400% -- "*) ok "dry-run wraps the lane in cfn-lane-dry1 at CPUQuota=400%" ;;
  *) bad "dry-run lacks the capped scope: rc=$SRC ${SOUT:0:400}" ;; esac

# 2. no flag: no scope wrapper.
spawn dry2 -- --dry-run
case "$SOUT" in *systemd-run*) bad "uncapped spawn mentions systemd-run: ${SOUT:0:300}" ;; *) ok "no --cpu-cap, no scope wrapper" ;; esac

# 3. bad values refused with 64, nothing spawned.
for v in 0 abc 2.5 -1 99999; do
  spawn badv -- --cpu-cap "$v" --dry-run
  [ "$SRC" -eq 64 ] && ok "--cpu-cap '$v' refused with 64" || bad "--cpu-cap '$v': want 64, got $SRC: ${SOUT:0:200}"
done

# 4. live spawn through the fake: lane runs inside the wrapper with the right arguments.
: > "$TD/log"
spawn live1 FAKE_LOG="$TD/log" TMUX_AGENTS_SYSTEMD_RUN="$TD/sdrun" -- --cpu-cap 3
P=$(pane live1)
case "$P" in *CAP-BANNER*) ok "capped lane starts (banner seen)" ;; *) bad "capped lane did not start: rc=$SRC ${SOUT:0:300} pane=${P:0:200}" ;; esac
grep -q -- "--user --scope --quiet --collect --unit=cfn-lane-live1 -p CPUQuota=300% -- " "$TD/log" \
  && ok "lane launched through systemd-run with unit cfn-lane-live1, CPUQuota=300%" \
  || bad "launch call missing: log=$(cat "$TD/log")"

# 5. scope unavailable: refuse with 66 before creating the session.
spawn live2 FAKE_LOG="$TD/log" FAKE_PROBE_RC=1 TMUX_AGENTS_SYSTEMD_RUN="$TD/sdrun" -- --cpu-cap 2
[ "$SRC" -eq 66 ] && ok "unavailable scope refused with 66" || bad "want 66, got $SRC: ${SOUT:0:200}"
case "$SOUT" in *systemd-run*) ok "refusal names systemd-run" ;; *) bad "refusal does not name systemd-run: ${SOUT:0:200}" ;; esac
tmux -L "$SOCK" has-session -t live2 2>/dev/null && bad "refused spawn created a session" || ok "refused spawn created no session"

# 6. real smoke: the lane's own cgroup is the named scope with the quota set.
if systemd-run --user --scope --quiet --collect true >/dev/null 2>&1; then
  spawn real1 -- --cpu-cap 2
  P=$(pane real1)
  case "$P" in *"cg="*"/cfn-lane-real1.scope max=200000 100000"*) ok "real scope cfn-lane-real1.scope has cpu.max 200000 100000" ;;
    *) bad "real scope wrong: rc=$SRC pane=${P:0:300}" ;; esac
  tmux -L "$SOCK" kill-session -t real1 2>/dev/null || true
else
  SKIP=$((SKIP+1)); echo "  SKIP: real smoke (systemd-run --user --scope unavailable here)"
fi

echo "== $PASS/$TOTAL passed, $FAIL failed, $SKIP skipped =="
[ "$FAIL" -eq 0 ]
