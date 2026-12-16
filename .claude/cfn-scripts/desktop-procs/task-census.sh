#!/usr/bin/env bash
# task-census.sh - record what fills the Linux process table before it takes every session down.
#
# 2026-11-29 23:11 and 2026-11-30 06:36: user-1000.slice hit its task limit (~170k), every fork
# failed ("Resource temporarily unavailable"), and every Claude session aborted with signal 6.
# Nothing on the box recorded which processes held the slots. Suspect: anthropics/claude-code#34092
# (status-line helpers left as zombies while a very large transcript is open).
#
# Each tick reads the slice's task count and, above CENSUS_THRESHOLD, writes a breakdown:
# processes grouped by state + command + parent (a zombie pile names the parent not reaping it)
# and the most thread-heavy processes. A tick uses bash builtins only (no fork), so it still
# writes its snapshot when nothing else on the box can start a program.
#
# Above the threshold it also looks for a runaway parent-child chain (runaway-chain.sh): always
# logged and mailed, killed only when the file $CENSUS_STATE/kill-armed exists. Ticks then run every
# CENSUS_HOT_INTERVAL seconds, because the 2026-12-15 chain grew about 140 processes a second.
#
#   task-census.sh --loop   forever (task-census.service)
#   task-census.sh --once   one tick (tests)
# Output: $CENSUS_STATE/census.log (count every LOG_EVERY_S, every tick when high),
#         $CENSUS_STATE/snap-<time>.txt (at most one per CENSUS_SNAP_EVERY_S, newest SNAP_KEEP kept).
set -u

STATE="${CENSUS_STATE:-$HOME/.local/state/task-census}"
PROC="${CENSUS_PROC:-/proc}"
PIDS_FILE="${CENSUS_PIDS_FILE:-/sys/fs/cgroup/user.slice/user-${UID}.slice/pids.current}"
THRESHOLD="${CENSUS_THRESHOLD:-3000}"        # normal desktop: 100-400 tasks; limit ~170k
INTERVAL="${CENSUS_INTERVAL:-30}"
HOT_INTERVAL="${CENSUS_HOT_INTERVAL:-5}"       # while above the threshold
SNAP_EVERY_S="${CENSUS_SNAP_EVERY_S:-300}"
LOG_EVERY_S="${CENSUS_LOG_EVERY_S:-300}"
SNAP_KEEP="${CENSUS_SNAP_KEEP:-50}"
LOG_MAX_LINES=20000
TOP_N=30

LOG="$STATE/census.log"
MARK="$STATE/.last-snap"
last_log=0
HIGH=0
declare -A CM=() PP=() ST=() TH=() BT=()     # last scan, by pid: command, parent, state, threads, start time

# shellcheck source=runaway-chain.sh
source "${BASH_SOURCE[0]%/*}/runaway-chain.sh"
# shellcheck source=/dev/null  # tests swap send_sig for a recorder; never honoured on the real /proc
[ "$PROC" != /proc ] && [ -n "${CENSUS_TEST_HOOK:-}" ] && source "$CENSUS_TEST_HOOK"

now_s() { printf -v NOW '%(%s)T' -1; }
stamp() { printf -v STAMP '%(%Y-%m-%d %H:%M:%S)T' -1; }

