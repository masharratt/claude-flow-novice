#!/usr/bin/env bash
# tests/test-task-census.sh
# Regression for the 2026-11-29 23:11 and 2026-11-30 06:36 crashes: user-1000.slice hit its
# task limit (~170k), every fork failed, every Claude session aborted with signal 6, and
# nothing on the box recorded which processes held the slots. task-census.sh must:
#   1. write a breakdown snapshot (state, command, parent) once tasks pass the threshold
#   2. write no snapshot below it, but still log the count
#   3. run a tick with NO external commands (empty PATH), because at the limit nothing can fork
#   4. survive a command name containing ") " (stat parsing takes the LAST ')')
#   5. rate-limit snapshots
#   6. name a runaway parent-child chain, and stop only that chain when armed (2026-12-15 crash)
set -u
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=test-utils.sh
source "$REPO_ROOT/tests/test-utils.sh"

CENSUS="$REPO_ROOT/.claude/cfn-scripts/desktop-procs/task-census.sh"
BASH_BIN="$(command -v bash)"

# shellcheck source=/dev/null
source "$REPO_ROOT/.claude/cfn-scripts/lib/safe-rm.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/census.XXXXXX") || exit 1
T=$(cd -P "$T" && pwd -P)
trap 'cfn_safe_rm_tmp "$T"' EXIT

mkproc() {  # mkproc PID COMM STATE PPID THREADS
  mkdir -p "$T/proc/$1"
  # fields: pid (comm) state ppid pgrp session tty tpgid flags minflt cminflt majflt cmajflt
  #         utime stime cutime cstime priority nice num_threads ...
  printf '%s (%s) %s %s 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 %s 0 100\n' "$1" "$2" "$3" "$4" "$5" > "$T/proc/$1/stat"
}
mkproc 1 init S 0 1
mkproc 100 claude S 1 20
for p in 200 201 202 203 204; do mkproc "$p" bash Z 100 1; done
mkproc 300 "tmux: server" S 1 1
mkproc 400 "odd) name" S 1 3
mkdir -p "$T/proc/self" "$T/proc/sys"   # non-numeric entries are skipped

run_tick() {  # run_tick STATE_DIR TASKS
  printf '%s\n' "$2" > "$T/pids.current"
  CENSUS_STATE="$1" CENSUS_PROC="$T/proc" CENSUS_PIDS_FILE="$T/pids.current" \
    CENSUS_THRESHOLD=3000 PATH=/nonexistent "$BASH_BIN" "$CENSUS" --once
}

snaps() { local n=0 f; for f in "$1"/snap-*.txt; do [ -e "$f" ] && n=$((n + 1)); done; echo "$n"; }

# Case 1: above threshold -> one snapshot naming the zombie pile and who failed to reap it.
S1="$T/s1"; mkdir -p "$S1"
run_tick "$S1" 5000; rc=$?
assert_equals "0" "$rc" "tick exits 0 with an empty PATH (no external commands)"
assert_equals "1" "$(snaps "$S1")" "above threshold: one snapshot written"
snap="$(cat "$S1"/snap-*.txt 2>/dev/null)"
assert_contains "$snap" "tasks=5000" "snapshot records the task count"
assert_contains "$snap" "zombies=5" "snapshot counts zombies"
assert_contains "$snap" "5 Z bash parent=claude[100]" "snapshot groups zombies by the parent that failed to reap them"
assert_contains "$snap" "20 claude[100]" "snapshot lists thread-heavy processes"
assert_contains "$snap" "odd) name" "command names containing ') ' parse"
assert_not_contains "$snap" "self" "non-numeric /proc entries skipped"
log="$(cat "$S1/census.log" 2>/dev/null)"
assert_contains "$log" "tasks=5000" "count logged above threshold"
assert_contains "$log" "snapshot=" "log points at the snapshot"

# Case 2: below threshold -> log line only, no snapshot.
S2="$T/s2"; mkdir -p "$S2"
run_tick "$S2" 120
assert_equals "0" "$(snaps "$S2")" "below threshold: no snapshot"
assert_contains "$(cat "$S2/census.log" 2>/dev/null)" "tasks=120" "below threshold: count still logged"

# Case 3: second tick right after the first -> rate-limited, still one snapshot.
run_tick "$S1" 6000
assert_equals "1" "$(snaps "$S1")" "second high tick inside the window is rate-limited"
assert_contains "$(cat "$S1/census.log")" "tasks=6000" "rate-limited tick still logs the count"

