# shellcheck shell=bash
# cfn-tmux-agents shared helpers. Ported from cfn-fleet lib/common.sh +
# lib/cmd-spawn.sh guards (planning/HANDOFF_cfn-fleet-engines.md), with the
# roster/run-dir/worktree machinery stripped.

# shellcheck source=../../../cfn-scripts/lib/engine-bin.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../cfn-scripts/lib" && pwd -P)/engine-bin.sh"

# _ta_die CODE MSG — exit with a prefixed message on stderr.
_ta_die() {
  echo "tmux-agents: $2" >&2
  exit "$1"
}

# _ta_socket: dedicated tmux socket for agent sessions. TMUX_AGENTS_SOCKET
# env, else "tmux-agents". A dedicated socket keeps agent sessions isolated
# from the user's default tmux server, so kill-server only ever kills agents.
_ta_socket() {
  local sock="${TMUX_AGENTS_SOCKET:-tmux-agents}"
  sock="${sock//[^A-Za-z0-9_.-]/-}"
  printf '%s\n' "$sock"
}

# Per-lane servers (2026-11-19): one shared server meant one kill-server or
# one crash lost every lane (happened twice that day). Without an explicit
# --socket / TMUX_AGENTS_SOCKET, spawn of lane NAME uses its own server,
# socket tmux-agents-NAME; every other command looks there first, then on the
# legacy shared socket tmux-agents, so lanes spawned before keep working.
# TA_FORCED=1 (set by execute.sh main) means one socket for everything.
TA_LEGACY_SOCK="tmux-agents"
TA_FORCED=0
# spawn --cpu-cap: the lane's user scope is <prefix><lane>.scope (MDTWII's router matches it).
TA_CPU_CAP_UNIT_PREFIX="cfn-lane-"

# _ta_lane_sock NAME -> the per-lane socket name for NAME.
_ta_lane_sock() {
  local s="tmux-agents-$1"
  printf '%s\n' "${s//[^A-Za-z0-9_.-]/-}"
}

# _ta_sock_dir -> the directory tmux -L puts its sockets in.
_ta_sock_dir() {
  printf '%s/tmux-%s\n' "${TMUX_TMPDIR:-/tmp}" "$(id -u)"
}

# _ta_has SOCK NAME — exact-name session test (=NAME: no prefix matching).
_ta_has() {
  tmux -L "$1" has-session -t "=$2" 2>/dev/null
}

# _ta_tgt NAME — exact tmux target for pane/window/session-option commands
# (send-keys, capture-pane, display-message, set-option, show-options). Without
# the =, tmux falls back to a PREFIX match when NAME is absent, so a command for
# rev-lane-x hit rev-lane-x-r2. "=NAME:" is the form tmux 3.4 accepts for every
# such command. has-session and kill-session take "=NAME" (no colon) directly.
_ta_tgt() {
  printf '=%s:' "$1"
}

# _ta_find_sock NAME — echo the socket NAME lives on: the forced socket (when
# NAME is exactly on it), else
# its per-lane socket, else the legacy one. rc 1 when it is on neither.
_ta_find_sock() {
  # A forced socket still needs the exact name: with it absent, the callers'
  # tmux -t would otherwise reach a longer lane (rev-lane-x-r2) on that socket.
  if [ "$TA_FORCED" = 1 ]; then
    _ta_has "$TA_SOCK" "$1" || return 1
    printf '%s\n' "$TA_SOCK"; return 0
  fi
  local lane; lane=$(_ta_lane_sock "$1")
  if _ta_has "$lane" "$1"; then printf '%s\n' "$lane"; return 0; fi
  if _ta_has "$TA_LEGACY_SOCK" "$1"; then printf '%s\n' "$TA_LEGACY_SOCK"; return 0; fi
  return 1
}

