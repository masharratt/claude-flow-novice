#!/usr/bin/env bash
# Tests for the MDTWII memory-rule hooks H1-H14 (cfn-mdtwii-pre-guard.sh, cfn-mdtwii-post-check.sh,
# and H11 in cfn-post-edit-check-hook.sh). Source: MEMORY_AUDIT_2026-12-13.md section 2a.
# Everything runs against a fake HOME, fake MDTWII paths, a fake /proc and stub tmux/crontab on PATH:
# never the real ~/mdtwii-desk-wt, ~/.cache/mdtwii-master, crontab or tmux panes.
# Env MDTWII_TEST_HOOK_DIR points the tests at another hook dir (used to watch them go red against stubs).
# Run: bash tests/test-mdtwii-guards.sh
set -uo pipefail

REPO_ROOT="${MDTWII_TEST_REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
HOOK_DIR="${MDTWII_TEST_HOOK_DIR:-$REPO_ROOT/.claude/hooks}"
PRE="$HOOK_DIR/cfn-mdtwii-pre-guard.sh"
POST="$HOOK_DIR/cfn-mdtwii-post-check.sh"
EDITCHK="$HOOK_DIR/cfn-post-edit-check-hook.sh"

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "ok: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $1"; }

source "$REPO_ROOT/.claude/cfn-scripts/lib/safe-rm.sh" || exit 1  # cfn_safe_rm_tmp
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mdtwii-guards.XXXXXX")" || exit 1
REAL_HOME="$HOME"
trap 'HOME="$REAL_HOME"; cfn_safe_rm_tmp "$WORK"' EXIT

export HOME="$WORK/home"
export MDTWII_MAIN="$WORK/main"
export MDTWII_DESK_WT="$HOME/mdtwii-desk-wt"
export MDTWII_CACHE="$HOME/.cache/mdtwii-master"
export MDTWII_PROC_ROOT="$WORK/proc"
export MDTWII_HOST_IS_DESKTOP=1
unset TMUX_PANE MAILBOX_SESSION CARGO_TARGET_DIR
mkdir -p "$HOME" "$MDTWII_MAIN" "$MDTWII_DESK_WT" "$MDTWII_CACHE" "$MDTWII_PROC_ROOT" "$WORK/other" "$WORK/stubs"
export GIT_CONFIG_GLOBAL="$WORK/gitconfig"
git config --global user.email t@example.com; git config --global user.name t
git config --global init.defaultBranch main

# Stubs: tmux answers display/capture-pane from env; crontab prints STUB_CRONTAB.
cat > "$WORK/stubs/tmux" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  display) echo "${STUB_TMUX_WINDOW:-}" ;;
  capture-pane) printf '%s\n' "${STUB_TMUX_PANE_TEXT:-}" ;;
  *) echo "stub tmux: unexpected $*" >&2; exit 1 ;;
esac
STUB
cat > "$WORK/stubs/crontab" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "${STUB_CRONTAB:-}"
STUB
chmod +x "$WORK/stubs/tmux" "$WORK/stubs/crontab"
export PATH="$WORK/stubs:$PATH"

# payload TOOL KEY VALUE CWD [TRANSCRIPT] -> hook payload JSON
payload() { python3 -c 'import json,sys; t,k,v,c=sys.argv[1:5]; d={"tool_name":t,"tool_input":{k:v},"cwd":c}; d["transcript_path"]=sys.argv[5] if len(sys.argv)>5 else ""; print(json.dumps(d))' "$@"; }

RC=0; ERR=""; OUT=""
pre()  { local p; p=$(payload "$@"); ERR=$(printf '%s' "$p" | bash "$PRE" 2>&1 >/dev/null); RC=$?; }
prebash() { pre Bash command "$1" "${2:-$WORK/other}"; }
postc() { local c="$1"; shift; local p; p=$(payload "$@" "$c"); OUT=$(printf '%s' "$p" | bash "$POST" 2>/dev/null); RC=$?; }
post() { local p; p=$(payload "$@" "$WORK/other"); OUT=$(printf '%s' "$p" | bash "$POST" 2>/dev/null); RC=$?; }

blocks() { # name needle  (uses RC/ERR from the last call)
  [ "$RC" = 2 ] && [[ "$ERR" == *"$2"* ]] && ok "$1" || bad "$1 (rc=$RC err='${ERR:0:160}')"
}
allows() { [ "$RC" = 0 ] && [ -z "$ERR" ] && ok "$1" || bad "$1 (rc=$RC err='${ERR:0:160}')"; }
pblocks() { [ "$RC" = 0 ] && [[ "$OUT" == *'"decision": "block"'* && "$OUT" == *"$2"* ]] && ok "$1" || bad "$1 (rc=$RC out='${OUT:0:160}')"; }
psilent() { [ "$RC" = 0 ] && [ -z "$OUT" ] && ok "$1" || bad "$1 (rc=$RC out='${OUT:0:160}')"; }

mkrepo() { # path ; repo whose .gitignore covers *.cache target extracted
  mkdir -p "$1"; git -C "$1" init -q
  printf '*.cache\ntarget\nextracted\n' > "$1/.gitignore"
  git -C "$1" add .gitignore; git -C "$1" commit -q -m init
}
WT="$MDTWII_DESK_WT"