# Case 4: unreadable task count -> no crash, logged as unknown.
S4="$T/s4"; mkdir -p "$S4"
CENSUS_STATE="$S4" CENSUS_PROC="$T/proc" CENSUS_PIDS_FILE="$T/missing" PATH=/nonexistent "$BASH_BIN" "$CENSUS" --once
assert_equals "0" "$?" "missing pids file: exit 0"
assert_contains "$(cat "$S4/census.log" 2>/dev/null)" "tasks=?" "missing pids file: logged as unknown"

# ---- runaway chain (2026-12-15 18:40: one timeout->timeout->... chain took the desktop down) ----
# Fake /proc and fake signals only: the guard refuses to signal anything unless CENSUS_PROC is /proc,
# and a test hook replaces the sender with one that writes to a file.
P2="$T/proc2"
mk2() {  # mk2 PID COMM PPID START
  mkdir -p "$P2/$1/task/$1"
  printf '%s (%s) S %s 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 %s\n' "$1" "$2" "$3" "$4" > "$P2/$1/stat"
  : > "$P2/$1/task/$1/children"
}
chain() {  # chain FIRST_PID COUNT PARENT COMM_A COMM_B
  local i p=$3 c
  for ((i = 0; i < $2; i++)); do
    c=$4; [ $((i % 2)) = 1 ] && c=$5
    mk2 $(($1 + i)) "$c" "$p" $((5000 + i)); p=$(($1 + i))
  done
}
reset2() { cfn_safe_rm_tmp "$P2"; mkdir -p "$P2"; mk2 1 systemd 0 1; mk2 50 "tmux: server" 1 2; mk2 60 bash 50 3; mk2 70 claude 60 4; mk2 80 bash 70 5; }
cat > "$T/hook.sh" <<'HOOK'
send_sig() { printf '%s %s\n' "$1" "$2" >> "$SIGS"; [ -n "${ON_SIG:-}" ] && eval "$ON_SIG"; return 0; }
HOOK
cat > "$T/mailbox" <<'MB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$MAIL_OUT"
exit "${MAIL_RC:-0}"
MB
chmod +x "$T/mailbox"
guard() {  # guard STATE TASKS ; extra env comes from the caller
  mkdir -p "$1"; printf '%s\n' "$2" > "$T/pids.current"
  SIGS="$1/sigs" MAIL_OUT="$1/mail" CENSUS_TEST_HOOK="${HOOK-$T/hook.sh}" CENSUS_MAILBOX="$T/mailbox" \
    CENSUS_MAIL_TO=test/s/nobody CENSUS_STATE="$1" CENSUS_PROC="$P2" CENSUS_PIDS_FILE="$T/pids.current" \
    CENSUS_THRESHOLD=3000 "$BASH_BIN" "$CENSUS" --once
}
txt() { cat "$1" 2>/dev/null; }
count() { local n=0 l; while read -r l; do # shellcheck disable=SC2053  # $2 is a glob on purpose
    [[ $l == $2 ]] && n=$((n + 1)); done < <(txt "$1"); echo "$n"; }

# Case 5: not armed (the default) -> reported and mailed, nothing signalled.
reset2; chain 1000 250 80 timeout timeout; G="$T/g5"
guard "$G" 5000
assert_contains "$(txt "$G/census.log")" "RUNAWAY depth=250 pattern=timeout/timeout" "same-command chain found with its depth"
assert_contains "$(txt "$G/census.log")" "action=report-only" "not armed: report only"
assert_equals "" "$(txt "$G/sigs")" "not armed: no signal sent"
assert_contains "$(txt "$G/mail")" "send test/s/nobody" "not armed: mail sent"
guard "$G" 5000
assert_equals "1" "$(count "$G/mail" 'send*')" "same chain next tick: not mailed again"

# Case 6: armed -> exactly the chain, all STOPs before any KILL, KILL deepest first.
G="$T/g6"; mkdir -p "$G"; : > "$G/kill-armed"
guard "$G" 5000
assert_equals "250" "$(count "$G/sigs" 'STOP *')" "armed: every member stopped"
assert_equals "250" "$(count "$G/sigs" 'KILL *')" "armed: every member killed"
mapfile -t S6 < <(txt "$G/sigs")
assert_equals "STOP" "${S6[249]%% *}" "all STOPs come before the first KILL"
assert_equals "KILL 1249" "${S6[250]:-}" "deepest member killed first"
assert_equals "KILL 1000" "${S6[499]:-}" "chain root killed last"
for p in 1 50 60 70 80; do assert_equals "0" "$(count "$G/sigs" "* $p")" "pid $p outside the chain untouched"; done
assert_contains "$(txt "$G/census.log")" "action=killed killed=250" "kill written to census.log"

