#!/usr/bin/env bash
# cfn-harness-audit drift check for one host (local, or --host ALIAS over ssh).
#   drift.sh [--repo DIR] [--host ALIAS] [--print-repo]
# Prints: missing=[...] unexpected=[...]
#   missing:    fetch-failed, checkout-behind-origin:N, claude-md-not-symlink (or wrong target),
#               hook-missing:PATH, hook-retired:PATH, rtk-not-on-path, no-repo
#   unexpected: hook-duplicate:EVENT[MATCHER]:PATH (the same command twice in one event+matcher;
#               the same hook wired in several events or matchers is normal)
# Repo: --repo, else the checkout this script lives in (physical path), else (piped over
# ssh, no script path) $HOME/Projects/claude-flow-novice-src or $HOME/projects/claude-flow-novice.
# Exit 0 clean, 1 any missing, 2 settings.json unreadable.
set -uo pipefail
REPO="" HOST="" PRINT=0
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO="$2"; shift 2 ;;
    --host) HOST="$2"; shift 2 ;;
    --print-repo) PRINT=1; shift ;;
    *) echo "usage: drift.sh [--repo DIR] [--host ALIAS] [--print-repo]" >&2; exit 2 ;;
  esac
done
SELF="${BASH_SOURCE[0]:-}"
if [ -n "$HOST" ]; then
  # Piped to the remote bash: the remote resolves its own repo (fallback paths).
  exec ssh "$HOST" bash -s -- ${REPO:+--repo "$REPO"} < "$SELF"
fi
if [ -z "$REPO" ] && [ -n "$SELF" ] && [ -f "$SELF" ]; then
  REPO="$(cd -P "$(dirname "$SELF")/../../.." 2>/dev/null && pwd -P)"
fi
if [ -z "$REPO" ]; then
  for c in "$HOME/Projects/claude-flow-novice-src" "$HOME/projects/claude-flow-novice"; do
    [ -d "$c" ] && { REPO="$c"; break; }
  done
fi
if [ -z "$REPO" ] || [ "$REPO" = / ]; then
  [ "$PRINT" = 1 ] && { echo "no-repo"; exit 1; }
  echo "missing=[no-repo] unexpected=[]"; exit 1
fi
[ "$PRINT" = 1 ] && { echo "$REPO"; exit 0; }
SETTINGS="$HOME/.claude/settings.json"
missing=() unexpected=()

jq -e . "$SETTINGS" >/dev/null 2>&1 || { echo "drift: settings unreadable: $SETTINGS" >&2; echo "missing=[settings-unreadable] unexpected=[]"; exit 2; }

# 1. checkout behind origin/main (a failed fetch is a finding, not silence)
TO=""; command -v timeout >/dev/null 2>&1 && TO="timeout 30"
if ! $TO git -C "$REPO" fetch -q origin 2>/dev/null; then missing+=("fetch-failed"); fi
behind=$(git -C "$REPO" rev-list --count HEAD..origin/main 2>/dev/null || echo 0)
[ "${behind:-0}" -gt 0 ] && missing+=("checkout-behind-origin:$behind")

# 2. CLAUDE.md is a symlink into the repo
cm="$HOME/.claude/CLAUDE.md"
if [ ! -L "$cm" ]; then missing+=("claude-md-not-symlink")
else
  tgt=$(readlink -f "$cm" 2>/dev/null); rrepo=$(readlink -f "$REPO" 2>/dev/null)
  case "$tgt" in "$rrepo"/*) ;; *) missing+=("claude-md-target-outside-repo:$tgt") ;; esac
fi

# first_path CMD: the script path in a hook command: the first absolute token that is not
# an interpreter or env wrapper.
first_path() {
  local tok
  for tok in $1; do
    tok="${tok//\$\{HOME\}/$HOME}"; tok="${tok//\$HOME/$HOME}"; tok="${tok/#\~/$HOME}"; tok="${tok//[\"\']/}"
    case "$tok" in /*) ;; *) continue ;; esac
    case "${tok##*/}" in env|bash|sh|zsh|dash|python|python3|node) continue ;; esac
    printf '%s' "$tok"; return 0
  done
  return 1
}

# 3. hook commands exist, are not retired stubs, and are not wired twice in one event+matcher.
# One line per hook: EVENT, MATCHER, COMMAND split on 0x1f (not tab: read would collapse an empty matcher).
declare -A seen=() checked=()
rows=$(jq -r '.hooks // {} | to_entries[] | .key as $e | .value[]? | (.matcher // "") as $m | .hooks[]? | select(.type == "command") | [$e, $m, .command] | join("\u001f")' "$SETTINGS" 2>/dev/null)
while IFS=$'\x1f' read -r ev mt cmd; do
  [ -n "$cmd" ] || continue
  p=$(first_path "$cmd") || continue
  if [ -z "${checked[$p]:-}" ]; then
    checked[$p]=1
    if [ ! -e "$p" ]; then missing+=("hook-missing:$p")
    elif head -n 5 "$p" 2>/dev/null | grep -q 'cfn-selftest: not-a-hook retired'; then missing+=("hook-retired:$p"); fi
  fi
  k="$ev|$mt|$cmd"
  if [ -n "${seen[$k]:-}" ]; then
    unexpected+=("hook-duplicate:$ev${mt:+[$mt]}:$p")
  fi
  seen[$k]=1
done <<< "$rows"

# 4. rtk reachable when its rewrite hook is wired (cron has a short PATH: check the install dirs too)
rtk_bin="${CFN_DRIFT_RTK_BIN:-rtk}"
if grep -q 'rtk-rewrite.sh' "$SETTINGS" 2>/dev/null \
   && ! command -v "$rtk_bin" >/dev/null 2>&1 && [ ! -x "$HOME/.cargo/bin/$rtk_bin" ] && [ ! -x "$HOME/.local/bin/$rtk_bin" ]; then
  missing+=("rtk-not-on-path")
fi

join() { local IFS=,; echo "$*"; }
echo "missing=[$(join "${missing[@]}")] unexpected=[$(join "${unexpected[@]}")]"
[ "${#missing[@]}" -eq 0 ]
