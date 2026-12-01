#!/usr/bin/env bash
# CFN Status Line: provider | ctx% | git | diff stats | duration | worktree | session name
#
# Runs on every refresh, so it keeps child processes to a minimum (anthropics/claude-code#34092;
# desktop crashes 2026-11-29 23:11 and 2026-11-30 06:36 hit the Linux task limit with a 1 GB
# transcript open). One jq parses the whole input, one git call reads branch/dirty/ahead, files
# are read with bash builtins, and the session name lookup (registry grep + mailbox whoami) is
# cached per session for CFN_STATUSLINE_CACHE_TTL seconds (default 300, 0 = no cache).

input=$(cat)

# --- One parse of the input (unit separator keeps empty fields in place) ---
US=$'\x1f'
IFS="$US" read -r model_id ctx_size ctx_pct cwd lines_added lines_removed duration_ms project_dir session_id < <(
  printf '%s' "$input" | jq -r --arg us "$US" '[
      .model.id, .context_window.context_window_size, .context_window.used_percentage,
      .cwd, .cost.total_lines_added, .cost.total_lines_removed, .cost.total_duration_ms,
      .workspace.project_dir, .session_id
    ] | map(if . == null then "" else tostring end) | join($us)' 2>/dev/null
)

# --- Provider + model detection ---
case "$model_id" in
  claude-*) provider="Anthropic" ;;
  "")       provider="" ;;
  *)        provider="ZAI" ;;
esac

# Short model name: claude-opus-4-6 -> Opus4.6, glm-5.1 -> glm-5.1
model_short=""
if [ -n "$model_id" ]; then
  case "$model_id" in
    claude-opus-*)    model_short="Opus${model_id##claude-opus-}" ;;
    claude-sonnet-*)  model_short="Sonnet${model_id##claude-sonnet-}" ;;
    claude-haiku-*)   model_short="Haiku${model_id##claude-haiku-}" ;;
    *)                model_short="$model_id" ;;
  esac
  # Normalize dashes in version: 4-6 -> 4.6
  while [[ $model_short =~ ([0-9])-([0-9]) ]]; do
    model_short=${model_short/"${BASH_REMATCH[0]}"/"${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"}
  done
fi

# Append 1M if context window is >= 1,000,000
if [ -n "$ctx_size" ] && [ "$ctx_size" -ge 1000000 ] 2>/dev/null; then
  model_short="${model_short}[1M]"
fi

# --- Context window with color thresholds ---
ctx_part=""
if [ -n "$ctx_pct" ]; then
  if [ "$ctx_pct" -gt 85 ] 2>/dev/null; then
    ctx_part="\033[31mctx:${ctx_pct}%\033[0m"
  elif [ "$ctx_pct" -gt 50 ] 2>/dev/null; then
    ctx_part="\033[33mctx:${ctx_pct}%\033[0m"
  else
    ctx_part="\033[32mctx:${ctx_pct}%\033[0m"
  fi
fi

# --- Git branch + dirty + ahead, one call ---
git_part=""
if [ -n "$cwd" ]; then
  branch="" oid="" ahead="" dirty=""
  while IFS= read -r gl; do
    case "$gl" in
      "# branch.head "*) branch=${gl#"# branch.head "} ;;
      "# branch.oid "*)  oid=${gl#"# branch.oid "} ;;
      "# branch.ab +"*)  ahead=${gl#"# branch.ab +"}; ahead=${ahead%% *} ;;
      "#"*) ;;
      ?*) dirty="*" ;;
    esac
  done < <(git -C "$cwd" --no-optional-locks status --porcelain=v2 --branch 2>/dev/null)
  [ "$branch" = "(detached)" ] && branch=${oid:0:7}
  if [ -n "$branch" ]; then
    ahead_part=""
    if [ -n "$ahead" ] && [ "$ahead" -gt 0 ] 2>/dev/null; then
      ahead_part=" ↑${ahead}"
    fi
    git_part="${branch}${dirty}${ahead_part}"
  fi
fi

# --- Diff stats (lines added/removed this session) ---
diff_part=""
if [ -n "$lines_added" ] || [ -n "$lines_removed" ]; then
  diff_part="+${lines_added:-0}/-${lines_removed:-0}"
fi

# --- Session duration ---
dur_part=""
if [ -n "$duration_ms" ] && [ "$duration_ms" -gt 0 ] 2>/dev/null; then
  total_sec=$((duration_ms / 1000))
  if [ "$total_sec" -ge 3600 ]; then
    dur_part="$((total_sec / 3600))h$((total_sec % 3600 / 60))m"
  elif [ "$total_sec" -ge 60 ]; then
    dur_part="$((total_sec / 60))m"
  else
    dur_part="${total_sec}s"
  fi
fi