# _ta_use_lane NAME — set TA_SOCK to where NAME lives. When it lives nowhere,
# TA_SOCK becomes the per-lane socket and TA_WHERE (for messages) names both
# places looked at; rc 1. A forced socket is left as is.
# shellcheck disable=SC2034  # TA_WHERE is read by execute.sh
_ta_use_lane() {
  local s
  if s=$(_ta_find_sock "$1"); then
    TA_SOCK="$s"; TA_WHERE="socket $s"; return 0
  fi
  TA_SOCK=$(_ta_lane_sock "$1")
  TA_WHERE="socket $TA_SOCK or legacy socket $TA_LEGACY_SOCK"
  return 1
}

# _ta_all_socks — every socket that may hold lanes: the forced one alone, else
# each live tmux-agents-* socket in the socket dir plus the legacy socket.
# Stale socket files (tmux 3.4 leaves them when a server exits) are skipped.
_ta_all_socks() {
  if [ "$TA_FORCED" = 1 ]; then printf '%s\n' "$TA_SOCK"; return 0; fi
  local f
  for f in "$(_ta_sock_dir)"/tmux-agents-*; do
    [ -S "$f" ] || continue
    tmux -L "${f##*/}" ls >/dev/null 2>&1 && printf '%s\n' "${f##*/}"
  done
  tmux -L "$TA_LEGACY_SOCK" ls >/dev/null 2>&1 && printf '%s\n' "$TA_LEGACY_SOCK"
  return 0
}

# _ta_reap_lane_sock SOCK NAME — after a session on NAME's own per-lane
# server is killed: when no session is left, stop the server and remove the
# socket file tmux leaves behind. Never touches a forced or legacy socket.
_ta_reap_lane_sock() {
  [ "$TA_FORCED" = 1 ] && return 0
  [ "$1" = "$(_ta_lane_sock "$2")" ] || return 0
  local left
  left=$(tmux -L "$1" ls -F '#S' 2>/dev/null || true)
  [ -z "$left" ] || return 0
  tmux -L "$1" kill-server 2>/dev/null || true
  local f; f="$(_ta_sock_dir)/$1"
  if [ -S "$f" ] && ! tmux -L "$1" ls >/dev/null 2>&1; then
    rm -f -- "$f"
  fi
  return 0
}

# _ta_env_seconds VAR DEFAULT — numeric env knob or the default.
_ta_env_seconds() {
  local v="${!1:-}"
  [[ "$v" =~ ^[0-9]+$ ]] && { printf '%s\n' "$v"; return 0; }
  printf '%s\n' "$2"
}

# _ta_zombie_exit_status PID — exit status of a child that exited but was never
# reaped, read from /proc/PID/stat (field 52, exit_code, Linux 3.5+). Echoes
# digits, rc 1 when PID is not a zombie or /proc is absent (macOS).
# BUG dead-pane-status-unknown (2026-11-20): tmux 3.4 sometimes sees the pty
# EOF before SIGCHLD and then never reaps the child: #{pane_dead} is 1 but
# #{pane_dead_status} stays empty and no "Pane is dead (status N)" line is
# drawn, so the status is lost for good (~1 spawn in 6 of a fast-dying engine).
_ta_zombie_exit_status() {
  local pid="$1" rest code
  [[ "$pid" =~ ^[0-9]+$ ]] && [ -r "/proc/$pid/stat" ] || return 1
  rest=$(sed -e 's/^.*) //' "/proc/$pid/stat" 2>/dev/null) || return 1
  [ "$(printf '%s\n' "$rest" | awk '{print $1}')" = Z ] || return 1
  code=$(printf '%s\n' "$rest" | awk '{print $50}')
  [[ "$code" =~ ^[0-9]+$ ]] || return 1
  if [ $((code & 127)) -eq 0 ]; then printf '%s\n' $((code >> 8)); else printf '%s\n' $((128 + (code & 127))); fi
}

