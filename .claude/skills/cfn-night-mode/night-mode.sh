#!/usr/bin/env bash
# Night mode CLI: on / off / status / report / doctor.
#
# Usage:
#   night-mode.sh on
#   night-mode.sh off
#   night-mode.sh status
#   night-mode.sh report [--ack] [--since YYYY-MM-DD] [--project P]
#   night-mode.sh doctor [--install]
#
# State (unless overridden): $HOME/.claude/
#   .night-mode-active          ISO UTC start ts (the flag)
#   .night-mode-pending-review  window start ts; written by off, cleared by report --ack
#   .night-mode-events.log      one line per guard deny: <iso> <tool> <title>
#
# Env overrides: CFN_NIGHT_MODE_DIR, CFN_NIGHT_SETTINGS, DB_PATH (inherited by record.sh).
set -uo pipefail

SKILL_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOKS_DIR="$(cd "$SKILL_ROOT/../.." && pwd)/hooks"
# GNU-tool shims for macOS (timeout via perl alarm). The render loop wraps
# the jev-night-risk scorer in `timeout 5`; macOS has no native timeout, and
# without this source the scorer silently never runs there (empty wire log,
# caught by the macOS Portability CI job). Same fix as jev-deny-check.sh.
. "$(cd "$SKILL_ROOT/../.." && pwd -P)/helpers/cfn-portable.sh" 2>/dev/null || true
NIGHT_DIR="${CFN_NIGHT_MODE_DIR:-$HOME/.claude}"
SETTINGS_FILE="${CFN_NIGHT_SETTINGS:-$HOME/.claude/settings.local.json}"
DB_PATH="${DB_PATH:-$HOME/.claude/decision-log/decisions.db}"
RECORD_SH="$SKILL_ROOT/../decision-log/record.sh"
GUARD_SH="$HOOKS_DIR/cfn-night-mode-guard.sh"
INJECT_SH="$HOOKS_DIR/cfn-night-mode-inject.sh"

FLAG="$NIGHT_DIR/.night-mode-active"
PENDING="$NIGHT_DIR/.night-mode-pending-review"
EVENTS="$NIGHT_DIR/.night-mode-events.log"

MAX_DAYS=3660   # cfn: crude bound on flag-left-on-for-months walk, revisit if a real run exceeds a decade

ACK_CMD="bash $HOME/.claude/skills/cfn-night-mode/night-mode.sh report --ack"

# Important / routine split. stdout carries only a summary; rows needing a human go to the
# important file (the session reads it), the rest to a routine temp file. The report used to
# print every row and /night-mode relayed it verbatim: 108 rows into chat on 2026-11-30.
# Held-for-human (blocking) and open proposals are always important. Auto-decided rows are
# important when Jev's risk score >= JEV_IMPORTANT_AT (user 2026-11-30: 1.0 and up, the
# session judges what matters from there); unscored auto-decided rows are routine.
JEV_SCORER="${CFN_NIGHT_JEV_SCORER:-$HOME/.claude/skills/cfn-night-mode/jev-night-risk.sh}"
JEV_LOG="${CFN_DATA_DIR:-$HOME/.claude/cfn-data}/jev-night-risk.jsonl"
JEV_IMPORTANT_AT="${CFN_NIGHT_JEV_IMPORTANT_AT:-1.0}"
IMPORTANT_FILE="$NIGHT_DIR/.night-mode-report-important.txt"
ROUTINE_FILE="${CFN_NIGHT_ROUTINE_DIR:-${TMPDIR:-/tmp}}/night-mode-routine-${UID:-$(id -u)}.txt"
FULL_CMD="bash $HOME/.claude/skills/cfn-night-mode/night-mode.sh report --full"

MISSING=""

iso_now(){ date -u +%Y-%m-%dT%H:%M:%SZ; }

