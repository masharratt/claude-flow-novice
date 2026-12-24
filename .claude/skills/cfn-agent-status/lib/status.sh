# shellcheck shell=bash
# cfn-agent-status core: one status file per agent session, an append-only event
# log, and one deduped mail to the session owner on waiting/done/stuck/ended.
# Sourced by the hooks (hooks/*.sh) and the reader CLI (cli/cfn-agent-status).
# Every function returns 0 on its own failures: a status hook must never break
# or slow the agent it reports on (budget 2 s; mail and cfn-tasks evidence run
# in the background).
#
# Test hooks (not config): CFN_AGENT_STATUS_DIR (status dir), CFN_AGENT_STATUS_NOW
# (epoch clock), CFN_AGENT_STATUS_MAILBOX (mailbox.sh), CFN_AGENT_STATUS_TASKS
# (cfn-tasks cli), CFN_AGENT_STATUS_MAIL_OWNER (mailbox owner for bare owner
# names), CFN_AGENT_STATUS_SYNC=1 (mail in the foreground), CFN_AGENT_STATUS_POLICY
# (policy file), CFN_AGENT_STATUS_EVENTS_MAX_BYTES (rotation size).

AS_STATES="working waiting done stuck ended"
AS_DETAIL_MAX=300
AS_MAILED_KEEP=50         # dedupe keys remembered per session
AS_SWEEP_FRESH_SECS=900   # notices are held only while the check sweep ran this recently
AS_D_HANDOFF="handoff file written"
AS_D_NO_QUESTION="turn ended, no question"

# --- policy ------------------------------------------------------------------
# Defaults, then KEY=VALUE lines from the policy file (parsed, never sourced).
# shellcheck disable=SC2034  # policy globals are read by the hooks and the CLI that source this file
as_policy_load() {
  AS_DONE_RE='^[[:space:]*#>_-]*(READY|HANDOFF|DONE|PASS|FAIL)([^A-Za-z0-9]|$)|^[[:space:]*#>_-]*(Verdict|VERDICT)[[:space:]*:]*(PASS|FAIL)'
  AS_HANDOFF_RE='(^|/)[^/]*[Hh][Aa][Nn][Dd][Oo][Ff][Ff][^/]*$'
  AS_ERROR_RE='^[[:space:]]*(API Error|Error: (API|usage|rate)|Claude AI usage limit|usage limit reached|Request was aborted|Content filter|content_filter|overloaded_error)'
  AS_STUCK_AFTER_MIN=30
  AS_NUDGE_AFTER_MIN=30
  AS_FLAP_SECS=60
  AS_HOLD_MIN=10            # soft notices wait this long for the lane to resume; 0 = mail at once
  AS_FALLBACK_OWNER=""
  AS_EVENTS_MAX_BYTES=5242880
  AS_EVENTS_MAX_DAYS=7
  local f="${CFN_AGENT_STATUS_POLICY:-${XDG_CONFIG_HOME:-$HOME/.config}/cfn-agent-status/policy.env}" line k v
  if [ -r "$f" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in ''|'#'*) continue ;; esac
      k="${line%%=*}"; v="${line#*=}"
      case "$k" in
        DONE_RE) AS_DONE_RE="$v" ;;
        HANDOFF_RE) AS_HANDOFF_RE="$v" ;;
        ERROR_RE) AS_ERROR_RE="$v" ;;
        NUDGE_AFTER_MIN) [[ "$v" =~ ^[0-9]+$ ]] && AS_NUDGE_AFTER_MIN="$v" ;;
        STUCK_AFTER_MIN) [[ "$v" =~ ^[0-9]+$ ]] && AS_STUCK_AFTER_MIN="$v" ;;
        FLAP_SECS) [[ "$v" =~ ^[0-9]+$ ]] && AS_FLAP_SECS="$v" ;;
        HOLD_MIN) [[ "$v" =~ ^[0-9]+$ ]] && AS_HOLD_MIN="$v" ;;
        FALLBACK_OWNER) AS_FALLBACK_OWNER="$v" ;;
        EVENTS_MAX_BYTES) [[ "$v" =~ ^[0-9]+$ ]] && AS_EVENTS_MAX_BYTES="$v" ;;
        EVENTS_MAX_DAYS) [[ "$v" =~ ^[0-9]+$ ]] && AS_EVENTS_MAX_DAYS="$v" ;;
      esac
    done < "$f"
  fi
  [[ "${CFN_AGENT_STATUS_EVENTS_MAX_BYTES:-}" =~ ^[0-9]+$ ]] && AS_EVENTS_MAX_BYTES="$CFN_AGENT_STATUS_EVENTS_MAX_BYTES"
  return 0
}