# _ta_pane_wait SOCK TARGET REGEX TIMEOUT_S — poll capture-pane until a line
# matches REGEX; echo the (first) matching line, rc 1 on timeout. The noise
# filter is load-bearing: without it the poll can match its own echo of the
# launch command or a send-keys payload.
_ta_pane_wait() {
  local sock="$1" tgt="$2" re="$3" timeout="$4" i=0 line
  local max=$((timeout * 5))
  while [ "$i" -lt "$max" ]; do
    # a dead pane (kept by remain-on-exit) will never match: stop polling
    [ "$(tmux -L "$sock" display-message -p -t "$(_ta_tgt "$tgt")" '#{pane_dead}' 2>/dev/null || echo 1)" = 1 ] && return 1
    line=$(tmux -L "$sock" capture-pane -p -t "$(_ta_tgt "$tgt")" 2>/dev/null \
      | sed -e 's/\r$//' -e 's/[[:space:]]*$//' -e '/^$/d' \
      | grep -v -E -- 'exec |--model |send-keys|^unset |cfn-spawn-launch' \
      | grep -E -- "$re" || true)
    line="${line%%$'\n'*}"
    if [ -n "$line" ]; then
      printf '%s\n' "$line"
      return 0
    fi
    sleep 0.2
    i=$((i + 1))
  done
  return 1
}

# _ta_pane_raw SOCK TARGET LINES — lightly cleaned pane tail for humans:
# CR and trailing space stripped, blanks kept for context.
_ta_pane_raw() {
  tmux -L "$1" capture-pane -p -t "$(_ta_tgt "$2")" 2>/dev/null \
    | sed -e 's/\r$//' -e 's/[[:space:]]*$//' \
    | tail -n "${3:-40}"
}

# _ta_tmux_server_warn SOCKET — warn (never fail) when the tmux server's
# global env carries inherited ANTHROPIC_*/OPENAI_* vars; the per-session
# -e vars only ADD, they cannot clear these.
_ta_tmux_server_warn() {
  local sock="$1" line names="" n
  while IFS= read -r line; do
    case "$line" in
      ANTHROPIC_*|OPENAI_*) names+="${names:+ }${line%%=*}" ;;
    esac
  done < <(tmux -L "$sock" show-environment -g 2>/dev/null || true)
  [ -n "$names" ] || return 0
  echo "WARN tmux: server socket '$sock' carries inherited vars:$names" >&2
  for n in $names; do
    echo "WARN tmux:   clear with: tmux -L $sock set-environment -gu $n" >&2
  done
  return 0
}

# _ta_codex_flag_check DIR — Codex delegation gate (global CLAUDE.md): the
# codex engine may only run in projects whose CLAUDE.md carries a literal
# codex=true line. Dies 66 naming the file when absent.
_ta_codex_flag_check() {
  local f="$1/CLAUDE.md"
  if [ ! -f "$f" ] || ! grep -Eq '^[[:space:]]*codex=true[[:space:]]*$' "$f"; then
    _ta_die 66 "spawn: codex engine requires a literal 'codex=true' line in $f (Codex delegation gate; add it to the project's CLAUDE.md or use claude-sub/glm)"
  fi
}