# Decision slugs use the LOCAL date (night-$(date +%F)), but the flag and the
# pending marker hold UTC timestamps. Convert before using one as a window start,
# or an evening start west of UTC opens the window a day late.
local_date_of(){ # local_date_of <YYYY-MM-DDTHH:MM:SSZ> -> local YYYY-MM-DD
    local iso=$1 epoch
    if epoch=$(command date -u -d "$iso" +%s 2>/dev/null); then :
    elif epoch=$(command date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$iso" +%s 2>/dev/null); then :
    else printf '%s' "${iso:0:10}"; return; fi
    command date -d "@$epoch" +%F 2>/dev/null || command date -r "$epoch" +%F
}

next_day(){ # next_day <YYYY-MM-DD> -> the following date (GNU -d, else BSD -v)
    command date -d "$1 + 1 day" +%F 2>/dev/null \
        || command date -j -v+1d -f %Y-%m-%d "$1" +%F 2>/dev/null
}

DOC_QUIET=0
chk(){ # chk <name> <condition-result(0=pass)>
    if [ "$2" = "0" ]; then
        [ "$DOC_QUIET" = "1" ] || echo "ok: $1"
    else
        echo "FAIL: $1"
        MISSING="$MISSING $1"
    fi
}

quiet_doctor(){ # returns 0 green; fills MISSING without printing pass lines
    DOC_QUIET=1; doctor_checks >/dev/null 2>&1; local rc=$?; DOC_QUIET=0; return $rc
}

reg_present(){ # reg_present <event> <needle> -> 0 when registered
    local ev=$1 needle=$2 hit=""
    [ -f "$SETTINGS_FILE" ] || return 1
    hit=$(jq -r --arg ev "$ev" --arg n "$needle" \
        '[(.hooks[$ev][]?.hooks[]?.command // "")] | any(contains($n))' \
        "$SETTINGS_FILE" 2>/dev/null) || return 1
    [ "$hit" = "true" ]
}

# The guard needs Bash in its matcher (night-mode push allowlist); an empty matcher covers every tool.
GUARD_HAS_BASH='[.hooks.PreToolUse[]? | select(any(.hooks[]?; (.command // "") | contains("cfn-night-mode-guard")))
    | (.matcher // "") | (. == "" or test("(^|\\|)Bash(\\||$)"))] | any'

reg_guard_bash(){ # 0 when the guard is registered with a matcher that covers Bash
    local hit=""
    [ -f "$SETTINGS_FILE" ] || return 1
    hit=$(jq -r "$GUARD_HAS_BASH" "$SETTINGS_FILE" 2>/dev/null) || return 1
    [ "$hit" = "true" ]
}

doctor_checks(){
    MISSING=""
    command -v jq >/dev/null 2>&1; chk "dependency jq" $?
    command -v sqlite3 >/dev/null 2>&1; chk "dependency sqlite3" $?
    date -u +%s >/dev/null 2>&1; chk "dependency GNU date" $?
    [ -x "$GUARD_SH" ]; chk "guard script executable ($GUARD_SH)" $?
    [ -x "$INJECT_SH" ]; chk "inject script executable ($INJECT_SH)" $?
    [ -x "$RECORD_SH" ]; chk "decision-log record.sh reachable ($RECORD_SH)" $?
    if command -v jq >/dev/null 2>&1; then
        reg_guard_bash
        chk "registration PreToolUse matcher AskUserQuestion|EnterPlanMode|ExitPlanMode|Bash (cfn-night-mode-guard)" $?
        reg_present SessionStart "cfn-night-mode-inject"
        chk "registration SessionStart (cfn-night-mode-inject)" $?
        reg_present UserPromptSubmit "cfn-night-mode-inject"
        chk "registration UserPromptSubmit (cfn-night-mode-inject)" $?
    fi
    [ -z "$MISSING" ]
}

REG_GUARD='{"matcher":"AskUserQuestion|EnterPlanMode|ExitPlanMode|Bash","hooks":[{"type":"command","command":"bash $HOME/.claude/hooks/cfn-night-mode-guard.sh","timeout":5}]}'
REG_SESSION='{"hooks":[{"type":"command","command":"bash $HOME/.claude/hooks/cfn-night-mode-inject.sh","timeout":5}]}'
REG_PROMPT='{"matcher":"","hooks":[{"type":"command","command":"bash $HOME/.claude/hooks/cfn-night-mode-inject.sh","timeout":5}]}'

ensure_event(){ # ensure_event <event> <needle> <entry-json> <work-file>
    local ev=$1 needle=$2 entry=$3 work=$4 hit
    hit=$(jq -r --arg ev "$ev" --arg n "$needle" \
        '[(.hooks[$ev][]?.hooks[]?.command // "")] | any(contains($n))' "$work" 2>/dev/null)
    [ "$hit" = "true" ] && return 0
    jq --arg ev "$ev" --argjson e "$entry" \
        '(.hooks //= {}) | (.hooks[$ev] //= []) | .hooks[$ev] += [$e]' \
        "$work" > "$work.new" && mv -f "$work.new" "$work"
}

install_registrations(){
    if [ ! -f "$SETTINGS_FILE" ]; then
        printf '{}\n' > "$SETTINGS_FILE"
    elif ! jq -e . "$SETTINGS_FILE" >/dev/null 2>&1; then
        echo "doctor --install: $SETTINGS_FILE is not valid JSON; refusing to edit it" >&2
        return 1
    fi

    local backup orig_mode work
    backup="$SETTINGS_FILE.bak.$(date +%Y%m%d-%H%M%S)"
    cp -p "$SETTINGS_FILE" "$backup"
    echo "backup: $backup"

    orig_mode=$(stat -c %a "$SETTINGS_FILE" 2>/dev/null || echo 644)
    work=$(mktemp "$(dirname "$SETTINGS_FILE")/.nm-settings.XXXXXX")
    cp "$SETTINGS_FILE" "$work"

    ensure_event PreToolUse "cfn-night-mode-guard" "$REG_GUARD" "$work"
    ensure_event SessionStart "cfn-night-mode-inject" "$REG_SESSION" "$work"
    ensure_event UserPromptSubmit "cfn-night-mode-inject" "$REG_PROMPT" "$work"
    # upgrade an older guard registration (no Bash in matcher) in place
    jq '(.hooks.PreToolUse // []) |= map(
          if any(.hooks[]?; (.command // "") | contains("cfn-night-mode-guard"))
             and ((.matcher // "") as $m | ($m == "" or ($m | test("(^|\\|)Bash(\\||$)"))) | not)
          then .matcher = (.matcher + "|Bash") else . end)' "$work" > "$work.new" && mv -f "$work.new" "$work"

    mv -f "$work" "$SETTINGS_FILE"
    chmod "$orig_mode" "$SETTINGS_FILE"

    if quiet_doctor; then
        echo "installed: all three registrations present in $SETTINGS_FILE"
        return 0
    fi
    doctor_checks || true   # loud detail for whatever is still failing
    echo "doctor --install: checks still failing after install" >&2
    return 1
}

build_slug_list(){ # build_slug_list <since-YYYY-MM-DD> -> stdout: 'night-d1','night-d2',...
    local d=$1 today out="" guard=0
    today=$(date +%F)
    while : ; do
        out+="'night-$d',"
        [ "$d" = "$today" ] && break
        d=$(next_day "$d") && [ -n "$d" ] || break
        guard=$((guard+1)); [ "$guard" -gt "$MAX_DAYS" ] && break
    done
    [ -n "$out" ] && printf '%s' "${out%,}"
}

events_in_window(){ # events_in_window <since-date> -> count on stdout
    local since=$1
    local lb="${since}T00:00:00Z"
    local n=0
    [ -f "$EVENTS" ] || { echo 0; return; }
    # git-push lines are allowed pushes (night-mode-push-allow), not denies
    n=$(awk -v lb="$lb" '$1 >= lb && $2 != "git-push"' "$EVENTS" | wc -l)
    echo "$n"
}

pushes_in_window(){ # pushes_in_window <since-date> -> "<ts> <remote> <branch> <project>" lines
    local lb="$1T00:00:00Z"
    [ -f "$EVENTS" ] || return 0
    awk -v lb="$lb" '$1 >= lb && $2 == "git-push" { $2 = ""; sub(/  /, " "); print }' "$EVENTS"
}

REP_TXT=""      # full report (important + routine), printed only with --full
IMP_TXT=""      # rows needing a human: written to IMPORTANT_FILE
ROU_TXT=""      # everything else: written to ROUTINE_FILE
SUM_TXT=""      # short stdout summary
HAS_EVENTS=0
DEC_COUNT=0

section(){ # section <title> <body> -> titled block, "(none)" when body is empty
    printf '\n-- %s --\n%s' "$1" "${2:-(none)}"
}

render_report(){ # render_report <since-date> [<project-filter>]
    local since=$1 proj="${2:-}" today end_iso slugs needs openp flagged routine did title chosen status blocking project ts den pushes
    local n_needs=0 n_open=0 n_flag=0 n_rout=0 i sid sc hi header red="" commits
    local -a acc_id=() acc_line=()
    local -A jev_score=() jev_hi=()

    today=$(date +%F)
    end_iso=$(iso_now)
    slugs=$(build_slug_list "$since")

    DEC_COUNT=0
    HAS_EVENTS=0
    needs="" openp="" flagged="" routine=""

    if command -v sqlite3 >/dev/null 2>&1 && [ -f "$DB_PATH" ] && [ -n "$slugs" ]; then
        while IFS=$'\037' read -r did title chosen status blocking project ts slug; do
            [ -n "$did" ] || continue
            [ "$status" = "superseded" ] && continue
            DEC_COUNT=$((DEC_COUNT+1))
            if [ "$blocking" = "1" ]; then
                needs+="[$did/$project] $title"$'\n'
                needs+="   wanted: $chosen   (status=$status, at $ts)"$'\n'
                n_needs=$((n_needs+1))
            elif [ "$status" = "accepted" ]; then
                acc_id+=("$did"); acc_line+=("$did [$project at $ts]: $title -> $chosen")
            else
                openp+="[$did/$project] $title -> $chosen   (status=$status, at $ts)"$'\n'
                n_open=$((n_open+1))
            fi
            # Jev scores each row (idempotent per decision id); its status lines stay out of
            # stdout so they never reach chat.
            [ -x "$JEV_SCORER" ] && \
                timeout 5 "$JEV_SCORER" --title "$title" --decision-id "$did" --slug "$slug" \
                    < /dev/null 2>/dev/null || true

        done < <(sqlite3 -separator $'\037' "$DB_PATH" \
            "SELECT decision_id, replace(title,char(31),' '), replace(chosen,char(31),' '), status, blocking, project, timestamp, slug
             FROM decisions WHERE slug IN ($slugs) ${proj:+AND project='$proj'} ORDER BY timestamp;" 2>/dev/null)
    fi

    # Latest Jev score per decision id, with the cutoff compared inside jq (floats).
    if [ "${#acc_id[@]}" -gt 0 ] && [ -f "$JEV_LOG" ] && command -v jq >/dev/null 2>&1; then
        while IFS=$'\t' read -r sid sc hi; do
            [ -n "$sid" ] || continue
            jev_score[$sid]=$sc; jev_hi[$sid]=$hi
        done < <(jq -r --argjson t "$JEV_IMPORTANT_AT" \
            'select(.type == "risk" and (.score | type) == "number")
             | "\(.decision_id)\t\(.score)\t\(if .score >= $t then 1 else 0 end)"' "$JEV_LOG" 2>/dev/null)
    fi
    for i in "${!acc_id[@]}"; do
        sid=${acc_id[$i]}
        if [ "${jev_hi[$sid]:-0}" = "1" ]; then
            flagged+="${acc_line[$i]}   (jev=${jev_score[$sid]})"$'\n'; n_flag=$((n_flag+1))
        else
            routine+="${acc_line[$i]}${jev_score[$sid]:+   (jev=${jev_score[$sid]})}"$'\n'; n_rout=$((n_rout+1))
        fi
    done

    den=$(events_in_window "$since")
    pushes=$(pushes_in_window "$since")
    HAS_EVENTS=$den
    [ -n "$pushes" ] && HAS_EVENTS=$((den + 1))

    if [ "$DEC_COUNT" = "0" ] && [ "$den" = "0" ] && [ -z "$pushes" ]; then
        REP_TXT="No night-mode decisions or deny events in window ($since .. $today). Nothing to review."$'\n'
        SUM_TXT=$REP_TXT IMP_TXT="" ROU_TXT=""
        return 0
    fi

    header="=== NIGHT MODE REPORT ==="$'\n'
    header+="window: $since .. $today   |   project filter: ${proj:-all projects}   |   generated: $end_iso"$'\n'
    if [ "$den" -gt 0 ] && [ "$DEC_COUNT" = "0" ]; then
        red="RED FLAG: $den denies but zero decisions logged: logging was skipped; audit git log --since=$since."$'\n'
    fi

    if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        commits=$(git log --oneline --no-decorate --since="$since 00:00" 2>/dev/null | head -20)
        commits=${commits:+$commits$'\n'}
        commits=${commits:-(no commits in window)$'\n'}
    else
        commits="(not a git repository from here)"$'\n'
    fi

    IMP_TXT="${header}[important: held for a human, open proposals, auto-decisions Jev scored >= $JEV_IMPORTANT_AT]"$'\n'
    IMP_TXT+=$(section "NEEDS ACTION (deferred for a human)" "$needs")
    IMP_TXT+=$(section "OPEN PROPOSALS (not blocking, still for review)" "$openp")
    IMP_TXT+=$(section "AUTO-DECIDED, JEV-FLAGGED (risk score >= $JEV_IMPORTANT_AT; judge which matter)" "$flagged")
    IMP_TXT+=$(section "PUSHES (allowed by night-mode-push-allow)" "${pushes:+$pushes$'\n'}")
    IMP_TXT+=$(section "Accountability" "deny events in window: $den | decisions recorded: $DEC_COUNT"$'\n'"$red")
    IMP_TXT+=$'\n'$'\n'"Routine rows: $ROUTINE_FILE"$'\n'"Review, overturn anything wrong, then acknowledge: $ACK_CMD"$'\n'

    ROU_TXT="${header}[routine: auto-decisions Jev scored below $JEV_IMPORTANT_AT or did not score]"$'\n'
    ROU_TXT+=$(section "AUTO-DECIDED FYI" "$routine")
    ROU_TXT+=$(section "Commits (git log evidence)" "$commits")
    ROU_TXT+=$'\n'

    REP_TXT="$IMP_TXT"$'\n'"$ROU_TXT"

    SUM_TXT="$header"
    SUM_TXT+="needs action: $n_needs | open proposals: $n_open | Jev-flagged (score >= $JEV_IMPORTANT_AT): $n_flag | routine: $n_rout"$'\n'
    SUM_TXT+="pushes: $( [ -n "$pushes" ] && printf '%s\n' "$pushes" | grep -c . || echo 0) | deny events: $den | decisions recorded: $DEC_COUNT"$'\n'
    SUM_TXT+="$red"
    SUM_TXT+="important (read this): $IMPORTANT_FILE"$'\n'
    SUM_TXT+="routine (skim if you want): $ROUTINE_FILE"$'\n'
    SUM_TXT+="everything in the terminal: $FULL_CMD"$'\n'
    SUM_TXT+="acknowledge when reviewed: $ACK_CMD"$'\n'
    return 0
}

emit_report(){ # emit_report: write both files (when there is anything) and print summary or full text
    if [ -n "$IMP_TXT" ]; then
        mkdir -p "$(dirname "$IMPORTANT_FILE")" "$(dirname "$ROUTINE_FILE")" 2>/dev/null
        printf '%s' "$IMP_TXT" > "$IMPORTANT_FILE"
        printf '%s' "$ROU_TXT" > "$ROUTINE_FILE"
    fi
    if [ "$ARGS_FULL" = "1" ]; then printf '%s\n' "$REP_TXT"; else printf '%s' "$SUM_TXT"; fi
}

cmd_on(){
    # Night and work mode are exclusive: turning night on turns work mode off (its queue prints).
    if [ -f "${CFN_WORK_MODE_DIR:-$HOME/.claude}/.work-mode-active" ]; then
        echo "work mode is on: turning it off first."
        bash "$SKILL_ROOT/../cfn-work-mode/work-mode.sh" off
        echo ""
    fi
    mkdir -p "$NIGHT_DIR"
    if [ -f "$FLAG" ]; then
        echo "night mode already ON (keeping original start ts)."
    else
        printf '%s\n' "$(iso_now)" > "$FLAG.tmp.$$" && mv -f "$FLAG.tmp.$$" "$FLAG"
    fi
    START=$(cat "$FLAG")
    echo ""
    echo "== Night mode ON (since $START)"
    echo "contract: no AskUserQuestion, no plan stalls. Choose the most conservative reversible option;"
    echo "never widen scope. Log EVERY decision under slug night-\$(date +%F); commit finished work."
    echo "git push only to the project's night-mode-push-allow list (plain fast-forward); never force, delete or rewrite."
    echo "hard safety floor (defer as blocking proposed decisions, never execute): DB DELETE/DROP/TRUNCATE,"
    echo "deploys, unlisted git push, git force/reset/clean, credential changes, new Anthropic provider calls."
    echo ""
    if quiet_doctor; then
        echo "doctor: all checks green."
    else
        echo "doctor: missing -> fix with:"
        echo "  bash \${HOME}/.claude/skills/cfn-night-mode/night-mode.sh doctor --install"
        echo "full detail:"
        DOC_QUIET=0; doctor_checks || true
    fi
    return 0
}

cmd_off(){
    if [ ! -f "$FLAG" ]; then
        echo "night mode is not on (no flag). Nothing to turn off."
        return 0
    fi
    START_ISO=$(cat "$FLAG")
    SINCE=$(local_date_of "$START_ISO")
    rm -f "$FLAG"
    render_report "$SINCE" "$PROJECT_FILTER"
    emit_report
    if [ "$DEC_COUNT" -gt 0 ] || [ "$HAS_EVENTS" -gt 0 ]; then
        printf '%s\n' "$START_ISO" > "$PENDING"
        echo "pending review marker written ($START_ISO); sessions will nag until: $ACK_CMD"
    fi
    return 0
}

cmd_status(){
    if [ -f "$FLAG" ]; then
        echo "active: on (since $(cat "$FLAG"))"
    else
        echo "active: off"
    fi
    if [ -f "$PENDING" ]; then
        echo "pending review: yes ($(cat "$PENDING"))  clear with: $ACK_CMD"
    else
        echo "pending review: no"
    fi
    if command -v sqlite3 >/dev/null 2>&1 && [ -f "$DB_PATH" ]; then
        TODAY=$(date +%F)
        N=$(sqlite3 "$DB_PATH" "SELECT COUNT(*) FROM decisions WHERE slug='night-$TODAY' ${PROJECT_FILTER:+AND project='$PROJECT_FILTER'};" 2>/dev/null)
        echo "decisions with slug night-$TODAY: ${N:-?}"
    else
        echo "decisions with slug night-$(date +%F): ? (db unavailable)"
    fi
    if quiet_doctor; then
        echo "registrations: all present"
    else
        echo "registrations MISSING:$MISSING"
        echo "fix with: bash \${HOME}/.claude/skills/cfn-night-mode/night-mode.sh doctor --install"
    fi
    return 0
}

cmd_doctor(){
    if [ "$DO_INSTALL" = "1" ]; then
        install_registrations
        return $?
    fi
    if doctor_checks; then
        echo "doctor: all checks green."
        return 0
    fi
    return 1
}

usage(){
    cat >&2 <<EOF
usage: night-mode.sh {on|off|status|report|doctor} [--ack] [--full] [--since YYYY-MM-DD] [--project P]
       night-mode.sh doctor [--install]
off/report print a short summary and write the important + routine files; --full prints every row.
env overrides: CFN_NIGHT_MODE_DIR CFN_NIGHT_SETTINGS DB_PATH CFN_DATA_DIR CFN_NIGHT_ROUTINE_DIR
               CFN_NIGHT_JEV_IMPORTANT_AT (default 1.0) CFN_NIGHT_JEV_SCORER
EOF
}

ARGS_FULL=0 ARGS_DO_ACK=0 ARGS_SINCE="" PROJECT_FILTER="" CMD="" DO_INSTALL=0
while [ $# -gt 0 ]; do
    case "$1" in
        on|off|status|report|doctor) CMD="${CMD:-$1}"; shift;;
        --ack) ARGS_DO_ACK=1; shift;;
        --full) ARGS_FULL=1; shift;;
        --since)
            [ $# -ge 2 ] || { usage; exit 2; }
            echo "$2" | grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' || { echo "--since expects YYYY-MM-DD, got: $2" >&2; exit 2; }
            ARGS_SINCE=$2; shift 2;;
        --project)
            [ $# -ge 2 ] || { usage; exit 2; }
            PROJECT_FILTER=$2; shift 2;;
        --install) DO_INSTALL=1; shift;;
        -h|--help) usage; exit 0;;
        *) echo "unknown arg: $1" >&2; usage; exit 2;;
    esac
done

case "$CMD" in
    on) cmd_on ;;
    off) cmd_off ;;
    status) cmd_status ;;
    doctor) cmd_doctor ;;
    report)
        if [ "$ARGS_DO_ACK" = 1 ] && [ "${CFN_ROLE:-}" = worker ]; then
            echo "report --ack refused: a worker lane cannot acknowledge the night report. Only the user, or a main session at their word." >&2
            exit 3
        fi
        SINCE=""
        if [ -n "$ARGS_SINCE" ]; then
            SINCE=$ARGS_SINCE
        elif [ -f "$PENDING" ]; then
            SINCE=$(local_date_of "$(head -1 "$PENDING")")
        elif [ -f "$FLAG" ]; then
            SINCE=$(local_date_of "$(head -1 "$FLAG")")
        else
            SINCE=$(date +%F)
        fi
        render_report "$SINCE" "$PROJECT_FILTER"
        emit_report
        if [ "$ARGS_DO_ACK" = "1" ]; then
            rm -f "$PENDING"
            [ -f "$EVENTS" ] && : > "$EVENTS"
            echo "acked: pending marker removed, events log truncated."
        fi
        ;;
    ""|*) usage; exit 2 ;;
esac
