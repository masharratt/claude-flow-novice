#!/usr/bin/env bash
# runaway-chain.sh - find and stop one runaway parent-child chain. Sourced by task-census.sh.
#
# 2026-12-15 18:40: a test started a chain of "timeout" processes, each the parent of the next. It
# grew about 140 a second to ~30,000 and the desktop went down. The census saw it and told nobody.
#
# A runaway is a chain deeper than CENSUS_CHAIN_DEPTH made of one command, or of two alternating.
# Default is REPORT ONLY (log + mail). Killing is armed by the file $CENSUS_STATE/kill-armed, read
# at every check, so arming and disarming need no restart.
#
# Detection and killing use bash builtins only: at the limit nothing can fork.
# Uses from task-census.sh: STATE PROC LOG NOW STAMP, scan arrays CM PP BT, now_s, stamp.

CHAIN_DEPTH="${CENSUS_CHAIN_DEPTH:-200}"
MAIL_TO="${CENSUS_MAIL_TO:-michael/s/mdtwii-master}"
MAILBOX="${CENSUS_MAILBOX:-$HOME/.claude/skills/cfn-mailbox/mailbox.sh}"
MAIL_MAX_TASKS="${CENSUS_MAIL_MAX_TASKS:-20000}"   # above this a fork may fail, and a failed fork ends the script
MAIL_GAP_S="${CENSUS_MAIL_GAP_S:-600}"
MAIL_TRIES=20
ARMED="$STATE/kill-armed"
OUTBOX="$STATE/outbox.txt"
MAIL_MARK="$STATE/.last-mail"                       # "epoch root-pid:start"
MAIL_PID=''

# Never signalled. MainThread and node are how claude, codex and their helpers show up.
is_protected() {
  case "$1" in
    systemd* | init* | '(sd-pam)' | tmux* | screen | claude* | codex* | agy* | gemini* | node | MainThread) return 0 ;;
    login | sshd* | SessionLeader | Relay* | dbus-* | '' ) return 0 ;;
    [0-9]*.[0-9]*.[0-9]*) return 0 ;;               # claude's version-named binary
  esac
  return 1
}

send_sig() {  # send_sig SIGNAL PID
  [ "$PROC" = /proc ] || return 1                   # a fake tree never reaches the real kill
  builtin kill -s "$1" -- "$2" 2>/dev/null
}