# ---- H1 worktree removal
# Hook input text only (never executed). RMRF/MKT keep the planted commands off the
# unsafe-rm lint pattern, which scans literal rm/mktemp text in every tests/*.sh.
RMRF="rm -rf"; MKT="mktemp -d"
mkrepo "$WT/wtA"; echo x > "$WT/wtA/keep.cache"
prebash "git worktree remove $WT/wtA"
blocks "H1: worktree remove with ignored file blocked" "H1"
[[ "$ERR" == *keep.cache* ]] && ok "H1: message names the ignored file" || bad "H1: message lacks keep.cache ('$ERR')"
prebash "$RMRF $WT/wtA"
blocks "H1: rm -rf of dirty worktree blocked" "H1"
prebash "cd $WT && $RMRF wtA"
blocks "H1: relative rm after cd blocked" "H1"
mkrepo "$WT/wtB"; mkdir -p "$WT/wtB/real"; ln -s "$WT/wtB/real" "$WT/wtB/target"; ln -s "$WT/wtB/real" "$WT/wtB/extracted"
prebash "git worktree remove $WT/wtB"
allows "H1: only extracted/target links allowed"
mkrepo "$WT/wtC"
STUB_CRONTAB="*/5 * * * * $WT/wtC/tools/x.sh" prebash "git worktree remove $WT/wtC"
blocks "H1: path named in crontab blocked" "crontab"
mkdir -p "$HOME/.config/systemd/user"; echo "ExecStart=$WT/wtC/run.sh" > "$HOME/.config/systemd/user/x.service"
prebash "git worktree remove $WT/wtC"
blocks "H1: path named in systemd user unit blocked" "x.service"
rm -f "$HOME/.config/systemd/user/x.service"
mkrepo "$WT/wtD"; echo "cd $WT/wtD" > "$HOME/.bashrc"
prebash "git -C $MDTWII_MAIN worktree remove --force $WT/wtD"
blocks "H1: path named in .bashrc blocked" ".bashrc"
: > "$HOME/.bashrc"
mkrepo "$WT/wtE"
prebash "git worktree remove $WT/wtE"
allows "H1: clean worktree removal allowed"
prebash "$RMRF $WORK/other/scratch"
allows "H1: unrelated rm allowed"
prebash "$RMRF $WT"
blocks "H1: rm of the whole desk worktree root blocked" "H1"

# ---- H2 tmux send-keys
prebash "tmux send-keys -t mdtwii:master 'hello' Enter" "$MDTWII_MAIN"
blocks "H2: raw send-keys blocked" "H2"
prebash "tmux -L other send -t foo hi" "$MDTWII_MAIN"
blocks "H2: tmux send alias with socket flag blocked" "H2"
prebash "cd /x && tmux send-keys -t 'art desk 2' C-c" "$MDTWII_MAIN"
blocks "H2: send-keys after && blocked" "H2"
prebash "bash -c \"tmux send-keys -t x y\"" "$MDTWII_MAIN"
blocks "H2: send-keys inside bash -c blocked" "H2"
prebash "git commit -m 'never tmux send-keys again'" "$MDTWII_MAIN"
allows "H2: text in a commit message allowed"
prebash "echo tmux send-keys; grep -r 'tmux send-keys' docs" "$MDTWII_MAIN"
allows "H2: echo/grep mention allowed"
prebash "$HOME/.claude/skills/cfn-tmux-agents/execute.sh send mylane 'hi'" "$MDTWII_MAIN"
allows "H2: execute.sh send allowed"
prebash "tmux list-windows -t mdtwii" "$MDTWII_MAIN"
allows "H2: other tmux subcommands allowed"
PROMPT=$'Do you want to proceed?\n❯ 1. Yes\n  2. No'
STUB_TMUX_WINDOW="mdtwii:art desk 2" STUB_TMUX_PANE_TEXT="$PROMPT" prebash "tmux send-keys -t mdtwii:master 1"
allows "H2: art desk answers master permission prompt with 1"
STUB_TMUX_WINDOW="mdtwii:art desk 2" STUB_TMUX_PANE_TEXT="$PROMPT" prebash "tmux send-keys -t mdtwii:0 y Enter"
allows "H2: art desk y Enter to mdtwii:0 allowed"
STUB_TMUX_WINDOW="mdtwii:art desk 2" STUB_TMUX_PANE_TEXT="$PROMPT" prebash "tmux send-keys -t mdtwii:master Escape"
allows "H2: art desk Escape allowed"
STUB_TMUX_WINDOW="mdtwii:art desk 2" STUB_TMUX_PANE_TEXT="$PROMPT" prebash "tmux send-keys -t mdtwii:master 'please stop'"
blocks "H2: art desk free text still blocked" "H2"
STUB_TMUX_WINDOW="mdtwii:art desk 2" STUB_TMUX_PANE_TEXT="$PROMPT" prebash "tmux send-keys -t mdtwii:master 1 2"
blocks "H2: art desk two answers blocked" "H2"
STUB_TMUX_WINDOW="mdtwii:art desk 2" STUB_TMUX_PANE_TEXT="$PROMPT" prebash "tmux send-keys -t 'tools-desk-2' 1" "$MDTWII_MAIN"
blocks "H2: art desk to a non-master target blocked" "H2"
STUB_TMUX_WINDOW="mdtwii:art desk 2" STUB_TMUX_PANE_TEXT="idle prompt, nothing to approve" prebash "tmux send-keys -t mdtwii:master 1"
blocks "H2: art desk with no permission prompt showing blocked" "H2"
STUB_TMUX_WINDOW="mdtwii:tools-desk-2" STUB_TMUX_PANE_TEXT="$PROMPT" prebash "tmux send-keys -t mdtwii:master 1" "$MDTWII_MAIN"
blocks "H2: another desk cannot use the exception" "H2"

