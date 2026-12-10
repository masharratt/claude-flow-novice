# shellcheck shell=bash
# sandbox-settings.sh: the one builder for the locked Claude Code --settings
# JSON that fences a worker session. Sourced by cfn-fleet
# (lib/spawn-remote.sh, host workers) and cfn-tmux-agents (lib/sandbox.sh,
# local claude workers). Functions and constants only; prints nothing when
# sourced.
#
# The lock (owner-approved for tmux workers 2026-11-16, fleet hosts earlier,
# planning/PLAN_fleet-host-sandbox.md):
#   sandbox.enabled true, failIfUnavailable true (a broken sandbox stops
#   claude instead of running unconfined), allowUnsandboxedCommands false (no
#   dangerouslyDisableSandbox escape, which bypassPermissions would otherwise
#   auto-approve), filesystem allowWrite/denyWrite from the caller, network
#   allowAllUnixSockets false (no docker.sock). permissions.deny carries the
#   caller's Edit(...) rules, which fence the Edit/Write tools as well and
#   still apply when the sandbox is off.

# Fix commands printed when a host cannot fence a worker (Ubuntu 24.04 blocks
# unprivileged user namespaces for bwrap unless an AppArmor profile allows it).
# shellcheck disable=SC2034  # read by the sourcing skills
CFN_SANDBOX_FIX_BWRAP="sudo apt install bubblewrap, then allow it user namespaces: printf 'abi <abi/4.0>,\\ninclude <tunables/global>\\nprofile bwrap /usr/bin/bwrap flags=(unconfined) {\\n  userns,\\n}\\n' | sudo tee /etc/apparmor.d/bwrap && sudo apparmor_parser -r /etc/apparmor.d/bwrap (check: bwrap --ro-bind / / true)"
# shellcheck disable=SC2034
CFN_SANDBOX_FIX_SOCAT="sudo apt install socat (Claude Code's Linux sandbox needs it for its network proxy)"

# cfn_sandbox_safe_path P: 0 when P is absolute and holds only letters,
# digits, . _ - /. Paths go into JSON strings and a single-quoted shell word
# unescaped, so a quote, backslash or space must never reach them.
cfn_sandbox_safe_path(){
  [[ "${1:-}" =~ ^/[A-Za-z0-9._/-]+$ ]]
}

# cfn_json_list ITEM... -> ["a","b"]. Items must be pre-validated (no
# quote, backslash or control character; the one exception is cfn-fleet's
# deliberate \u escapes in its /tmp/mdtwii-* rules, which are valid JSON).
cfn_json_list(){
  local out="" x
  for x in "$@"; do out+="${out:+,}\"$x\""; done
  printf '[%s]' "$out"
}

# cfn_sandbox_settings_json SANDBOX_ON --allow PATH... --deny-write PATH...
#   --rules RULE... -> the --settings JSON on stdout, one line.
# SANDBOX_ON 1 writes the locked sandbox block; anything else writes
# {"enabled":false} (an explicit opt-out) and keeps the deny rules. Items are
# embedded unescaped: the caller validates them (cfn_sandbox_safe_path).
cfn_sandbox_settings_json(){
  local on="$1" mode="" sandbox
  local -a allow=() dw=() rules=()
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --allow|--deny-write|--rules) mode="$1" ;;
      *) case "$mode" in
           --allow) allow+=("$1") ;;
           --deny-write) dw+=("$1") ;;
           --rules) rules+=("$1") ;;
           *) echo "cfn_sandbox_settings_json: item '$1' before --allow/--deny-write/--rules" >&2; return 1 ;;
         esac ;;
    esac
    shift
  done
  if [ "$on" = 1 ]; then
    sandbox=$(printf '{"enabled":true,"failIfUnavailable":true,"allowUnsandboxedCommands":false,"filesystem":{"allowWrite":%s,"denyWrite":%s},"network":{"allowAllUnixSockets":false}}' \
      "$(cfn_json_list ${allow[@]+"${allow[@]}"})" \
      "$(cfn_json_list ${dw[@]+"${dw[@]}"})")
  else
    sandbox='{"enabled":false}'
  fi
  printf '{"sandbox":%s,"permissions":{"deny":%s}}\n' "$sandbox" "$(cfn_json_list ${rules[@]+"${rules[@]}"})"
}

# Worker lane context diet (Phase 3, 2026-12-10): engines.env claude rows carry
# `--settings $HOME/.claude/cfn-config/worker-settings.json`. Claude Code keeps
# only the LAST --settings flag, so a second one would silently drop the lock
# above. Spawners therefore strip that pair from the args and fold the file into
# the locked JSON with cfn_sandbox_merge_worker; any other --settings is refused.

# cfn_worker_settings_path WORD -> the absolute file when WORD names the
# worker-settings file ($HOME/... or the expanded path) and it exists, else rc 1.
cfn_worker_settings_path(){
  local w="${1:-}" p
  p="${w/#\$HOME/$HOME}"
  [ "$p" = "$HOME/.claude/cfn-config/worker-settings.json" ] || return 1
  # tests point this at a worktree copy; a lane's environment never can
  [ "${CFN_TEST_MODE:-}" = 1 ] && p="${CFN_WORKER_SETTINGS_FILE:-$p}"
  [ -f "$p" ] || return 1
  cfn_sandbox_safe_path "$p" || return 1
  printf '%s\n' "$p"
}