# Case 7: repeating pair; the shell that claude started is spared although it fits the pattern.
reset2; chain 1000 249 80 timeout bash; G="$T/g7"; mkdir -p "$G"; : > "$G/kill-armed"
guard "$G" 5000
assert_contains "$(txt "$G/census.log")" "pattern=" "timeout/bash pair found"
assert_equals "249" "$(count "$G/sigs" 'KILL *')" "pair: all chain members killed"
assert_equals "0" "$(count "$G/sigs" '* 80')" "pair: the session's own shell is spared"

# Case 8: under the depth limit, a mixed deep tree, and below the task threshold -> nothing.
reset2; chain 1000 150 80 timeout timeout; G="$T/g8"; mkdir -p "$G"; : > "$G/kill-armed"
guard "$G" 5000
assert_not_contains "$(txt "$G/census.log")" "RUNAWAY" "depth 150: not a runaway"
reset2; p=80; for ((i = 0; i < 300; i++)); do mk2 $((1000 + i)) "c$((i % 3))" "$p" 9; p=$((1000 + i)); done
guard "$G" 5000
assert_not_contains "$(txt "$G/census.log")" "RUNAWAY" "deep tree without a repeating pair: not a runaway"
reset2; chain 1000 250 80 timeout timeout
guard "$G" 400
assert_equals "" "$(txt "$G/sigs")" "below the task threshold: no scan, no signal"

# Case 9: a pattern holding a protected command is never signalled, even armed.
reset2; chain 1000 250 80 claude bash; G="$T/g9"; mkdir -p "$G"; : > "$G/kill-armed"
guard "$G" 5000
assert_contains "$(txt "$G/census.log")" "action=refused-protected" "claude/bash chain: refused"
assert_equals "" "$(txt "$G/sigs")" "claude/bash chain: no signal"

# Case 10: a pid reused between scan and signal has another start time -> skipped.
reset2; chain 1000 250 80 timeout timeout; G="$T/g10"; mkdir -p "$G"; : > "$G/kill-armed"
reuse='[ "$1 $2" = "STOP 1249" ] && printf "1100 (vim) S 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 999999\n" > "$PROC/1100/stat"'
ON_SIG="$reuse" guard "$G" 5000
assert_equals "0" "$(count "$G/sigs" '* 1100')" "reused pid never signalled"
assert_equals "249" "$(count "$G/sigs" 'KILL *')" "the rest of the chain still killed"

# Case 11: the tip forks between the scan and its STOP -> the new child is chased and killed too.
reset2; chain 1000 250 80 timeout timeout; G="$T/g11"; mkdir -p "$G"; : > "$G/kill-armed"
late='if [ "$1 $2" = "STOP 1249" ]; then mkdir -p "$PROC/7000/task/7000"; echo "7000 (timeout) S 1249 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 8888" > "$PROC/7000/stat"; : > "$PROC/7000/task/7000/children"; printf "7000 " > "$PROC/1249/task/1249/children"; fi'
ON_SIG="$late" guard "$G" 5000
assert_equals "1" "$(count "$G/sigs" 'KILL 7000')" "child forked after the scan is killed"

# Case 12: no test hook on a fake /proc -> the real kill is refused.
reset2; chain 4100000 250 80 timeout timeout; G="$T/g12"; mkdir -p "$G"; : > "$G/kill-armed"
HOOK='' guard "$G" 5000
assert_contains "$(txt "$G/census.log")" "killed=0" "fake /proc never reaches the real kill"

# Case 13: forks unsafe (too many tasks) -> mail waits, then goes out; a failed send is retried.
reset2; chain 1000 250 80 timeout timeout; G="$T/g13"
guard "$G" 60000
assert_equals "" "$(txt "$G/mail")" "too many tasks: mail held"
MAIL_RC=1 guard "$G" 100
guard "$G" 100
guard "$G" 100
assert_equals "2" "$(count "$G/mail" 'send*')" "held mail: failed once, retried, then not sent again"

# Case 14: armed kill works with an empty PATH (nothing on the box can fork).
G="$T/g14"; mkdir -p "$G"; : > "$G/kill-armed"; printf '60000\n' > "$T/pids.current"
SIGS="$G/sigs" CENSUS_TEST_HOOK="$T/hook.sh" CENSUS_STATE="$G" CENSUS_PROC="$P2" CENSUS_PIDS_FILE="$T/pids.current" \
  PATH=/nonexistent "$BASH_BIN" "$CENSUS" --once
assert_equals "250" "$(count "$G/sigs" 'KILL *')" "kill needs no external command"

print_test_summary