# ---- H3 open pictures
prebash "cmd.exe /c start \"\" /mnt/wsl/art/x.png" "$MDTWII_MAIN"
blocks "H3: cmd.exe start on /mnt/wsl blocked" "H3"
prebash "explorer.exe '\\\\wsl.localhost\\Ubuntu\\home\\x.png'" "$MDTWII_MAIN"
blocks "H3: explorer.exe on \\\\wsl path blocked" "H3"
prebash "wslview /mnt/wsl/art/a.png" "$MDTWII_MAIN"
blocks "H3: wslview on /mnt/wsl blocked" "H3"
prebash "wslview https://example.com" "$MDTWII_MAIN"
allows "H3: wslview on a URL allowed"
prebash "tools/art/open_pics.sh /mnt/wsl/art/a.png" "$MDTWII_MAIN"
allows "H3: open_pics.sh allowed"
prebash "cmd.exe /c start https://example.com" "$MDTWII_MAIN"
allows "H3: cmd.exe start of a URL allowed"

# ---- H4 dashboard
prebash "fleet dashboard"
blocks "H4: fleet dashboard blocked" "H4"
prebash "tools/fleet/fleet dashboard --port 9"
blocks "H4: path-qualified fleet dashboard blocked" "H4"
prebash "fleet dashboard --stop"
allows "H4: fleet dashboard --stop allowed"
prebash "fleet status"
allows "H4: fleet status allowed"

# ---- H5 main checkout branch
prebash "git checkout -b landing/x" "$MDTWII_MAIN"
blocks "H5: checkout -b in main checkout blocked" "H5"
prebash "git switch other-branch" "$MDTWII_MAIN"
blocks "H5: switch to another branch blocked" "H5"
prebash "git -C $MDTWII_MAIN switch -c y" "$WORK/other"
blocks "H5: git -C main switch -c blocked" "H5"
prebash "cd $MDTWII_MAIN && git checkout -B z"
blocks "H5: cd main then checkout -B blocked" "H5"
prebash "git switch main" "$MDTWII_MAIN"
allows "H5: switch to main allowed"
prebash "git checkout -- README.md" "$MDTWII_MAIN"
allows "H5: file checkout allowed"
prebash "git checkout -b feature/x" "$WORK/other"
allows "H5: branching outside the main checkout allowed"

# ---- H6 cargo target
prebash "env -u CARGO_TARGET_DIR cargo test" "$MDTWII_MAIN"
blocks "H6: env -u CARGO_TARGET_DIR blocked" "H6"
prebash "CARGO_TARGET_DIR=/mnt/wsl/code/cargo-target/x cargo build" "$MDTWII_MAIN"
blocks "H6: shared target by prefix var blocked" "H6"
prebash "cargo check --target-dir /mnt/wsl/build/cargo-target" "$MDTWII_MAIN"
blocks "H6: --target-dir shared blocked" "H6"
CARGO_TARGET_DIR=/mnt/wsl/code/cargo-target prebash "cargo clippy" "$MDTWII_MAIN"
blocks "H6: inherited shared CARGO_TARGET_DIR blocked" "H6"
prebash "CARGO_TARGET_DIR=/mnt/wsl/code/lane1 cargo check" "$MDTWII_MAIN"
allows "H6: lane-private target allowed"
prebash "cargo fmt --all" "$MDTWII_MAIN"
allows "H6: cargo fmt allowed"
prebash "env -u CARGO_TARGET_DIR cargo test" "$WORK/other"
allows "H6: non-MDTWII cwd allowed"
MDTWII_HOST_IS_DESKTOP=0 prebash "env -u CARGO_TARGET_DIR cargo test" "$MDTWII_MAIN"
allows "H6: not the desktop allowed"

# ---- H7 gate on desktop
prebash "tools/dev/scoped-gate.sh --all" "$MDTWII_MAIN"
blocks "H7: scoped-gate.sh on desktop blocked" "H7"
prebash "bash tools/vps/gate.sh run" "$MDTWII_MAIN"
blocks "H7: bash tools/vps/gate.sh on desktop blocked" "H7"
prebash "ssh server 'tools/vps/gate.sh run'" "$MDTWII_MAIN"
allows "H7: ssh to the server allowed"
MDTWII_HOST_IS_DESKTOP=0 prebash "tools/vps/gate.sh run" "$MDTWII_MAIN"
allows "H7: gate on the server allowed"