as_init() {
  AS_DIR="${CFN_AGENT_STATUS_DIR:-$HOME/.cache/cfn-agent-status}"
  as_policy_load
  command -v jq >/dev/null 2>&1 || return 1
  (umask 077; mkdir -p "$AS_DIR") 2>/dev/null || return 1
  return 0
}

as_now() {
  if [[ "${CFN_AGENT_STATUS_NOW:-}" =~ ^[0-9]+$ ]]; then printf '%s' "$CFN_AGENT_STATUS_NOW"; else date +%s; fi
}

# as_gate: only lanes report (an owner was recorded, or the session is a worker).
as_gate() { [ -n "${CFN_LANE_OWNER:-}" ] || [ "${CFN_ROLE:-}" = worker ]; }

as_valid_name() { [[ "$1" =~ ^[a-z0-9-]{1,64}$ ]]; }

# as_session_name ENGINE ID: MAILBOX_SESSION, else CFN_AGENT_SESSION, else <engine>-<id[0:8]>.
as_session_name() {
  local n="${MAILBOX_SESSION:-${CFN_AGENT_SESSION:-}}" id
  if [ -n "$n" ] && as_valid_name "$n"; then printf '%s' "$n"; return 0; fi
  id=$(printf '%s' "$2" | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9-' | cut -c1-8)
  printf '%s-%s' "$1" "${id:-unknown}"
}

# as_project CWD: the main checkout's folder name (worktrees resolve to it), [a-z0-9-].
as_project() {
  local cwd="$1" common top
  common=$(git -C "$cwd" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || common=""
  if [ -n "$common" ]; then
    case "$common" in */.git) top="${common%/.git}" ;; *) top=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) ;; esac
  fi
  [ -n "${top:-}" ] || top="$cwd"
  basename "$top" | tr 'A-Z' 'a-z' | sed 's/[^a-z0-9-]/-/g' | cut -c1-48
}

# as_owner CWD: sets AS_OWNER and AS_OWNER_SOURCE (env|fallback).
as_owner() {
  if [ -n "${CFN_LANE_OWNER:-}" ]; then AS_OWNER="$CFN_LANE_OWNER"; AS_OWNER_SOURCE='env'; return 0; fi
  AS_OWNER_SOURCE=fallback
  if [ -n "$AS_FALLBACK_OWNER" ]; then AS_OWNER="$AS_FALLBACK_OWNER"; return 0; fi
  AS_OWNER="$(as_project "${1:-$PWD}")-master"
}

# as_mail_owner: the mailbox owner (for bare names): test env, else the mailbox config.
as_mail_owner() {
  if [ -n "${CFN_AGENT_STATUS_MAIL_OWNER:-}" ]; then printf '%s' "$CFN_AGENT_STATUS_MAIL_OWNER"; return 0; fi
  local cfg="${MAILBOX_CONFIG:-$HOME/.config/cfn-mailbox/env}"
  [ -r "$cfg" ] || return 0
  sed -n 's/^MAILBOX_OWNER=//p' "$cfg" | head -n 1 | tr -d '"'"'"' \r'
}

