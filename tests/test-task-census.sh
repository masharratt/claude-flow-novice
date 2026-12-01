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

print_test_summary