# ---- H10 lanes.tsv
pre Write file_path "$MDTWII_CACHE/lanes.tsv" "$WORK/other"
blocks "H10: Write lanes.tsv blocked" "H10"
pre Edit file_path "$MDTWII_CACHE/lanes.tsv" "$WORK/other"
blocks "H10: Edit lanes.tsv blocked" "H10"
pre Write file_path "$MDTWII_CACHE/notes.txt" "$WORK/other"
allows "H10: Write other cache file allowed"
prebash "echo row >> $MDTWII_CACHE/lanes.tsv"
blocks "H10: >> lanes.tsv blocked" "H10"
prebash "sed -i s/a/b/ $MDTWII_CACHE/lanes.tsv"
blocks "H10: sed -i lanes.tsv blocked" "H10"
prebash "printf x | tee -a $MDTWII_CACHE/lanes.tsv"
blocks "H10: tee lanes.tsv blocked" "H10"
prebash "cat $MDTWII_CACHE/lanes.tsv | head -3"
allows "H10: reading lanes.tsv allowed"
prebash "tools/fleet/start-worker.sh lane1"
allows "H10: start-worker.sh allowed"

# ---- H12 EM cancel
mkdir -p "$MDTWII_PROC_ROOT/4242" "$MDTWII_PROC_ROOT/4300"
printf 'bash\0/x/tools/unity/em-queue/desk-em.sh\0--host\0desktop\0jobA\0abcdef1234567\0' > "$MDTWII_PROC_ROOT/4242/cmdline"
printf 'sleep\0100\0' > "$MDTWII_PROC_ROOT/4300/cmdline"
printf 'queued\nUnity started\n' > "$MDTWII_CACHE/em-jobA.out"
prebash "kill 4242"
blocks "H12: kill of started desk-em.sh blocked" "H12"
prebash "kill -9 4242"
blocks "H12: kill -9 of started desk-em.sh blocked" "H12"
prebash "pkill -f desk-em.sh"
blocks "H12: pkill -f desk-em.sh blocked" "H12"
prebash "kill 4300"
allows "H12: kill of an unrelated pid allowed"
printf 'queued\nwaiting: 2 ahead\n' > "$MDTWII_CACHE/em-jobA.out"
prebash "kill 4242"
allows "H12: kill while waiting allowed"
prebash "pkill -f desk-em.sh"
allows "H12: pkill while waiting allowed"
rm -f "$MDTWII_CACHE/em-jobA.out"
prebash "kill 4242"
blocks "H12: kill with no job output file blocked" "H12"
printf 'queued\nUnity started\n' > "$MDTWII_CACHE/em-jobA.out"
TR="$WORK/transcript.jsonl"
python3 - "$TR" <<'PY'
import json, sys
use = {"type": "assistant", "message": {"role": "assistant", "content": [{"type": "tool_use", "id": "call_1", "name": "Bash", "input": {"command": "tools/unity/em-queue/desk-em.sh jobA abcdef1234567", "run_in_background": True}}]}}
res = {"type": "user", "message": {"role": "user", "content": [{"tool_use_id": "call_1", "type": "tool_result", "content": "Command running in background with ID: bg123."}]}, "toolUseResult": {"backgroundTaskId": "bg123"}}
c = {"separators": (",", ":")}
open(sys.argv[1], "w").write(json.dumps(use, **c) + "\n" + json.dumps(res, **c) + "\n")
PY
pre TaskStop task_id bg123 "$WORK/other" "$TR"
blocks "H12: TaskStop of a started desk-em.sh task blocked" "H12"
printf 'queued\nwaiting: 1 ahead\n' > "$MDTWII_CACHE/em-jobA.out"
pre TaskStop task_id bg123 "$WORK/other" "$TR"
allows "H12: TaskStop while waiting allowed"
pre TaskStop task_id unknown999 "$WORK/other" "$TR"
allows "H12: TaskStop of an unrelated task allowed"