# as_mail_addr OWNER: a full address as is; a bare session name -> <mail owner>/s/<name>.
as_mail_addr() {
  case "$1" in
    */*) printf '%s' "$1" ;;
    *) local mo; mo=$(as_mail_owner); [ -n "$mo" ] && as_valid_name "$1" && printf '%s/s/%s' "$mo" "$1" ;;
  esac
  return 0
}

# as_self_addr ADDR SESSION: the lane's owner is the lane itself (spawned with its own name as
# owner). Such mail only woke the lane ("lane X has waited 34 min: answer it"), ~770 a day.
as_self_addr() { [ "$1" = "$(as_mail_addr "$2")" ]; }

as_host() { uname -n 2>/dev/null | cut -d. -f1; }

# as_detail TEXT: one line, at most AS_DETAIL_MAX characters.
as_detail() {
  local d
  d=$(printf '%s' "$1" | tr '\r\n\t' '   ' | sed 's/  */ /g; s/^ //; s/ $//')
  printf '%s' "${d:0:$AS_DETAIL_MAX}"
}

# --- classify the last message of a turn ---------------------------------------
# as_classify TEXT HANDOFF(0|1): sets AS_C_STATE and AS_C_DETAIL.
# shellcheck disable=SC2034  # AS_C_* are the return values
as_classify() {
  local msg="$1" handoff="${2:-0}" first line q=""
  first=$(printf '%s\n' "$msg" | sed -n '/[^[:space:]]/{p;q;}')
  if [ -n "$first" ] && printf '%s\n' "$first" | grep -Eq -- "$AS_ERROR_RE"; then
    AS_C_STATE=stuck; AS_C_DETAIL="$first"; return 0
  fi
  line=$(printf '%s\n' "$msg" | grep -E -- "$AS_DONE_RE" | tail -n 1)
  if [ -n "$line" ]; then AS_C_STATE='done'; AS_C_DETAIL="$line"; return 0; fi
  if [ "$handoff" = 1 ]; then AS_C_STATE='done'; AS_C_DETAIL="$AS_D_HANDOFF"; return 0; fi
  q=$(printf '%s\n' "$msg" | sed '/^[[:space:]]*$/d' | tail -n 3 | grep -E '\?[[:space:]*_)"]*$' | tail -n 1)
  if [ -n "$q" ]; then AS_C_STATE=waiting; AS_C_DETAIL="$q"; return 0; fi
  AS_C_STATE=waiting; AS_C_DETAIL="$AS_D_NO_QUESTION"
}

# --- status file ----------------------------------------------------------------
as_file() { printf '%s/%s.json' "$AS_DIR" "$1"; }
as_field() { jq -r "$2 // empty" "$(as_file "$1")" 2>/dev/null; }

# Per-session lock: mkdir is atomic everywhere (no flock on macOS). A lock older
# than a hook's budget is a crashed holder and is taken over.
as_lock() {
  local l="$AS_DIR/.lock-$1" i=0
  while ! mkdir "$l" 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -ge 40 ]; then rmdir "$l" 2>/dev/null; mkdir "$l" 2>/dev/null; break; fi
    sleep 0.05
  done
  AS_LOCKED="$l"
}
as_unlock() { [ -z "${AS_LOCKED:-}" ] || rmdir "$AS_LOCKED" 2>/dev/null; AS_LOCKED=""; }

# as_rotate_events: one rotated generation (events.jsonl.1), rolled at the size
# cap or when the current file is older than EVENTS_MAX_DAYS (first line's epoch).
as_rotate_events() {
  local ev="$AS_DIR/events.jsonl" size first now
  [ -f "$ev" ] || return 0
  size=$(wc -c < "$ev" | tr -d ' ')
  if [ "${size:-0}" -le "$AS_EVENTS_MAX_BYTES" ]; then
    first=$(head -n 1 "$ev" | jq -r '.epoch // empty' 2>/dev/null)
    now=$(as_now)
    [[ "$first" =~ ^[0-9]+$ ]] && [ $((now - first)) -gt $((AS_EVENTS_MAX_DAYS * 86400)) ] || return 0
  fi
  mv -f "$ev" "$ev.1" 2>/dev/null
  return 0
}

