#!/usr/bin/env bash
# cfn-harness-audit drift check for one host (local, or --host ALIAS over ssh).
#   drift.sh [--repo DIR] [--host ALIAS]
# Prints: missing=[...] unexpected=[...]
#   missing:    checkout-behind-origin:N, claude-md-not-symlink (or wrong target),
#               hook-missing:PATH, hook-retired:PATH, rtk-not-on-path
#   unexpected: hook-duplicate:PATH (same script wired twice in settings.json)
# Exit 0 clean, 1 any missing, 2 settings.json unreadable.
set -uo pipefail
REPO="" HOST=""
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO="$2"; shift 2 ;;
    --host) HOST="$2"; shift 2 ;;
    *) echo "usage: drift.sh [--repo DIR] [--host ALIAS]" >&2; exit 2 ;;
  esac
done
if [ -n "$HOST" ]; then
  # Remote repo path is the same relative to $HOME unless --repo is given.
  exec ssh "$HOST" bash -s -- ${REPO:+--repo "$REPO"} < "${BASH_SOURCE[0]}"
fi
[ -n "$REPO" ] || REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." 2>/dev/null && pwd -P)"
[ -n "$REPO" ] || REPO="$HOME/Projects/claude-flow-novice-src"
SETTINGS="$HOME/.claude/settings.json"
missing=() unexpected=()

jq -e . "$SETTINGS" >/dev/null 2>&1 || { echo "drift: settings unreadable: $SETTINGS" >&2; echo "missing=[settings-unreadable] unexpected=[]"; exit 2; }

# 1. checkout behind origin/main
git -C "$REPO" fetch -q origin 2>/dev/null
behind=$(git -C "$REPO" rev-list --count HEAD..origin/main 2>/dev/null || echo 0)
[ "${behind:-0}" -gt 0 ] && missing+=("checkout-behind-origin:$behind")

# 2. CLAUDE.md is a symlink into the repo
cm="$HOME/.claude/CLAUDE.md"
if [ ! -L "$cm" ]; then missing+=("claude-md-not-symlink")
else
  tgt=$(readlink -f "$cm" 2>/dev/null); rrepo=$(readlink -f "$REPO" 2>/dev/null)
  case "$tgt" in "$rrepo"/*) ;; *) missing+=("claude-md-target-outside-repo:$tgt") ;; esac
fi

# 3. hook commands: first path-like token must exist and not be a retired stub
declare -A seen=()
hook_cmds=$(jq -r '[.. | objects | select(.type? == "command") | .command] | .[]' "$SETTINGS" 2>/dev/null)
while IFS= read -r cmd; do
  [ -n "$cmd" ] || continue
  for tok in $cmd; do
    tok="${tok//\$\{HOME\}/$HOME}"; tok="${tok//\$HOME/$HOME}"; tok="${tok/#\~/$HOME}"; tok="${tok//[\"\']/}"
    case "$tok" in /*) ;; *) continue ;; esac
    if [ ! -e "$tok" ]; then missing+=("hook-missing:$tok")
    elif head -n 5 "$tok" 2>/dev/null | grep -q 'cfn-selftest: not-a-hook retired'; then missing+=("hook-retired:$tok")
    fi
    if [ -n "${seen[$tok]:-}" ]; then unexpected+=("hook-duplicate:$tok"); fi
    seen[$tok]=1
    break
  done
done <<< "$hook_cmds"

# 4. rtk on PATH when its rewrite hook is wired
if grep -q 'rtk-rewrite.sh' "$SETTINGS" 2>/dev/null && ! command -v "${CFN_DRIFT_RTK_BIN:-rtk}" >/dev/null 2>&1; then
  missing+=("rtk-not-on-path")
fi

join() { local IFS=,; echo "$*"; }
echo "missing=[$(join "${missing[@]}")] unexpected=[$(join "${unexpected[@]}")]"
[ "${#missing[@]}" -eq 0 ]