# H12, router on (2026-12-16 shipped-s2-em1): the run waits INSIDE tools.router.run, desk-em.sh has not started,
# so there is no 'waiting:' line. Waiting = the router has no desk-em.sh below it; anything unreadable is refused.
proc_add() { # PID PPID word...   ; a stat line plus a NUL-separated cmdline
  local p="$1" pp="$2"; shift 2
  mkdir -p "$MDTWII_PROC_ROOT/$p"
  printf '%s (py thon) S) S %s 1 1 0 -1 0\n' "$p" "$pp" > "$MDTWII_PROC_ROOT/$p/stat"
  printf '%s\0' "$@" > "$MDTWII_PROC_ROOT/$p/cmdline"
}
proc_del() { local p; for p in "$@"; do cfn_safe_rm_tmp "$MDTWII_PROC_ROOT/$p"; done; }
proc_del 4242 4300
rm -f "$MDTWII_CACHE/em-jobA.out"
EMSH=/x/tools/unity/em-queue/desk-em.sh
proc_add 5000 1 python3 -P -B -m tools.router.run --name jobA --sha abcdef1234567 --kind editmode -- bash "$EMSH" jobA abcdef1234567 Filter
proc_add 5001 5000 python3 -P -B -m tools.router.ledger claim --job jobA --kind editmode
proc_add 5002 5001 cat
proc_add 6000 1 sleep 100
prebash "kill 5000"
allows "H12 router: kill while waiting in the router allowed"
prebash "pkill -f desk-em.sh"
allows "H12 router: pkill while waiting in the router allowed"
pre TaskStop task_id bg123 "$WORK/other" "$TR"
allows "H12 router: TaskStop while waiting in the router allowed"
proc_add 5003 5001 python3 -m tools.router.cap -- bash "$EMSH" jobA abcdef1234567 Filter
printf 'waiting: stale line\n' > "$MDTWII_CACHE/em-jobA.out"
prebash "kill 5000"
blocks "H12 router: desk-em.sh below the router refused, whatever the log says" "H12"
pre TaskStop task_id bg123 "$WORK/other" "$TR"
blocks "H12 router: TaskStop with desk-em.sh below the router refused" "H12"
proc_del 5003
proc_add 5004 1 bash "$EMSH" jobA abcdef1234567 Filter
printf 'Unity started\n' > "$MDTWII_CACHE/em-jobA.out"
prebash "kill 5000"
blocks "H12 router: desk-em.sh of the same job cut loose from the router refused" "H12"
proc_del 5004
proc_add 5005 1 bash "$EMSH" jobB abcdef7654321 Filter
prebash "kill 5000"
allows "H12 router: another job's desk-em.sh does not hold this one"
prebash "kill 5005"
blocks "H12 router: plain desk-em.sh keeps the old rule" "H12"
proc_del 5005
rm -f "$MDTWII_PROC_ROOT/5001/stat"
prebash "kill 5000"
blocks "H12 router: unreadable process tree refused" "H12"
pre TaskStop task_id bg123 "$WORK/other" "$TR"
blocks "H12 router: TaskStop with an unreadable process tree refused" "H12"
proc_del 5000 5001 5002 6000

# ---- H13 desk 27 owner
MAILBOX_SESSION=michael/s/mdtwii-27-desk prebash "$HOME/.claude/skills/cfn-tmux-agents/execute.sh spawn claude lane1"
blocks "H13: desk 27 spawn without --owner blocked" "H13"
MAILBOX_SESSION=michael/s/mdtwii-27-desk prebash "execute.sh spawn claude lane1 --owner michael/s/mdtwii-27-desk"
allows "H13: desk 27 spawn with --owner allowed"
MAILBOX_SESSION=michael/s/mdtwii-27-desk prebash "execute.sh spawn claude lane1 --owner=michael/s/mdtwii-27-desk"
allows "H13: --owner= form allowed"
STUB_TMUX_WINDOW="mdtwii:mdtwii-27-desk" prebash "execute.sh spawn claude lane1"
blocks "H13: desk 27 identified by tmux window blocked" "H13"
MAILBOX_SESSION=michael/s/mdtwii-27-desk prebash "execute.sh spawn claude lane1 --owner michael/s/mdtwii-master"
blocks "H13: wrong owner blocked" "H13"
MAILBOX_SESSION=michael/s/mdtwii-master prebash "execute.sh spawn claude lane1"
allows "H13: other sessions unaffected"
MAILBOX_SESSION=michael/s/mdtwii-27-desk prebash "execute.sh send lane1 hi"
allows "H13: desk 27 send unaffected"

# ---- post checks H8 H9 H14
SHA=0123456789abcdef0123456789abcdef01234567
RV="$MDTWII_MAIN/REVIEW_x.md"
printf "PASS '%s'\nbody\n" "$SHA" > "$RV"; post Write file_path "$RV"
pblocks "H8: quoted sha blocked" "H8"
printf "PASS %s\nbody\n" "$SHA" > "$RV"; post Write file_path "$RV"
psilent "H8: plain PASS sha silent"
printf "PASS abc123\n" > "$RV"; post Edit file_path "$RV"
pblocks "H8: short sha blocked (Edit)" "H8"
printf "PASS %s trailing\n" "$SHA" > "$RV"; post Write file_path "$RV"
pblocks "H8: trailing text blocked" "H8"
printf "FAIL needs work\n" > "$RV"; post Write file_path "$RV"
psilent "H8: FAIL first line silent"
printf "PASS 'x'\n" > "$MDTWII_MAIN/foo-REVIEW.md"; post Write file_path "$MDTWII_MAIN/foo-REVIEW.md"
pblocks "H8: *-REVIEW.md covered" "H8"
printf "PASS 'x'\n" > "$MDTWII_MAIN/REVIEW-R2.md"; post Write file_path "$MDTWII_MAIN/REVIEW-R2.md"
pblocks "H8: REVIEW-R*.md covered" "H8"
printf "PASS 'x'\n" > "$MDTWII_MAIN/notes.md"; post Write file_path "$MDTWII_MAIN/notes.md"
psilent "H8: other md files ignored"

LD="$MDTWII_MAIN/LANDED_b1.md"
printf '# B1 landed 2026-12-09 17:02Z\n\nmain aaaaaaa -> bbbbbbb\n' > "$LD"; post Write file_path "$LD"
psilent "H9: good receipt silent"
printf '# LANDED n18 (2026-12-09)\n\nmain aaaaaaa -> bbbbbbb\n' > "$LD"; post Write file_path "$LD"
pblocks "H9: old heading blocked" "H9"
printf '# B1 landed 2026-12-09 17:02Z\n\nno range here\n' > "$LD"; post Write file_path "$LD"
pblocks "H9: missing main old -> new line blocked" "main <old> -> <new>"
printf '# bad\n' > "$LD"; post Edit file_path "$LD"
psilent "H9: Edit is not checked (Write only)"