# top_n ASSOC_NAME -> prints "count key" lines, highest first, at most TOP_N (no sort: no fork).
top_n() {
  local -n _src=$1
  local -a best_c=() best_k=()
  local k c i j n
  for k in "${!_src[@]}"; do
    c=${_src[$k]}
    n=${#best_c[@]}
    if [ "$n" -ge "$TOP_N" ] && [ "$c" -le "${best_c[n-1]}" ]; then continue; fi
    i=$n
    while [ "$i" -gt 0 ] && [ "${best_c[i-1]}" -lt "$c" ]; do i=$((i - 1)); done
    for ((j = n; j > i; j--)); do best_c[j]=${best_c[j-1]}; best_k[j]=${best_k[j-1]}; done
    best_c[i]=$c; best_k[i]=$k
    [ "${#best_c[@]}" -gt "$TOP_N" ] && { unset 'best_c[TOP_N]' 'best_k[TOP_N]'; }
  done
  for ((i = 0; i < ${#best_c[@]}; i++)); do printf '%s %s\n' "${best_c[i]}" "${best_k[i]}"; done
}

scan_procs() {  # fills CM PP ST TH BT
  local d pid line rest comm
  local -a f
  CM=(); PP=(); ST=(); TH=(); BT=()
  for d in "$PROC"/[0-9]*; do
    pid=${d##*/}
    [[ $pid =~ ^[0-9]+$ ]] || continue
    { read -r line < "$d/stat"; } 2>/dev/null || continue
    comm=${line#*\(}; comm=${comm%\)*}          # name may hold ') ': cut at the LAST ')'
    rest=${line##*\) }
    read -ra f <<< "$rest"                       # f[0]=state f[1]=ppid f[17]=num_threads f[19]=starttime
    CM[$pid]=$comm; ST[$pid]=${f[0]}; PP[$pid]=${f[1]}
    TH[$pid]=${f[17]:-0}; BT[$pid]=${f[19]:-}
  done
}

snapshot() {  # snapshot TASKS -> writes snap file from the last scan, sets SNAP_FILE
  local tasks=$1 pid key ppid
  local -A groups=() threads=()
  local procs=${#CM[@]} zombies=0 thr_total=0
  for pid in "${!CM[@]}"; do
    ppid=${PP[$pid]}
    [ "${ST[$pid]}" = Z ] && zombies=$((zombies + 1))
    if [[ ${TH[$pid]} =~ ^[0-9]+$ ]]; then
      thr_total=$((thr_total + TH[$pid]))
      # shellcheck disable=SC2034  # read via top_n nameref
      [ "${TH[$pid]}" -gt 1 ] && threads["${CM[$pid]}[$pid]"]=${TH[$pid]}
    fi
    key="${ST[$pid]} ${CM[$pid]} parent=${CM[$ppid]:-?}[$ppid]"
    groups[$key]=$(( ${groups[$key]:-0} + 1 ))
  done
  local ts; printf -v ts '%(%Y%m%d-%H%M%S)T' -1
  SNAP_FILE="$STATE/snap-$ts.txt"
  stamp
  {
    printf '%s tasks=%s processes=%s threads=%s zombies=%s threshold=%s\n' \
      "$STAMP" "$tasks" "$procs" "$thr_total" "$zombies" "$THRESHOLD"
    printf '\n# processes by state, command, parent (count state command parent=name[pid])\n'
    top_n groups
    printf '\n# most threads (count command[pid])\n'
    top_n threads
  } > "$SNAP_FILE"
}

prune() {  # only called below threshold, when forking is safe
  local -a snaps=("$STATE"/snap-*.txt)
  [ -e "${snaps[0]}" ] || return 0
  local n=${#snaps[@]}
  [ "$n" -gt "$SNAP_KEEP" ] && rm -f -- "${snaps[@]:0:n-SNAP_KEEP}"
  local lines=0
  while IFS= read -r _; do lines=$((lines + 1)); done < "$LOG"
  if [ "$lines" -gt "$LOG_MAX_LINES" ]; then
    tail -n $((LOG_MAX_LINES / 2)) "$LOG" > "$LOG.tmp" && mv -f "$LOG.tmp" "$LOG"
  fi
  return 0
}

tick() {
  local tasks='?' high=0 last=0 snapnote=''
  { read -r tasks < "$PIDS_FILE"; } 2>/dev/null || tasks='?'
  [[ $tasks =~ ^[0-9]+$ ]] || tasks='?'
  [ "$tasks" != '?' ] && [ "$tasks" -gt "$THRESHOLD" ] && high=1
  HIGH=$high
  now_s
  if [ "$high" = 1 ]; then
    scan_procs
    check_runaway "$tasks"                       # before the snapshot: a runaway grows every second
    { read -r last < "$MARK"; } 2>/dev/null || last=0
    [[ $last =~ ^[0-9]+$ ]] || last=0
    if [ $((NOW - last)) -ge "$SNAP_EVERY_S" ]; then
      snapshot "$tasks"
      printf '%s\n' "$NOW" > "$MARK"
      snapnote=" snapshot=$SNAP_FILE"
    fi
  fi
  if [ "$high" = 1 ] || [ $((NOW - last_log)) -ge "$LOG_EVERY_S" ]; then
    stamp
    printf '%s tasks=%s%s\n' "$STAMP" "$tasks" "$snapnote" >> "$LOG"
    last_log=$NOW
  fi
  [ "$high" = 0 ] && [ "$tasks" != '?' ] && [ "${CENSUS_PRUNE:-1}" = 1 ] && prune 2>/dev/null
  flush_outbox "$tasks"
  return 0
}

[ -d "$STATE" ] || mkdir -p "$STATE"

case "${1:-}" in
  --once) CENSUS_PRUNE=0; tick; [ -n "$MAIL_PID" ] && wait "$MAIL_PID" ;;
  --loop)
    exec {SLEEP_FD}<> <(:)     # one fork at start; each tick then sleeps with read -t (no fork)
    while :; do
      tick
      nap=$INTERVAL; [ "$HIGH" = 1 ] && nap=$HOT_INTERVAL
      read -rt "$nap" -u "$SLEEP_FD" _ || :
    done ;;
  *) echo "usage: task-census.sh --once | --loop" >&2; exit 2 ;;
esac
exit 0