# _ta_codex_force_args WORD... — print the final codex argv, one word per
# line. BUG codex-approval-lost (2026-11-18): --args replaces the registry
# args, so a caller's "-s danger-full-access" or "--cd X" dropped
# --ask-for-approval never and the worker stopped on approval prompts.
# Policy: codex workers NEVER ask. Drops every -a/--ask-for-approval (space
# and = forms), every -c/--config approval_policy override and --full-auto
# (it implies on-request), then appends one "--ask-for-approval never". The
# caller's sandbox (-s/--sandbox/sandbox_mode override) is kept; without one
# it adds --sandbox workspace-write. --dangerously-bypass-approvals-and-sandbox
# is left as is and no -a/-s is added (codex rejects it combined with -a/-s).
# Always appends "-c check_for_update_on_startup=false" and drops a caller's
# own value (BUG codex-update-at-launch, 2026-12-13).
_ta_codex_force_args() {
  local -a keep=()
  local w sandbox=0 bypass=0 skip=0 cfg=0
  for w in "$@"; do
    if [ "$skip" = 1 ]; then skip=0; continue; fi
    if [ "$cfg" = 1 ]; then
      case "$w" in approval_policy*|check_for_update_on_startup*) cfg=0; unset 'keep[-1]'; continue ;; esac
      cfg=0; keep+=("$w"); continue
    fi
    case "$w" in
      -a|--ask-for-approval) skip=1; continue ;;
      -a=*|-a?*|--ask-for-approval=*|--full-auto) continue ;;
      -c|--config) cfg=1; keep+=("$w"); continue ;;
      --config=approval_policy*|-capproval_policy*) continue ;;
      --config=check_for_update_on_startup*|-ccheck_for_update_on_startup*) continue ;;
      -s|--sandbox|-s?*|--sandbox=*|--config=sandbox_mode*) sandbox=1 ;;
      --dangerously-bypass-approvals-and-sandbox) bypass=1 ;;
    esac
    keep+=("$w")
  done
  local -a out=(${keep[@]+"${keep[@]}"})
  if [ "$bypass" = 0 ]; then
    [ "$sandbox" = 1 ] || out+=(--sandbox workspace-write)
    out+=(--ask-for-approval never)
  fi
  # BUG codex-update-at-launch (2026-12-13): no startup update check, so the
  # "Update now" modal never shows; a caller's own setting is dropped above.
  out+=(-c check_for_update_on_startup=false)
  printf '%s\n' "${out[@]}"
}