BR="$MDTWII_MAIN/BRIEF_lane.md"
printf 'Goal x\nWrite the handoff to planning/fleet-main/handoffs/X-HANDOFF.md and commit.\n' > "$BR"; post Write file_path "$BR"
pblocks "H14: relative handoff path warned" "H14"
printf 'Write handoff to %s/planning/fleet-main/handoffs/X-HANDOFF.md\n' "$MDTWII_MAIN" > "$BR"; post Write file_path "$BR"
pblocks "H14: handoff under main checkout warned" "main checkout"
printf 'Write handoff to %s/lane1/planning/fleet-main/handoffs/X-HANDOFF.md, commit it on your branch\n' "$MDTWII_DESK_WT" > "$BR"; post Write file_path "$BR"
psilent "H14: absolute worktree handoff silent"
printf 'No handoff path mentioned except relative.md here\nGoal y\n' > "$BR"; post Write file_path "$BR"
psilent "H14: brief with no handoff path silent"

# ---- scope: H2 H3 H7 H8 H9 H14 act only for MDTWII (cwd, target or file inside an MDTWII root)
prebash "tmux send-keys -t gg:desk1 'hello' Enter" "$WORK/other"
allows "scope: H2 send-keys from another project to its own pane allowed"
prebash "tmux send-keys -t mdtwii:master 'hello' Enter" "$WORK/other"
blocks "scope: H2 send-keys into an mdtwii pane from anywhere blocked" "H2"
prebash "tmux send-keys -t gg:desk1 'hello' Enter" "$MDTWII_DESK_WT"
blocks "scope: H2 send-keys from an MDTWII worktree blocked" "H2"
prebash "wslview /mnt/wsl/art/a.png" "$WORK/other"
allows "scope: H3 outside MDTWII allowed"
prebash "tools/dev/scoped-gate.sh --all" "$WORK/other"
allows "scope: H7 another project's scoped-gate.sh allowed"
prebash "bash $MDTWII_MAIN/tools/vps/gate.sh run" "$WORK/other"
blocks "scope: H7 MDTWII gate by absolute path blocked" "H7"
printf "PASS 'x'\n" > "$WORK/other/REVIEW_o.md"; post Write file_path "$WORK/other/REVIEW_o.md"
psilent "scope: H8 review file outside MDTWII silent"
printf "PASS 'x'\n" > "$WORK/other/REVIEW_o.md"; postc "$MDTWII_MAIN" Write file_path "$WORK/other/REVIEW_o.md"
pblocks "scope: H8 written from an MDTWII session checked" "H8"
printf '# old\n' > "$WORK/other/LANDED_o.md"; post Write file_path "$WORK/other/LANDED_o.md"
psilent "scope: H9 receipt outside MDTWII silent"
printf 'Write the handoff to planning/x-HANDOFF.md\n' > "$WORK/other/BRIEF_o.md"; post Write file_path "$WORK/other/BRIEF_o.md"
psilent "scope: H14 brief outside MDTWII silent"