# as_bg CMD...: run detached from the hook's stdout/stderr (sync in tests).
as_bg() {
  if [ "${CFN_AGENT_STATUS_SYNC:-0}" = 1 ]; then "$@" </dev/null >/dev/null 2>&1
  else ( "$@" </dev/null >/dev/null 2>&1 & ) ; fi
  return 0
}

as_mailbox_bin() { printf '%s' "${CFN_AGENT_STATUS_MAILBOX:-$HOME/.claude/skills/cfn-mailbox/mailbox.sh}"; }
as_tasks_bin() { printf '%s' "${CFN_AGENT_STATUS_TASKS:-$HOME/.claude/skills/cfn-tasks/cli/cfn-tasks}"; }

# as_answer_cmd SESSION SOCKET PANE: one ready-to-run command to answer the lane.
as_answer_cmd() {
  local s="$1" sock="$2" pane="$3" mo
  if [ -n "$pane" ]; then
    printf "tmux -S %s send-keys -t %s -l '<your answer>' && tmux -S %s send-keys -t %s Enter" "$sock" "$pane" "$sock" "$pane"
  else
    mo=$(as_mail_owner)
    printf "bash \$HOME/.claude/skills/cfn-mailbox/mailbox.sh send %s/s/%s '<your answer>'" "${mo:-<owner>}" "$s"
  fi
}

as_send_mail() { # SESSION ADDR KIND BODY
  local mb; mb=$(as_mailbox_bin)
  [ -f "$mb" ] || return 0
  MAILBOX_SESSION="$1" bash "$mb" send "$2" --kind "$3" "$4"
}

as_mail_kind() { case "$1" in waiting|stuck) printf ask ;; *) printf fyi ;; esac; }
as_mail_body() { # SESSION ENGINE STATE DETAIL CWD TASK SOCKET PANE
  printf 'agent %s is %s\nsession: %s\nengine: %s\nstate: %s\ndetail: %s\ncwd: %s\ntask: %s\nanswer: %s' \
    "$1" "$3" "$1" "$2" "$3" "$4" "$5" "${6:-none}" "$(as_answer_cmd "$1" "$7" "$8")"
}

# as_holds DETAIL NOW: this notice says only that a turn ended, and about half of those lanes work
# on by themselves within minutes, so it waits for the sweep (as_release_held). Only while the sweep
# is really running on this host: without it a held notice would never be sent.
as_holds() {
  local last=""
  case "$1" in "$AS_D_HANDOFF"|"$AS_D_NO_QUESTION") ;; *) return 1 ;; esac
  [ "$AS_HOLD_MIN" -gt 0 ] || return 1
  { read -r last < "$AS_DIR/.last-check"; } 2>/dev/null
  [[ "$last" =~ ^[0-9]+$ ]] && [ $(($2 - last)) -lt "$AS_SWEEP_FRESH_SECS" ]
}

as_event() { # NOW SESSION ENGINE FROM STATE DETAIL OWNER MAIL SEQ
  as_rotate_events
  jq -nc --argjson now "$1" --arg session "$2" --arg engine "$3" --arg from "$4" \
    --arg state "$5" --arg detail "$6" --arg owner "$7" --arg mail "$8" --argjson seq "$9" \
    '{ts:($now|todate), epoch:$now, session:$session, engine:$engine, from:$from, state:$state,
      detail:$detail, owner:$owner, seq:$seq, mail:$mail}' >> "$AS_DIR/events.jsonl" 2>/dev/null
}