# _ta_codex_auth_warn — subscription billing needs auth_mode chatgpt in
# ~/.codex/auth.json. Warn only; the hard refusal is the unset-list guard.
_ta_codex_auth_warn() {
  local af="${HOME:-}/.codex/auth.json" mode=""
  if [ ! -f "$af" ]; then
    echo "WARN codex: $af not found; cannot confirm ChatGPT-plan auth (spawn proceeds; check billing mode)" >&2
    return 0
  fi
  mode=$(sed -n 's/.*"auth_mode"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$af" | head -n1)
  if [ "$mode" != "chatgpt" ]; then
    echo "WARN codex: $af auth_mode='${mode:-unknown}' (subscription billing needs auth_mode chatgpt)" >&2
  fi
}

# _ta_claude_repo_settings_warn DIR — armed (no _ prefix) ANTHROPIC_BASE_URL/
# ANTHROPIC_AUTH_TOKEN keys in the project's .claude settings apply at Claude
# Code startup regardless of the pane env. Warn with file:line.
_ta_claude_repo_settings_warn() {
  local dir f hit v
  for dir in "$@"; do
    [ -n "$dir" ] || continue
    for f in "$dir/.claude/settings.local.json" "$dir/.claude/settings.json"; do
      [ -f "$f" ] || continue
      while IFS= read -r hit; do
        [ -n "$hit" ] || continue
        v=$(printf '%s' "${hit#*:}" | sed -n 's/[^"]*"\(ANTHROPIC_[A-Z_]*\)".*/\1/p')
        echo "WARN claude: ${f}:${hit%%:*} arms ${v:-ANTHROPIC_*} in its env block; the pane env cannot override it (disarm with a _ prefix)" >&2
      done < <(grep -nE '"(ANTHROPIC_BASE_URL|ANTHROPIC_AUTH_TOKEN)"' "$f" 2>/dev/null || true)
    done
  done
  return 0
}

# _ta_resolve_bin BIN — absolute path of the engine binary, resolved in the
# LAUNCHING shell (a leading $HOME or ~ is expanded; a bare name goes
# through this shell's PATH). rc 1 when it does not exist or is not
# executable. Spawn calls this before any side effect: a missing binary
# used to surface only as a dead pane and an empty "no banner match" dump.
_ta_resolve_bin() {
  # Prints an ABSOLUTE path (directory part physical, the file itself kept so a
  # symlinked launcher such as ~/.local/bin/claude stays what it is), or rc 1.
  # A path with a slash must already be absolute; a bare name is looked up only
  # in absolute PATH entries ("." or "" would pick a file in the pane's cwd).
  local b="$1" p d IFS
  # shellcheck disable=SC2016,SC2088  # literal $HOME / ~ from the registry
  case "$b" in '$HOME/'*) b="${HOME}/${b#\$HOME/}" ;; '~/'*) b="${HOME}/${b#\~/}" ;; esac
  case "$b" in
    /*) p="$b" ;;
    */*) return 1 ;;
    *) p=""
       IFS=:
       for d in $PATH; do
         case "$d" in /*) ;; *) continue ;; esac
         if [ -f "$d/$b" ] && [ -x "$d/$b" ]; then p="$d/$b"; break; fi
       done
       unset IFS
       # Per-user installs (agy, claude) live in ~/.local/bin, which a
       # non-login shell may not have on PATH (cfn-scripts/lib/engine-bin.sh).
       [ -n "$p" ] || p=$(cfn_engine_bin_fallback "$b") || return 1 ;;
  esac
  [ -f "$p" ] && [ -x "$p" ] || return 1
  d=$(cd "$(dirname "$p")" 2>/dev/null && pwd -P) || return 1
  printf '%s/%s\n' "$d" "$(basename "$p")"
}

# _ta_shebang_interp FILE — for a script whose #! line names an interpreter
# (`#!/usr/bin/env node`, `#!/usr/bin/env -S node --flag`, `#!/bin/bash`),
# print that interpreter's name or path; print nothing for binaries.
_ta_shebang_interp() {
  local f="$1" line w
  local -a words=()
  [ "$(head -c 2 "$f" 2>/dev/null || true)" = "#!" ] || return 0
  line=$(head -n 1 "$f" 2>/dev/null | tr -d '\r') || return 0
  read -r -a words <<< "${line#\#!}"
  [ "${#words[@]}" -gt 0 ] || return 0
  if [ "$(basename "${words[0]}")" = "env" ]; then
    for w in "${words[@]:1}"; do
      case "$w" in -*|*=*) continue ;; esac
      printf '%s\n' "$w"
      return 0
    done
    return 0
  fi
  printf '%s\n' "${words[0]}"
}

# _ta_send_followup SOCK TARGET TEXT — mid-turn follow-up through the shared
# tui_send_followup (cfn-scripts/lib/tui-prompt.sh): text, settle, Enter, then
# a landing check with bounded Enter retries (long text becomes a paste block
# that needs a second Enter). rc 0 submitted, 1 tmux failure, 2 never submitted.
_ta_send_followup() {
  tui_send_followup "$1" "$(_ta_tgt "$2")" "$3"
}

# _ta_gate_cleared SOCK TARGET LINE — after a startup-modal key, wait (up to
# 4s) until LINE is gone from the pane, so the next poll does not re-match the
# stale screen and send a second key into the next screen.
_ta_gate_cleared() {
  local i
  for ((i = 0; i < 20; i++)); do
    tmux -L "$1" capture-pane -p -t "$(_ta_tgt "$2")" 2>/dev/null \
      | sed -e 's/\r$//' -e 's/[[:space:]]*$//' | grep -Fxq -- "$3" || return 0
    sleep 0.2
  done
  return 0
}

# _ta_settings_error_exit SOCK TARGET: Claude Code is showing its "Settings
# Error" menu (a settings file it cannot read). Print the file it names and the
# screen, kill the session and exit 68. The menu is never answered: picking
# "continue" would hide the broken config (BUG glm-settings-error-stall).
_ta_settings_error_exit() {
  local scr f
  scr=$(tmux -L "$1" capture-pane -p -t "$(_ta_tgt "$2")" 2>/dev/null | sed -e 's/\r$//' -e 's/[[:space:]]*$//' -e '/^$/d' || true)
  f=$(tui_settings_error "$scr" || true)
  echo "spawn: $2: Claude Code stopped at a Settings Error screen for ${f:-an unnamed settings file} (unreadable settings file; a zai-fence mask that is not a regular file shows this). Not answered; fix the file and respawn. Screen:" >&2
  printf '%s\n' "${scr:-(pane empty or gone)}" | tail -n 12 >&2
  tmux -L "$1" kill-session -t "=$2" 2>/dev/null || true
  exit 68
}

# Codex ready marker (BUG codex-first-chars-lost, 2026-12-11): the "OpenAI Codex"
# banner draws before the TUI reads keys; text typed then lost its start. Ready
# = the input placeholder shows and no working line (tui_busy, shared lib).
# _ta_codex_screen_ready SCREEN: rc 0 when SCREEN is a ready Codex input.
_ta_codex_screen_ready() {
  grep -Fq 'Ask Codex to do anything' <<<"$1" && ! tui_busy "$1"
}

# _ta_codex_screen_up SCREEN: rc 0 when the Codex TUI is up and takes typed text:
# placeholder, a working line (Codex queues input while Working) or an input
# prompt line (a box holding partly typed text hides the placeholder). A fresh
# pane showing only the banner, or nothing, is not up. Used by send.
_ta_codex_screen_up() {
  grep -Fq 'Ask Codex to do anything' <<<"$1" && return 0
  tui_busy "$1" && return 0
  grep -Eq '^[[:space:]]*(›|❯|>)([[:space:]]|$)' <<<"$1"
}

# _ta_lane_kind SOCK TARGET: engine kind of a lane ("codex" or empty). Spawn
# stores it in the session option @ta_kind; older lanes fall back to the pane
# command name.
_ta_lane_kind() {
  local k
  k=$(tmux -L "$1" show-options -qv -t "$(_ta_tgt "$2")" @ta_kind 2>/dev/null || true)
  if [ -z "$k" ]; then
    k=$(tmux -L "$1" display-message -p -t "$(_ta_tgt "$2")" '#{pane_current_command}' 2>/dev/null || true)
    case "$k" in *codex*) k=codex ;; *) k="" ;; esac
  fi
  printf '%s' "$k"
}

# _ta_wait_ready SOCK TARGET KIND LABEL [MODE]: block until the lane can take
# typed text. Only codex has a marker; other kinds return 0 at once. MODE
# "ready" (default, spawn): placeholder AND not busy. MODE "up" (send): the TUI
# is up, busy or not (_ta_codex_screen_up). Timeout:
# TA_READY_TIMEOUT seconds (60). rc 0 ready, 1 timeout (error printed), 2 pane
# dead (error printed). LABEL prefixes the error ("send" / "spawn").
_ta_wait_ready() {
  local sock="$1" tgt="$2" kind="$3" label="$4" mode="${5:-ready}" t deadline scr pred=_ta_codex_screen_ready
  [ "$kind" = codex ] || return 0
  [ "$mode" != up ] || pred=_ta_codex_screen_up
  t=$(_ta_env_seconds TA_READY_TIMEOUT 60)
  deadline=$((SECONDS + t))
  while :; do
    _tui_pane_dead "$sock" "$(_ta_tgt "$tgt")" && {
      echo "$label: lane '$tgt' pane is dead; nothing typed" >&2; return 2; }
    scr=$(_tui_screen "$sock" "$(_ta_tgt "$tgt")")
    "$pred" "$scr" && return 0
    [ "$SECONDS" -lt "$deadline" ] || break
    sleep 0.2
  done
  echo "$label: lane '$tgt' not ready after ${t}s (TA_READY_TIMEOUT): the Codex input box never showed (placeholder 'Ask Codex to do anything'$([ "$mode" = up ] || echo ' with no Working line')); nothing typed. Inspect: execute.sh capture $tgt --socket $sock" >&2
  return 1
}

# First-prompt ready check, send and landing check: shared with cfn-fleet in
# cfn-scripts/lib/tui-prompt.sh (tui_send_first_prompt), sourced by execute.sh.

# _ta_trust_re KIND: the folder-trust prompt pattern for an engine kind (ERE).
# Bracketed first letters: Codex 0.171 prints "Trust this folder?" (capital T);
# the old lowercase-only pattern missed it (mdtwii-tooling, 2026-11-21).
_ta_trust_re() {
  case "$1" in
    claude) printf '%s' "Do you trust the files in this folder|Yes, I trust this folder" ;;
    codex)  printf '%s' "[Tt]rust this folder|[Ww]ork in this folder" ;;
    # Antigravity CLI 1.5.25 (gemini-*): "Do you trust the contents of this
    # project?" with "> Yes, I trust this folder" preselected (Enter).
    agy)    printf '%s' "trust the contents of this project|I trust this folder" ;;
    *)      printf '' ;;
  esac
}

# _ta_mailbox_session_line LANE: prints MAILBOX_SESSION=<name> for the pane env.
# Name: TMUX_AGENTS_MAILBOX_SESSION, else the lane name. Workers must sign mail
# as themselves, never with the master's inherited name (mdtwii-tooling,
# 2026-11-21: misrouted art-desk replies). An invalid override returns 1 (the
# caller refuses); a lane name that is not a valid mailbox name prints nothing
# and warns, so the caller unsets any inherited value instead.
_ta_mailbox_session_line() {
  local lane="$1" ov="${TMUX_AGENTS_MAILBOX_SESSION:-}"
  if [ -n "$ov" ]; then
    [[ "$ov" =~ ^[a-z0-9-]+$ ]] || { echo "ERROR spawn: TMUX_AGENTS_MAILBOX_SESSION='$ov' must be [a-z0-9-] only" >&2; return 1; }
    printf 'MAILBOX_SESSION=%s' "$ov"; return 0
  fi
  if [[ "$lane" =~ ^[a-z0-9-]+$ ]]; then printf 'MAILBOX_SESSION=%s' "$lane"; return 0; fi
  echo "WARN spawn: lane name '$lane' is not a valid mailbox name ([a-z0-9-]); MAILBOX_SESSION left unset (set TMUX_AGENTS_MAILBOX_SESSION)" >&2
  return 0
}

# _ta_owner_lines OWNER: CFN_LANE_OWNER=<owner> (and CFN_TASK_ID=<id> when the
# master env has one) for the pane env, one per line. OWNER defaults to this
# session's MAILBOX_SESSION; neither -> nothing (cfn-agent-status falls back to
# <project>-master). Owner is a mailbox address or name ([a-z0-9-/]); a bad
# value returns 1 so spawn refuses. LANE: an owner naming the lane itself
# (bare name or */s/<lane>) is dropped with a warning: its nudges only woke the
# lane (MDTWII start-worker.sh spawned with MAILBOX_SESSION=<lane>, 2026-12-16).
_ta_owner_lines() {
  local owner="${1:-${MAILBOX_SESSION:-}}" lane="${2:-}" task="${CFN_TASK_ID:-}" lines=""
  if [ -n "$owner" ] && [ -n "$lane" ] && [ "${owner##*/}" = "$lane" ]; then
    echo "WARN spawn: owner '$owner' is the lane itself; left unset (pass --owner <who started it>)" >&2
    owner=""
  fi
  if [ -n "$owner" ]; then
    [[ "$owner" =~ ^[a-z0-9-]+(/[a-z0-9-]+){0,2}$ ]] || { echo "ERROR spawn: owner '$owner' must be a mailbox address or name ([a-z0-9-/])" >&2; return 1; }
    lines="CFN_LANE_OWNER=$owner"
  fi
  if [ -n "$task" ]; then
    [[ "$task" =~ ^[A-Za-z0-9._:-]{1,64}$ ]] || { echo "ERROR spawn: CFN_TASK_ID='$task' must be [A-Za-z0-9._:-]" >&2; return 1; }
    lines="${lines:+$lines$'\n'}CFN_TASK_ID=$task"
  fi
  printf '%s' "$lines"
}