# --- Worktree indicator ---
wt_part=""
wt_name=${cwd%/}; wt_name=${wt_name##*/}   # basename without a fork
if [ -n "$cwd" ] && [ -n "$project_dir" ] && [ "$cwd" != "$project_dir" ]; then
  wt_part="wt:${wt_name}"
elif [ -n "$cwd" ] && [ -f "$cwd/.git" ]; then
  # .git is a file (not dir) in worktrees
  wt_part="wt:${wt_name}"
fi

# --- Current task (optional) ---
# Source precedence: session-keyed > project banner > global.
#   session: $cwd/.claude/tasks/<session_id>.txt  (per Claude session; parallel
#            sessions in the same cwd each get their own, no clobber)
#   project: $cwd/.claude/current-task.txt        (project-wide banner, fallback)
#   global : $HOME/.claude/current-task.txt        (all projects, fallback)
# Set with: cfn-task "text"  (writes the session file via CLAUDE_CODE_SESSION_ID)
first_line() { local l=""; { IFS= read -r l < "$1"; } 2>/dev/null; l=${l%$'\r'}; printf '%s' "$l"; }
task=""
if [ -n "$session_id" ] && [ -n "$cwd" ]; then
  task=$(first_line "$cwd/.claude/tasks/$session_id.txt")
fi
[ -z "$task" ] && task=$(first_line "$cwd/.claude/current-task.txt")
[ -z "$task" ] && task=$(first_line "$HOME/.claude/current-task.txt")
task_part=""
if [ -n "$task" ]; then
  # Truncate to 50 chars so the rest of the line still fits
  if [ ${#task} -gt 50 ]; then
    task="${task:0:49}…"
  fi
  task_part="\033[36m» ${task}\033[0m"
fi

# --- Session name (the address for cross-session SendMessage) ---
# The name is what other sessions address messages by; it lives in the
# session registry (~/.claude/sessions/<pid>.json) keyed by sessionId. The
# 8-char UUID prefix shown here before was never a valid address. 6-char
# refs are minted fresh at listing time and stored nowhere, so they cannot
# be displayed. CFN_SESSIONS_DIR overrides the registry dir for tests.
resolve_name() {
  local sessions_dir="${CFN_SESSIONS_DIR:-$HOME/.claude/sessions}" reg_file sname="" mb_name
  reg_file=$(grep -l "\"sessionId\":\"$session_id\"" "$sessions_dir"/*.json 2>/dev/null | head -1)
  [ -n "$reg_file" ] && sname=$(jq -r '.name // empty' "$reg_file" 2>/dev/null)
  # With a mailbox config, show the session's mailbox address (local resolver, no network) so the
  # name on the bar is the one other sessions message. Same as the registry name: shown once.
  local mb_cfg="${MAILBOX_CONFIG:-$HOME/.config/cfn-mailbox/env}"
  local mb_sh="${CFN_MAILBOX_SH:-$HOME/.claude/skills/cfn-mailbox/mailbox.sh}"
  if [ -r "$mb_cfg" ] && [ -f "$mb_sh" ]; then
    mb_name=$(bash "$mb_sh" whoami --sid "$session_id" --cwd "$cwd" 2>/dev/null </dev/null | head -n 1 | tr -d '\r\n')
    [ -n "$mb_name" ] && sname="$mb_name"
  fi
  printf '%s' "$sname"
}

sid_part=""
if [ -n "$session_id" ]; then
  ttl="${CFN_STATUSLINE_CACHE_TTL:-300}"
  cache_dir="${CFN_STATUSLINE_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/cfn-statusline}"
  cache_file="$cache_dir/${session_id//\//_}.name"
  printf -v now '%(%s)T' -1
  sname="" hit=0
  if [ "$ttl" -gt 0 ] 2>/dev/null; then
    c_at="" c_name=""
    { IFS=$'\t' read -r c_at c_name < "$cache_file"; } 2>/dev/null
    if [[ $c_at =~ ^[0-9]+$ ]] && [ $((now - c_at)) -lt "$ttl" ]; then
      sname=$c_name hit=1
    fi
  fi
  if [ "$hit" = 0 ]; then
    sname=$(resolve_name)
    if [ "$ttl" -gt 0 ] 2>/dev/null; then
      [ -d "$cache_dir" ] || mkdir -p "$cache_dir" 2>/dev/null
      printf '%s\t%s\n' "$now" "$sname" > "$cache_file" 2>/dev/null
    fi
  fi
  if [ -n "$sname" ]; then
    sid_part="\033[2m$sname\033[0m"
  else
    sid_part="\033[2m${session_id:0:8}\033[0m"
  fi
fi

# --- Assemble ---
# Line 1: current task (the work).
# Line 2: provider, model, branch, diff/dur/wt, context %, session id (the environment).
line1="$task_part"

line2="$ctx_part"
[ -n "$provider" ] && line2="${line2:+$line2  }${provider}"
[ -n "$model_short" ] && line2="${line2:+$line2 }${model_short}"
[ -n "$git_part" ] && line2="${line2:+$line2  }${git_part}"
[ -n "$diff_part" ] && line2="${line2:+$line2  }${diff_part}"
[ -n "$dur_part" ] && line2="${line2:+$line2  }${dur_part}"
[ -n "$wt_part" ] && line2="${line2:+$line2  }${wt_part}"
[ -n "$sid_part" ] && line2="${line2:+$line2  }${sid_part}"

parts="$line1"
[ -n "$line2" ] && parts="${parts:+$parts\n}${line2}"

printf "%b" "$parts"