# ---- H15 desktop tests only through the scheduler
# Planted command text only (hook input, never executed).
H15EXTRA="$WORK/extra"; H15FILE="$WORK/filescope"; mkdir -p "$H15EXTRA" "$H15FILE" "$HOME/.config/cfn"
printf '# move maker repo\n\n%s\n' "$H15FILE" > "$HOME/.config/cfn/mdtwii-test-scope"
export MDTWII_TEST_SCOPE_EXTRA="$H15EXTRA"
prebash "cargo test -p x" "$MDTWII_MAIN"
blocks "H15: cargo test in MDTWII main blocked" "H15"
[[ "$ERR" == *"BLOCKED [H15 tests go through the scheduler]: cargo test -p x"* && "$ERR" == *tools/m2* ]] && ok "H15: message names the command and the wrappers" || bad "H15: message ('${ERR:0:200}')"
prebash "cd $WT && pytest -q"
blocks "H15: cd into desk worktree then pytest blocked" "H15"
prebash "npm test" "$H15EXTRA"
blocks "H15: npm test in extra-scope root (env) blocked" "H15"
prebash "npm run test:unit" "$H15FILE"
blocks "H15: npm run test:unit in file-scope root blocked" "H15"
prebash "cargo +nightly nextest run -p x" "$MDTWII_MAIN"
blocks "H15: cargo +toolchain nextest run blocked" "H15"
prebash "cargo --manifest-path crates/x/Cargo.toml test" "$MDTWII_MAIN"
blocks "H15: cargo flag-with-value before subcommand blocked" "H15"
prebash "cargo +nightly --config net.offline=true -Z unstable-options test -p x" "$MDTWII_MAIN"
blocks "H15: cargo +toolchain with valued global flags then test blocked" "H15"
prebash "npm --prefix sub test" "$H15EXTRA"
blocks "H15: npm --prefix dir test blocked" "H15"
prebash "cargo --color never fmt" "$MDTWII_MAIN"
allows "H15: valued flag then non-test subcommand allowed"
prebash "cargo build --release" "$MDTWII_MAIN"
blocks "H15: cargo build blocked" "H15"
prebash "node --test tests/" "$WT"
blocks "H15: node --test blocked" "H15"
prebash "pnpm run test:e2e" "$WT"
blocks "H15: pnpm run test blocked" "H15"
prebash "pnpm exec playwright test" "$WT"
blocks "H15: pnpm exec playwright test blocked" "H15"
prebash "npx playwright test" "$WT"
blocks "H15: npx playwright test blocked" "H15"
prebash "python3 -m pytest tests" "$WT"
blocks "H15: python3 -m pytest blocked" "H15"
prebash "bash -c 'cargo test -p x'" "$MDTWII_MAIN"
blocks "H15: bash -c cargo test blocked" "H15"
prebash "echo hi && cargo test -p x" "$MDTWII_MAIN"
blocks "H15: cargo test after && blocked" "H15"
prebash "tools/dev/desktop-lane-test.sh job abc1234 -- cargo test -p x" "$MDTWII_MAIN"
allows "H15: desktop-lane-test.sh wrapper allowed"
prebash "tools/m2 test --lane a" "$MDTWII_MAIN"
allows "H15: tools/m2 test allowed"
prebash "python3 tools/dev/lane-test-router.py submit --job j -- pytest" "$MDTWII_MAIN"
allows "H15: lane-test-router.py submit allowed"
prebash "cargo test -p x" "$WORK/other"
allows "H15: same cargo test outside scope allowed"
MDTWII_HOST_IS_DESKTOP=0 prebash "cargo test -p x" "$MDTWII_MAIN"
allows "H15: non-desktop host allowed"
prebash "ssh vps 'cd $MDTWII_MAIN && cargo test'" "$MDTWII_MAIN"
allows "H15: ssh remote run allowed"
prebash "cargo fmt --check" "$MDTWII_MAIN"
allows "H15: cargo fmt not a test run"
prebash "git commit -m 'run pytest'" "$MDTWII_MAIN"
allows "H15: runner word inside a message allowed"
mkdir -p "$WORK/review-abc/wt/sub"
export MDTWII_TEST_SCOPE_FILE="$WORK/globscope"; printf '%s\n' "$WORK/review-*/wt" > "$MDTWII_TEST_SCOPE_FILE"
prebash "pytest" "$WORK/review-abc/wt/sub"
blocks "H15: glob scope entry matches a child of the root" "H15"
prebash "pytest" "$WORK/review-abc"
allows "H15: glob scope does not match the parent"
unset MDTWII_TEST_SCOPE_FILE
unset MDTWII_TEST_SCOPE_EXTRA
prebash "npm test" "$H15EXTRA"
allows "H15: extra scope unset allows"

# ---- H15 in a lane's worktree (2026-12-31: 32 GB in /tmp closed the desktop)
export MDTWII_LANE_WT="$WORK/lanes"; LANE="$MDTWII_LANE_WT/some-lane"; mkdir -p "$LANE"
prebash "cd /tmp/x/src1; CARGO_TARGET_DIR=/tmp/x/tgt CARGO_NET_OFFLINE=true nice -n 10 cargo test -j8 -p m2-core-ffi" "$LANE"
blocks "H15: lane's cargo test into /tmp blocked, behind nice -n 10 and a cd" "H15"
[[ "$ERR" == *"lane-broker submit"* ]] && ok "H15: lane message names the broker" || bad "H15: lane message ('${ERR:0:200}')"
for verb in "build" "run --release --example autoplay" "clippy -p x" "nextest run" "t -p x"; do
  prebash "nice -n 10 cargo $verb" "$LANE"
  blocks "H15: lane's cargo $verb blocked" "H15"
done
prebash "bash -c 'cargo build'" "$LANE"
blocks "H15: lane's bash -c cargo build blocked" "H15"
prebash "CARGO_TARGET_DIR=/tmp/x/tgt nice -n 10 cargo check -p x" "$LANE"
blocks "H15: lane's cargo check into /tmp blocked" "H15"
prebash "nice -n 10 env CARGO_BUILD_JOBS=8 cargo check -p x" "$LANE"
allows "H15: lane's cargo check in its own folder allowed"
prebash "cargo metadata --no-deps" "$LANE"
allows "H15: lane's cargo metadata allowed"
prebash "tools/m2 test lane-broker submit j --package x" "$LANE"
allows "H15: lane's broker submit allowed"
prebash "bash tools/dev/desktop-lane-test.sh j abc1234 -- bash -c 'cargo test -p x; cargo test -p y'" "$LANE"
allows "H15: desktop-lane-test.sh with an inner bash -c allowed"
prebash "python3 tools/burst/rented_test.py --sha abc --kind lane -- cargo test -p x" "$LANE"
allows "H15: rented_test.py allowed"
prebash "grep -n 'cargo test' tools/fleet/lane_broker.py" "$LANE"
allows "H15: the words cargo test in a search allowed"
prebash "nice -n 10 cargo test -p x" "$MDTWII_MAIN"
blocks "H15: nice -n 10 cargo test in main blocked" "H15"
prebash "bash -euo pipefail -c 'cargo test -p x'" "$LANE"
blocks "H15: bash -euo pipefail -c cargo test in a lane blocked" "H15"
prebash "bash -o pipefail -c 'cargo test -p x'" "$WT"
blocks "H15: bash -o pipefail -c cargo test in a desk worktree blocked" "H15"
prebash "bash -euo pipefail -c 'git checkout -b foo'" "$MDTWII_MAIN"
blocks "H5: bash -euo pipefail -c git checkout -b in main blocked" "H5"
prebash "bash -o pipefail tools/dev/desktop-lane-test.sh j abc1234 -- bash -c 'cargo test -p x'" "$LANE"
allows "H15: bash -o pipefail desktop-lane-test.sh allowed"
unset MDTWII_LANE_WT

