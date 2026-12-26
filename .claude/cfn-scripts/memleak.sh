#!/usr/bin/env bash
# memleak: list WSL processes ranked by memory, with the swap each one uses.
# memleak-kill: ask, one by one, whether to stop each process over a share of total memory.
#
#   memleak [N]              top N processes (default 20)
#   memleak-kill [PCT] [-y]  candidates at PCT percent of memory or more (default 10)
#                            -y stops ordinary processes without asking; agent sessions
#                            (claude, codex, agy) are always asked about
#   memleak.sh install       link both names into ~/.local/bin
#
# Never offered: shells, tmux, system services, docker, and this command's own parents.
# The automatic killer is a separate tool: wsl-memory-monitor.sh.
set -euo pipefail

SELF=$(readlink -f "$0")
PROTECTED='^(bash|sh|zsh|fish|tmux.*|systemd.*|init.*|\(sd-pam\)|sshd.*|dbus.*|cron|snapd|dockerd|containerd.*|Relay.*|SessionLeader|login|sudo)$'
AGENT='^(claude|codex|agy)$'
GRACE=${MEMLEAK_GRACE:-5}           # seconds between the polite stop and the forced one
TOTAL_KB=${MEMLEAK_TOTAL_KB:-$(awk '/^MemTotal/ {print $2}' /proc/meminfo)}   # test seam
ONLY_PIDS=${MEMLEAK_ONLY_PIDS:-}    # test seam: consider only these pids

usage() { sed -n '2,13p' "$SELF" | sed 's/^# \{0,1\}//'; }

is_num() { [[ "$1" =~ ^[0-9]+$ ]]; }

# Lines "rss_kb swap_kb pid name", largest memory first.
rows() {
  local files=() p
  if [ -n "$ONLY_PIDS" ]; then
    for p in $ONLY_PIDS; do files+=("/proc/$p/status"); done
  else
    files=(/proc/[0-9]*/status)
  fi
  # Processes may vanish mid-read; kernel threads have no VmRSS and are left out.
  { cat "${files[@]}" 2>/dev/null || true; } | awk '
    function out() { if (rss != "") print rss, swap + 0, pid, name }
    /^Name:/   { out(); rss = ""; swap = 0; name = $2 }
    /^Pid:/    { pid = $2 }
    /^VmRSS:/  { rss = $2 }
    /^VmSwap:/ { swap = $2 }
    END { out() }' | sort -rn
}

start_time() { sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | awk '{print $20}'; }

# Gone, or a zombie: nothing left to stop.
is_dead() { local s; s=$(sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | cut -c1) || true; [ -z "$s" ] || [ "$s" = Z ]; }

args_of() { local a; a=$({ tr '\0\n' '  ' < "/proc/$1/cmdline"; } 2>/dev/null) || true; printf '%s' "${a:0:$2}"; }

show() { # rss swap pid name
  awk -v r="$1" -v s="$2" -v p="$3" -v t="$TOTAL_KB" -v n="$4" -v a="$(args_of "$3" 90)" \
    'BEGIN { printf "%8d %6.1f%% %8d %8d  %-14s %s\n", p, r * 100 / t, r / 1024, s / 1024, n, a }'
}

header() { printf '%8s %7s %8s %8s  %-14s %s\n' PID MEM% "MEM MB" "SWAP MB" NAME COMMAND; }

list() {
  local n=${1:-20} rss swap pid name all
  is_num "$n" || { usage >&2; exit 2; }
  all=$(rows)
  [ -n "$all" ] || { echo "memleak: could not read any process" >&2; exit 2; }
  free -m | awk '/^Mem:/ {printf "Memory: %d of %d MB used, %d MB available\n", $3, $2, $7}
                 /^Swap:/ {printf "Swap:   %d of %d MB used\n\n", $3, $2}'
  header
  while read -r rss swap pid name; do show "$rss" "$swap" "$pid" "$name"; done < <(awk -v n="$n" 'NR <= n' <<< "$all")
}

ancestors() {
  local p=$$
  while [ -n "$p" ] && [ "$p" -gt 1 ]; do
    echo "$p"
    p=$(sed 's/.*) //' "/proc/$p/stat" 2>/dev/null | awk '{print $2}') || break
  done
}

stop() { # pid start-time
  local i
  # A reused pid belongs to somebody else: compare the start time right before the signal.
  [ "$(start_time "$1")" = "$2" ] || { echo "  $1 already ended"; return 0; }
  kill -TERM "$1" 2>/dev/null || { echo "  $1 could not be stopped (not yours, or already ended)"; return 0; }
  for ((i = 0; i < GRACE * 5; i++)); do
    if is_dead "$1"; then echo "  $1 stopped"; return 0; fi
    sleep 0.2
  done
  if [ "$(start_time "$1")" = "$2" ]; then kill -KILL "$1" 2>/dev/null || true; fi
  sleep 0.3
  if is_dead "$1"; then echo "  $1 stopped (forced)"; else echo "  $1 is still running"; fi
}

kill_over() {
  local pct=10 yes=0 a rss swap pid name mine began reply found=0 all
  for a in "$@"; do
    case "$a" in
      -y|--yes) yes=1 ;;
      *) a=${a%\%}; is_num "$a" && [ "$a" -ge 1 ] && [ "$a" -le 100 ] || { usage >&2; exit 2; }; pct=$a ;;
    esac
  done
  all=$(rows)
  [ -n "$all" ] || { echo "memleak-kill: could not read any process" >&2; exit 2; }
  mine=" $(ancestors | tr '\n' ' ') "
  # fd 3 carries the list so the questions can read the keyboard.
  while read -r rss swap pid name <&3; do
    [ $((rss * 100)) -ge $((pct * TOTAL_KB)) ] || break
    began=$(start_time "$pid")
    [ -n "$began" ] || continue
    [ "$found" = 1 ] || header
    found=1
    show "$rss" "$swap" "$pid" "$name"
    if [[ "$name" =~ $PROTECTED ]] || [[ "$mine" == *" $pid "* ]]; then echo "  protected, skipped"; continue; fi
    if [ "$yes" = 0 ] || [[ "$name" =~ $AGENT ]]; then
      if [[ "$name" =~ $AGENT ]]; then printf '  This is an agent session. '; else printf '  '; fi
      printf 'Stop %s? [y/N] ' "$pid"
      reply=""
      read -r reply || echo
      [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]] || { echo "  left running"; continue; }
    fi
    stop "$pid" "$began"
  done 3<<< "$all"
  [ "$found" = 1 ] || echo "Nothing is using $pct% of memory or more. Try a lower number, such as: memleak-kill 5"
}

install_links() {
  local n
  mkdir -p "$HOME/.local/bin"
  for n in memleak memleak-kill; do
    if [ -e "$HOME/.local/bin/$n" ] && [ ! -L "$HOME/.local/bin/$n" ]; then
      echo "memleak: $HOME/.local/bin/$n is a real file, not replacing it" >&2; exit 1
    fi
    ln -sfn "$SELF" "$HOME/.local/bin/$n"
  done
  echo "installed: memleak, memleak-kill"
}

case "${1:-}" in -h|--help) usage; exit 0 ;; esac
case "$(basename "$0")" in
  memleak-kill) kill_over "$@" ;;
  *) case "${1:-}" in
       install) install_links ;;
       kill) shift; kill_over "$@" ;;
       *) list "$@" ;;
     esac ;;
esac