# cfn_sandbox_merge_worker JSON FILE -> JSON with FILE's keys folded in (one
# line, no single quote). permissions.deny lists concatenate; the lock's own
# keys win on any clash. rc 1 on bad JSON.
cfn_sandbox_merge_worker(){
  python3 - "$1" "$2" <<'PY' || return 1
import json, sys
base, extra = json.loads(sys.argv[1]), json.load(open(sys.argv[2]))
# Whitelist only: the file lives in the repo, so anything else (hooks, env,
# apiKeyHelper) would let one lane plant behaviour for every later lane.
for k in ("disableClaudeAiConnectors", "skillOverrides"):
    if k in extra and k not in base:
        base[k] = extra[k]
deny = (extra.get("permissions") or {}).get("deny", [])
if deny:
    base.setdefault("permissions", {})["deny"] = base.get("permissions", {}).get("deny", []) + deny
out = json.dumps(base, separators=(",", ":"))
if "'" in out: sys.exit(1)
print(out)
PY
}

# cfn_worker_args_norm ARGS_STRING -> the string with the worker-settings words
# removed (--settings $HOME/.claude/cfn-config/worker-settings.json and, from the
# first rollout, --strict-mcp-config / --disable-slash-commands) when the row
# runs claude directly. cfn-fleet compares a run dir's engines.env copy with the
# shared registry through this, so copies made before the rollout still spawn.
# Rows that merely start with another word (glm via zai-fence) are untouched.
cfn_worker_args_norm(){
  local -a w=() o=()
  local i=0 n
  read -r -a w <<< "${1:-}"
  case "${w[0]:-}" in --model) ;; *) printf '%s\n' "${1:-}"; return 0 ;; esac
  n=${#w[@]}
  while [ "$i" -lt "$n" ]; do
    case "${w[$i]}" in
      --settings) if [ "${w[$((i+1))]:-}" = '$HOME/.claude/cfn-config/worker-settings.json' ]; then i=$((i+2)); continue; fi ;;
      --strict-mcp-config|--disable-slash-commands) i=$((i+1)); continue ;;
    esac
    o+=("${w[$i]}"); i=$((i+1))
  done
  printf '%s\n' "${o[*]-}"
}

# cfn_worker_args_split ARGS... -> sets CFN_WORKER_ARGS (array, worker pair
# removed) and CFN_WORKER_FILE (path or empty).
cfn_worker_args_split(){
  CFN_WORKER_ARGS=() CFN_WORKER_FILE=""
  local a prev=""
  for a in "$@"; do
    if [ "$prev" = "--settings" ]; then
      prev=""
      if CFN_WORKER_FILE=$(cfn_worker_settings_path "$a"); then unset 'CFN_WORKER_ARGS[${#CFN_WORKER_ARGS[@]}-1]'; continue; fi
      CFN_WORKER_FILE=""
    fi
    CFN_WORKER_ARGS+=("$a"); prev="$a"
  done
  return 0
}

# cfn_sandbox_local_probe -> rc 0 when THIS machine can build Claude Code's
# Bash sandbox, else rc 1 with CFN_SANDBOX_WHY / CFN_SANDBOX_FIX set (caller
# scope, "; "-joined). Linux: bwrap must create a namespace and socat must
# exist (the same checks cfn-fleet's host preflight runs over ssh). macOS:
# sandbox-exec must exist. Both tools resolve through PATH, so tests stub them.
cfn_sandbox_local_probe(){
  CFN_SANDBOX_WHY="" CFN_SANDBOX_FIX=""
  case "$(uname -s)" in
    Linux)
      bwrap --ro-bind / / true >/dev/null 2>&1 \
        || { CFN_SANDBOX_WHY+="bwrap cannot create a sandbox; "; CFN_SANDBOX_FIX+="$CFN_SANDBOX_FIX_BWRAP; "; }
      command -v socat >/dev/null 2>&1 \
        || { CFN_SANDBOX_WHY+="socat is missing; "; CFN_SANDBOX_FIX+="$CFN_SANDBOX_FIX_SOCAT; "; }
      ;;
    Darwin)
      command -v sandbox-exec >/dev/null 2>&1 \
        || { CFN_SANDBOX_WHY+="sandbox-exec is missing; "; CFN_SANDBOX_FIX+="restore /usr/bin/sandbox-exec (part of macOS); "; }
      ;;
    *)
      CFN_SANDBOX_WHY+="Claude Code has no Bash sandbox on $(uname -s); "
      CFN_SANDBOX_FIX+="run workers on Linux or macOS; "
      ;;
  esac
  CFN_SANDBOX_WHY="${CFN_SANDBOX_WHY%; }" CFN_SANDBOX_FIX="${CFN_SANDBOX_FIX%; }"
  [ -z "$CFN_SANDBOX_WHY" ]
}