start_of() {  # start_of PID -> BORN (start time), KIND (command); fails when the pid is gone
  local line; local -a f
  BORN=''; KIND=''
  { read -r line < "$PROC/$1/stat"; } 2>/dev/null || return 1
  KIND=${line#*\(}; KIND=${KIND%\)*}
  read -ra f <<< "${line##*\) }"
  BORN=${f[19]:-}
  [ -n "$BORN" ]
}

signal_member() {  # signal_member SIGNAL PID: only while the pid is still the process we scanned
  start_of "$2" && [ "$BORN" = "${BT[$2]}" ] && send_sig "$1" "$2"
}

# find_chain -> CHAIN (root first), PATTERN. Depth counts a process whose command equals its
# grandparent's as one more link, which covers both "a a a a" and "a b a b".
find_chain() {
  local -A depth=()
  local -a stack
  local pid p gp d best='' best_d=0
  CHAIN=(); PATTERN=''
  for pid in "${!CM[@]}"; do
    stack=(); p=$pid
    while [ -n "${CM[$p]+x}" ] && [ -z "${depth[$p]+x}" ]; do
      depth[$p]=0; stack+=("$p"); p=${PP[$p]}       # 0 = being walked, also ends a cycle
    done
    while [ "${#stack[@]}" -gt 0 ]; do
      p=${stack[-1]}; unset 'stack[-1]'
      gp=${PP[$p]}
      if [ -z "${CM[$gp]+x}" ]; then d=1
      else
        d=2; gp=${PP[$gp]}
        [ "${CM[$gp]-}" = "${CM[$p]}" ] && [ -n "${CM[$gp]+x}" ] && d=$((depth[${PP[$p]}] + 1))
      fi
      depth[$p]=$d
      [ "$d" -gt "$best_d" ] && { best_d=$d; best=$p; }
    done
  done
  [ "$best_d" -gt "$CHAIN_DEPTH" ] || return 1
  local -a up=()
  p=$best
  for ((d = best_d; d > 0; d--)); do up+=("$p"); p=${PP[$p]}; done
  for ((d = ${#up[@]} - 1; d >= 0; d--)); do CHAIN+=("${up[d]}"); done
  PATTERN="${CM[${CHAIN[0]}]}/${CM[${CHAIN[1]}]}"
  # A shell started by tmux, claude or a login can fit the pattern: it is the session, not the chain.
  if is_protected "${CM[${PP[${CHAIN[0]}]}]-}"; then
    case "${CM[${CHAIN[0]}]}" in bash | sh | dash | zsh | fish) CHAIN=("${CHAIN[@]:1}") ;; esac
  fi
  return 0
}

# kill_chain -> KILLED. Stop everything first, so no member forks or reacts, then kill.
kill_chain() {
  local tip i kid kid_list want more
  KILLED=0
  # The tip is the one forking, and it has forked since the scan: stop it, then follow its children.
  tip=${CHAIN[-1]}
  signal_member STOP "$tip"
  for ((i = 0; i < 200000; i++)); do
    want=${CM[${CHAIN[-2]}]}; more=''
    kid_list=''
    { read -r kid_list < "$PROC/$tip/task/$tip/children"; } 2>/dev/null || :
    for kid in $kid_list; do
      { start_of "$kid" && [ "$KIND" = "$want" ]; } || continue
      # shellcheck disable=SC2034  # ST and TH are read by the snapshot in task-census.sh
      { CM[$kid]=$KIND; BT[$kid]=$BORN; PP[$kid]=$tip; ST[$kid]=T; TH[$kid]=1; }
      CHAIN+=("$kid"); tip=$kid; more=1
      signal_member STOP "$tip"
      break
    done
    [ -n "$more" ] || break
  done
  local n=${#CHAIN[@]} scanned=$((${#CHAIN[@]} - i - 1))
  for ((i = scanned - 1; i >= 0; i--)); do signal_member STOP "${CHAIN[i]}"; done
  # Deepest first: killing a parent first orphans its child's process group, and the kernel then
  # sends a stopped orphan SIGCONT, which would let it run (and fork) again.
  for ((i = n - 1; i >= 0; i--)); do
    signal_member KILL "${CHAIN[i]}" && KILLED=$((KILLED + 1))
  done
}

check_runaway() {  # check_runaway TASKS: needs a fresh scan
  local tasks=$1 root parent key action last=0 last_key='' arg cmd='' n=0
  find_chain || return 0
  root=${CHAIN[0]}; parent=${PP[$root]}; key="$root:${BT[$root]}"
  while IFS= read -r -d '' arg && [ "$n" -lt 20 ]; do cmd+="$arg "; n=$((n + 1)); done 2>/dev/null < "$PROC/$root/cmdline"
  local links=${#CHAIN[@]} from="${CM[$parent]-?}[$parent]"
  if is_protected "${PATTERN%%/*}" || is_protected "${PATTERN#*/}"; then action=refused-protected
  elif [ -e "$ARMED" ]; then kill_chain; action="killed killed=$KILLED"
  else action=report-only
  fi
  stamp
  printf '%s RUNAWAY depth=%s pattern=%s root=%s parent=%s tasks=%s action=%s cmd=%s\n' \
    "$STAMP" "$links" "$PATTERN" "$root" "$from" "$tasks" "$action" "${cmd:0:300}" >> "$LOG"

  { read -r last last_key < "$MAIL_MARK"; } 2>/dev/null || :
  [[ $last =~ ^[0-9]+$ ]] || last=0
  [ "$key" = "$last_key" ] && return 0
  [ $((NOW - last)) -lt "$MAIL_GAP_S" ] && return 0
  printf '%s %s\n' "$NOW" "$key" > "$MAIL_MARK"
  # The command line stays in the local log: it can hold a secret, and mail leaves the machine.
  printf '0\nRunaway process chain on the desktop at %s: %s deep, pattern %s, root pid %s, started by %s, %s tasks in total. Action: %s. Details: %s (RUNAWAY line).\n' \
    "$STAMP" "$links" "$PATTERN" "$root" "$from" "$tasks" "$action" "$LOG" > "$OUTBOX"
}

flush_outbox() {  # flush_outbox TASKS: send the waiting mail once forks are safe; never blocks the loop
  local tries body
  [ -e "$OUTBOX" ] || return 0
  [[ $1 =~ ^[0-9]+$ ]] && [ "$1" -lt "$MAIL_MAX_TASKS" ] || return 0
  [ -n "$MAIL_PID" ] && builtin kill -0 "$MAIL_PID" 2>/dev/null && return 0
  { read -r tries; read -r body; } < "$OUTBOX"
  [[ $tries =~ ^[0-9]+$ ]] || tries=0
  if [ "$tries" -ge "$MAIL_TRIES" ]; then
    stamp; printf '%s mail given up after %s tries\n' "$STAMP" "$tries" >> "$LOG"
    rm -f -- "$OUTBOX"; return 0
  fi
  printf '%s\n%s\n' "$((tries + 1))" "$body" > "$OUTBOX"
  (
    if MAILBOX_SESSION=task-census timeout 30 "$MAILBOX" send "$MAIL_TO" --kind fyi "$body" > "$STATE/mail.out" 2>&1; then
      rm -f -- "$OUTBOX"
    fi
  ) &
  MAIL_PID=$!
}
