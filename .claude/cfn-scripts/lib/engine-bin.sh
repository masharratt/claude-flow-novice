# shellcheck shell=bash
# engine-bin.sh: where spawners look for an engine binary that is not on PATH.
# Shared by cfn-tmux-agents (_ta_resolve_bin) and cfn-fleet (cmd-spawn.sh).
# Functions only, silent, safe to re-source.
#
# Per-user installers (Antigravity CLI agy, Claude Code) put their launcher in
# ~/.local/bin, which a non-login shell or a tmux server started from cron may
# not have on PATH (2026-12-07, agy 1.5.25).

# cfn_engine_bin_fallback NAME: print $HOME/.local/bin/NAME when it is an
# executable file; rc 1 otherwise. NAME must be a bare command name.
cfn_engine_bin_fallback() {
  local n="$1" p
  case "$n" in ""|*/*) return 1 ;; esac
  [ -n "${HOME:-}" ] || return 1
  case "$HOME" in /*) ;; *) return 1 ;; esac
  p="$HOME/.local/bin/$n"
  [ -f "$p" ] && [ -x "$p" ] || return 1
  printf '%s\n' "$p"
}