# as_transition ENGINE SESSION STATE DETAIL CWD [SESSION_ID]
# Flags (globals, reset after): AS_SET_HANDOFF=1 marks a handoff file written this
# turn; AS_CLEAR_HANDOFF=1 starts a new turn.
as_transition() {
  local engine="$1" session="$2" state="$3" detail cwd="${5:-$PWD}"
  local nseq=-1 held=null f now old="" old_state="" old_detail="" seq=0 since last_mail=0 mailed='[]' handoff=false
  local old_upd changed=0 mail="none" key addr kind body tsock="" tpane="" task="${CFN_TASK_ID:-}"
  detail=$(as_detail "$4")
  case " $AS_STATES " in *" $state "*) ;; *) return 0 ;; esac
  as_valid_name "$session" || return 0
  f=$(as_file "$session"); now=$(as_now)
  as_owner "$cwd"
  if [ -n "${TMUX:-}" ] && [ -n "${TMUX_PANE:-}" ]; then tsock="${TMUX%%,*}"; tpane="$TMUX_PANE"; fi
  as_lock "$session"
  if [ -f "$f" ]; then
    old=$(cat "$f" 2>/dev/null)
    old_state=$(jq -r '.state // ""' <<<"$old" 2>/dev/null)
    # Late detached "working" write (AS_EVENT_EPOCH = hook start): a newer record in
    # another state (Stop's done/waiting/stuck) wins.
    if [ "$state" = working ] && [[ "${AS_EVENT_EPOCH:-}" =~ ^[0-9]+$ ]] && [ "$old_state" != working ]; then
      old_upd=$(jq -r '.updated_epoch // 0' <<<"$old" 2>/dev/null)
      if [[ "$old_upd" =~ ^[0-9]+$ ]] && [ "$old_upd" -ge "$AS_EVENT_EPOCH" ]; then
        as_unlock; AS_SET_HANDOFF=0 AS_CLEAR_HANDOFF=0
        return 0
      fi
    fi
    old_detail=$(jq -r '.detail // ""' <<<"$old" 2>/dev/null)
    seq=$(jq -r '.seq // 0' <<<"$old" 2>/dev/null)
    nseq=$(jq -r '.nudged_seq // "null"' <<<"$old" 2>/dev/null)
    since=$(jq -r '.since_epoch // 0' <<<"$old" 2>/dev/null)
    last_mail=$(jq -r '.last_mail_epoch // 0' <<<"$old" 2>/dev/null)
    mailed=$(jq -c '.mailed // []' <<<"$old" 2>/dev/null)
    handoff=$(jq -r '.turn_handoff // false' <<<"$old" 2>/dev/null)
    held=$(jq -r '.held_seq // "null"' <<<"$old" 2>/dev/null)
    # A record from a pane that respawned under the same name keeps its owner
    # and tmux only when this process has none to give.
    [ -n "$tpane" ] || { tsock=$(jq -r '.tmux.socket // ""' <<<"$old"); tpane=$(jq -r '.tmux.pane // ""' <<<"$old"); }
    [ -n "$task" ] || task=$(jq -r '.task_id // ""' <<<"$old")
  fi
  [[ "$seq" =~ ^[0-9]+$ ]] || seq=0
  [[ "$last_mail" =~ ^[0-9]+$ ]] || last_mail=0
  [ "${AS_CLEAR_HANDOFF:-0}" = 1 ] && handoff=false
  [ "${AS_SET_HANDOFF:-0}" = 1 ] && handoff=true
  case "$state" in done|stuck|ended) handoff=false ;; esac
  if [ "$state" != "$old_state" ] || [ "$detail" != "$old_detail" ]; then changed=1; fi
  if [ "$state" != "$old_state" ]; then seq=$((seq + 1)); since="$now"; nseq=-1; fi
  [ "$changed" = 0 ] && [[ "$held" =~ ^[0-9]+$ ]] || held=null   # any change drops a held notice
  [[ "$nseq" =~ ^-?[0-9]+$ ]] || nseq=null
  [[ "${since:-}" =~ ^[0-9]+$ ]] && [ "$since" -gt 0 ] || since="$now"

  if [ "$changed" = 1 ]; then
    case "$state" in
      waiting|done|stuck|ended)
        key=$(printf '%s|%s|%s' "$session" "$state" "$detail" | cksum | cut -d' ' -f1)
        addr=$(as_mail_addr "$AS_OWNER")
        if jq -e --arg k "$key" 'index($k) != null' <<<"$mailed" >/dev/null 2>&1; then mail=dup
        elif [ -z "$addr" ]; then mail=no-address
        elif as_self_addr "$addr" "$session"; then mail=self
        elif as_holds "$detail" "$now"; then mail=held; held="$seq"
        elif [ $((now - last_mail)) -lt "$AS_FLAP_SECS" ]; then mail=suppressed-flap
        else
          mail=sent; last_mail="$now"
          mailed=$(jq -c --arg k "$key" --argjson n "$AS_MAILED_KEEP" '(. + [$k]) | .[-$n:]' <<<"$mailed")
          kind=$(as_mail_kind "$state")
          body=$(as_mail_body "$session" "$engine" "$state" "$detail" "$cwd" "$task" "$tsock" "$tpane")
        fi ;;
    esac
  fi

  local tmp="$f.tmp.$$"
  if jq -n --argjson v 1 --arg session "$session" --arg engine "$engine" --arg owner "$AS_OWNER" \
      --arg osrc "$AS_OWNER_SOURCE" --arg state "$state" --arg detail "$detail" \
      --argjson since "$since" --argjson now "$now" --arg host "$(as_host)" --arg cwd "$cwd" \
      --arg tsock "$tsock" --arg tpane "$tpane" --arg task "$task" --argjson seq "$seq" \
      --argjson lm "$last_mail" --argjson mailed "${mailed:-[]}" --argjson ho "$handoff" --argjson nseq "$nseq" --argjson held "$held" \
      '{v:$v, session:$session, engine:$engine, owner:$owner, owner_source:$osrc, state:$state,
        detail:$detail, since:($since|todate), updated:($now|todate), host:$host, cwd:$cwd,
        tmux:(if $tpane == "" then null else {socket:$tsock, pane:$tpane} end),
        task_id:(if $task == "" then null else $task end), seq:$seq,
        since_epoch:$since, updated_epoch:$now, last_mail_epoch:$lm, mailed:$mailed, turn_handoff:$ho, nudged_seq:$nseq, held_seq:$held}' \
      > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$f"
  else
    rm -f "$tmp"
  fi

  if [ "$changed" = 1 ]; then
    as_event "$now" "$session" "$engine" "$old_state" "$state" "$detail" "$AS_OWNER" "$mail" "$seq"
  fi
  as_unlock
  AS_SET_HANDOFF=0 AS_CLEAR_HANDOFF=0

  [ "$mail" = sent ] && as_bg as_send_mail "$session" "$addr" "$kind" "$body"
  if [ "$state" != "$old_state" ] && [ -n "$task" ]; then
    local tb; tb=$(as_tasks_bin)
    [ -f "$tb" ] && as_bg bash "$tb" evidence "$task" "agent_state=$state"
  fi
  return 0
}