# ---- H11 shellcheck SC2115 blocking + unchecked rm -rf "$VAR/..."
export CFN_POST_EDIT_STATE_DIR="$WORK/state"
fire() { # path -> OUT/RC from the edit-check hook
  local p; p=$(payload Write file_path "$1" "$WORK/other")
  OUT=$(printf '%s' "$p" | (cd "$WORK/other" && timeout 60 bash "$EDITCHK" 2>/dev/null)); RC=$?
}
SH="$WORK/other/t1.sh"
printf '#!/usr/bin/env bash\n%s "$TESTDIR/"*\n' "$RMRF" > "$SH"; fire "$SH"
[[ "$OUT" == *'"decision"'*block* && "$OUT" == *SC2115* ]] && ok "H11: SC2115 is a blocking finding" || bad "H11: SC2115 not blocking (out='${OUT:0:200}')"
printf '#!/usr/bin/env bash\nset -u\nT=$(%s)\n%s "$T/sub"\n' "$MKT" "$RMRF" > "$SH"; fire "$SH"
[[ "$OUT" == *'"decision"'*block* && "$OUT" == *H11* ]] && ok "H11: unguarded VAR/x delete flagged" || bad "H11: unguarded rm not flagged (out='${OUT:0:200}')"
printf '#!/usr/bin/env bash\nset -u\nT=${1:-}\n%s "$T/sub"\n' "$RMRF" > "$SH"; fire "$SH"
[[ "$OUT" == *H11* ]] && ok "H11: VAR from an argument flagged" || bad "H11: arg VAR not flagged (out='${OUT:0:200}')"
printf '#!/usr/bin/env bash\nset -u\nT=${1:-}\n[ -n "$T" ] || exit 1\ncase "$T" in /tmp/*) ;; *) exit 1;; esac\n%s "$T/sub"\n' "$RMRF" > "$SH"; fire "$SH"
[[ "$OUT" != *H11* ]] && ok "H11: guarded non-empty + /tmp check passes" || bad "H11: guarded script flagged (out='${OUT:0:200}')"
printf '#!/usr/bin/env bash\nset -u\n%s "/tmp/fixed/$$"\n' "$RMRF" > "$SH"; fire "$SH"
[[ "$OUT" != *H11* ]] && ok "H11: literal /tmp path passes" || bad "H11: literal path flagged (out='${OUT:0:200}')"
printf '#!/usr/bin/env bash\nset -u\nT=$(%s)\n[ -n "$T" ] || exit 1\n%s "${T:?}/sub"\n' "$MKT" "$RMRF" > "$SH"; fire "$SH"
[[ "$OUT" != *H11* ]] && ok "H11: :? guard passes" || bad "H11: :? guard flagged (out='${OUT:0:200}')"
printf '#!/usr/bin/env bash\n%s $1/*\n' "$RMRF" > "$SH"; fire "$SH"
[[ "$OUT" == *additionalContext* || "$OUT" == *block* ]] && ok "H11: existing findings still reported" || bad "H11: lost existing report"

# ---- no-op latency: unrelated calls through both dispatchers
unrelated=$(payload Bash command "ls -la /tmp" "$WORK/other")
unrelated_w=$(payload Write file_path "$WORK/other/notes.md" "$WORK/other")
t0=$(date +%s%N)
for _ in $(seq 100); do printf '%s' "$unrelated" | bash "$PRE" >/dev/null 2>&1; printf '%s' "$unrelated_w" | bash "$POST" >/dev/null 2>&1; done
t1=$(date +%s%N)
per=$(( (t1 - t0) / 200 / 1000000 ))
echo "latency: unrelated call through the prefilter = $per ms (pre+post avg over 200)"
[ "$per" -lt 50 ] && ok "latency: unrelated call under 50 ms" || bad "latency: $per ms"
rel=$(payload Bash command "cargo --version" "$WORK/other")
t0=$(date +%s%N)
for _ in $(seq 50); do printf '%s' "$rel" | bash "$PRE" >/dev/null 2>&1; done
t1=$(date +%s%N)
echo "latency: python path (prefilter hit, rules exit early) = $(( (t1 - t0) / 50 / 1000000 )) ms avg over 50"

echo
echo "pass=$PASS fail=$FAIL"
[ "$FAIL" = 0 ]