# as_release_held FILE SESSION NOW: mail a held notice (as_holds) once the lane has been idle for
# HOLD_MIN. Returns 0 when it mailed. The record is re-read under the per-session lock: a hook may
# have moved the lane on since the sweep read it.
as_release_held() {
  local f="$1" s="$2" now="$3" cur st detail eng cwd task sock pane owner seq key tmp addr send=0
  as_lock "$s"
  cur=$(cat "$f" 2>/dev/null)
  if jq -e --argjson n "$now" --argjson h $((AS_HOLD_MIN * 60)) \
      '.held_seq != null and .held_seq == .seq and (.state == "waiting" or .state == "done") and ($n - .since_epoch) >= $h' \
      <<<"$cur" >/dev/null 2>&1; then
    eval "$(jq -r '@sh "st=\(.state) detail=\(.detail // "") eng=\(.engine) cwd=\(.cwd // "") task=\(.task_id // "")
      sock=\(.tmux.socket // "") pane=\(.tmux.pane // "") owner=\(.owner // "") seq=\(.seq)"' <<<"$cur")"
    addr=$(as_mail_addr "$owner")
    key=$(printf '%s|%s|%s' "$s" "$st" "$detail" | cksum | cut -d' ' -f1)
    tmp="$f.tmp.$$"
    if jq --arg k "$key" --argjson now "$now" --argjson n "$AS_MAILED_KEEP" \
        '.held_seq = null | .last_mail_epoch = $now | .mailed = (((.mailed // []) + [$k]) | .[-$n:])' <<<"$cur" > "$tmp" 2>/dev/null \
        && mv -f "$tmp" "$f"; then
      [ -n "$addr" ] && send=1
      as_event "$now" "$s" "$eng" "$st" "$st" "$detail" "$owner" sent-after-hold "$seq"
    else rm -f "$tmp"; fi
  fi
  as_unlock
  [ "$send" = 1 ] || return 1
  as_bg as_send_mail "$s" "$addr" "$(as_mail_kind "$st")" "$(as_mail_body "$s" "$eng" "$st" "$detail" "$cwd" "$task" "$sock" "$pane")"
  return 0
}

# as_nudge FILE SESSION STATE SINCE_EPOCH OWNER DETAIL NOW: one mail per (state, seq) asking
# the owner to close a done lane or answer a waiting one; nudged_seq in the record dedupes.
# The record is re-read under the per-session lock: a hook may have moved the lane on since the
# sweep read it. A record with no nudged_seq predates this feature: it is marked, never mailed.
as_nudge() {
  local f="$1" s="$2" st="$3" since="$4" owner="$5" detail="$6" now="$7" seq ns cur addr kind body tmp send=0
  addr=$(as_mail_addr "$owner")
  as_lock "$s"
  cur=$(jq -r '.state // ""' "$f" 2>/dev/null)
  seq=$(jq -r '.seq // 0' "$f" 2>/dev/null); ns=$(jq -r '.nudged_seq // "legacy"' "$f" 2>/dev/null)
  if [ "$cur" = "$st" ] && [ "$seq" != "$ns" ]; then
    tmp="$f.tmp.$$"
    if jq --argjson q "$seq" '.nudged_seq = $q' "$f" > "$tmp" 2>/dev/null && mv -f "$tmp" "$f"; then
      [ "$ns" != legacy ] && [ -n "$addr" ] && ! as_self_addr "$addr" "$s" && send=1
    else rm -f "$tmp"; fi
  fi
  as_unlock
  [ "$send" = 1 ] || return 0
  if [ "$st" = waiting ]; then
    kind=ask; body=$(printf 'lane %s has waited %s min: answer it\nquestion: %s' "$s" $(( (now - since) / 60 )) "$detail")
  else
    kind=fyi; body=$(printf 'lane %s has been done for %s min: close it\ndetail: %s' "$s" $(( (now - since) / 60 )) "$detail")
  fi
  as_bg as_send_mail "$s" "$addr" "$kind" "$body"
  return 0
}

# as_last_claude_message TRANSCRIPT: text of the last assistant entry.
as_last_claude_message() {
  [ -r "$1" ] || return 0
  tail -n 400 "$1" | jq -Rr 'fromjson? | select(.type == "assistant") | .message.content
    | (if type == "string" then . else ([.[]? | select(.type == "text") | .text] | join("\n")) end)
    | select(length > 0) | @json' 2>/dev/null | tail -n 1 | jq -r '.' 2>/dev/null
}

# as_last_agy_message TRANSCRIPT: content of the last model planner response.
as_last_agy_message() {
  [ -r "$1" ] || return 0
  tail -n 400 "$1" | jq -Rr 'fromjson? | select(.source == "MODEL" and .type == "PLANNER_RESPONSE")
    | (.content // "") | select(length > 0) | @json' 2>/dev/null | tail -n 1 | jq -r '.' 2>/dev/null
}
