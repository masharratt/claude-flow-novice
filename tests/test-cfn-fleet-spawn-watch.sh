#!/usr/bin/env bash
# tests/test-cfn-fleet-spawn-watch.sh
# Phase CLI :: cfn-fleet agent C contract tests — spawn/land/handoff/db/watch
# (SPEC-cfn-fleet.md, section "C — spawn/land/handoff/db/watch"). Priority 1.
# Real-run origin: spares = compaction-restart sessions; db = junk rehearsal-DB
# class; watch replaces the hand-rolled 16h master monitor (run e59a7826).
# Engine rewrite origin: per-workstream engines (planning/HANDOFF_cfn-fleet-
# engines.md, handoff test cases 2,3,5,6,7,8,9 live here; cases 1,4,10 belong
# to tests/test-cfn-fleet-engines.sh).
#
# Engine spawn tests use NO real tmux server and NO real engines: stub tmux/
# claude/codex binaries on a fixture PATH log their argv to files, and
# capture-pane output is scripted per test (Nth capture call replays N.txt).
# db lifecycle test skips unless `docker info` works and postgres:16-alpine
# is present. watch exercised via --once against hand-built fixture rosters.
# Worktree paths exercised with a real git worktree on a fixture repo.
#
# Run dirs are hand-built per the SPEC layout (roster.tsv, fleet.env, briefs/,
# handoffs/, .roster.lock) because `fleet init` belongs to agent A. lib/common.sh
# is sourced from the skill if the parallel agent has landed it; otherwise a
# SPEC-signature stub is generated so this suite runs standalone. Same pattern
# for lib/engines.sh (agent D): real file once landed, handoff-table stub until
# then. TDD note: tests were written first and confirmed failing before the cmd
# files existed.

set -euo pipefail
# The mailbox path (stage 5) has its own suite (test-cfn-fleet-mailbox.sh, fake
# redis-cli). Off here, so these file-based cases never reach a real mailbox config.
export FLEET_MAILBOX=off

PROJECT_ROOT=$(git rev-parse --show-toplevel)
source "$PROJECT_ROOT/tests/test-utils.sh"

SKILL_DIR="$PROJECT_ROOT/.claude/skills/cfn-fleet"

TMP_DIR=$(mktemp -d -t cfn-fleet-agentc.XXXXXX) || exit 1
TMP_DIR=$(cd -P "$TMP_DIR" && pwd -P) || exit 1  # macOS: /var is /private/var; spawn reports the physical path
DOCKER_CONTAINERS=()
cleanup() {
    local c
    for c in "${DOCKER_CONTAINERS[@]}"; do
        [[ -n $c ]] && docker rm -f "$c" >/dev/null 2>&1 || true
    done
    cleanup_temp_dir "$TMP_DIR"
}
trap cleanup EXIT

# ----------------------------------------------------------------------------
# common.sh resolution: real file once agent A lands it, SPEC-signature stub
# until then.
# ----------------------------------------------------------------------------
if [[ -f $SKILL_DIR/lib/common.sh ]]; then
    COMMON_SH="$SKILL_DIR/lib/common.sh"
else
    COMMON_SH="$TMP_DIR/stub-common.sh"
    cat > "$COMMON_SH" <<'STUB'
# SPEC-signature stub (lib/common.sh contract in SPEC-cfn-fleet.md).
# Replaced automatically by the real file once it exists.
fleet_run_dir() {
    [[ -n ${FLEET_RUN_DIR:-} ]] || { echo "no fleet run dir (fleet init first)" >&2; exit 64; }
    echo "$FLEET_RUN_DIR"
}
fleet_env_get() {
    local key="$1" val=""
    if [[ -f $FLEET_RUN_DIR/fleet.env ]]; then
        val=$(grep -E "^${key}=" "$FLEET_RUN_DIR/fleet.env" | tail -1 | cut -d= -f2-)
    fi
    case "$key" in
        FLEET_WORKTREE) echo "${val:-off}" ;;
        FLEET_DB)       echo "${val:-none}" ;;
        *)              echo "$val" ;;
    esac
}
fleet_roster_file() { echo "$FLEET_RUN_DIR/roster.tsv"; }
_roster_field_idx() {
    head -1 "$FLEET_RUN_DIR/roster.tsv" | tr '\t' '\037' | tr '\037' '\n' | grep -nx -F "$1" | cut -d: -f1
}
roster_exists() {
    awk -F'\t' -v ws="$1" 'NR>1 && $1==ws { f=1 } END { exit f ? 0 : 1 }' "$FLEET_RUN_DIR/roster.tsv"
}
roster_get() {
    local idx row
    idx=$(_roster_field_idx "$2")
    [[ -n $idx ]] || { echo "roster: unknown field '$2'" >&2; exit 65; }
    row=$(awk -F'\t' -v ws="$1" 'NR>1 && $1==ws { print; exit }' "$FLEET_RUN_DIR/roster.tsv")
    [[ -n $row ]] || { echo "roster: unknown workstream '$1'" >&2; exit 65; }
    printf '%s' "$row" | cut -f"$idx"
}
roster_set() {
    local ws="$1" field="$2" val="$3" idx
    idx=$(_roster_field_idx "$field")
    [[ -n $idx ]] || { echo "roster: unknown field '$field'" >&2; exit 65; }
    {
        flock 9
        awk -F'\t' -v OFS='\t' -v ws="$ws" -v idx="$idx" -v val="$val" '
            NR == 1 { print; next }
            $1 == ws { $idx = val }
            { print }' "$FLEET_RUN_DIR/roster.tsv" > "$FLEET_RUN_DIR/roster.tsv.tmp" \
            && mv "$FLEET_RUN_DIR/roster.tsv.tmp" "$FLEET_RUN_DIR/roster.tsv"
    } 9>"$FLEET_RUN_DIR/.roster.lock"
}
roster_rows() { tail -n +2 "$FLEET_RUN_DIR/roster.tsv"; }
fleet_die() { local code="$1"; shift; echo "$*" >&2; exit "$code"; }
STUB
fi

# ----------------------------------------------------------------------------
# engines.sh resolution: agent D's real file once landed, handoff-table stub
# until then. The stub always exists at $TMP_DIR/stub-engines.sh so tests that
# need a mutated registry (codex without its OPENAI_API_KEY unset) can patch a
# copy regardless of which implementation is in use.
# ----------------------------------------------------------------------------
cat > "$TMP_DIR/stub-engines.sh" <<'STUB'
# SPEC-signature stub (engines contract, planning/HANDOFF_cfn-fleet-engines.md
# section "Design to implement 1"). Replaced by the real lib/engines.sh once
# agent D lands it; the registry values are the handoff table verbatim.
fleet_engine_list() { printf '%s\n' claude-sub glm codex glm-fence; }

_fleet_engine_field() { # FIELD ENGINE
    case "$2" in
    claude-sub)
        case "$1" in
            bin)          printf '%s' 'claude' ;;
            args)         printf '%s' '--model sonnet --permission-mode bypassPermissions' ;;
            set)          : ;;
            unset)        printf '%s' 'ANTHROPIC_AUTH_TOKEN,ANTHROPIC_API_KEY,ANTHROPIC_BASE_URL,ANTHROPIC_DEFAULT_SONNET_MODEL,ANTHROPIC_DEFAULT_OPUS_MODEL,ANTHROPIC_DEFAULT_HAIKU_MODEL,ANTHROPIC_DEFAULT_FABLE_MODEL' ;;
            trust_keys)   printf '%s' 'Down,Enter' ;;
            banner_regex) printf '%s' 'Claude Team|Claude Max|Claude Pro' ;;
        esac ;;
    glm)
        case "$1" in
            bin)          printf '%s' 'claude' ;;
            args)         printf '%s' '--model glm-5.3-flash --permission-mode bypassPermissions' ;;
            set)          printf '%s' 'ANTHROPIC_BASE_URL=https://api.z.ai/api/anthropic,ANTHROPIC_AUTH_TOKEN=$FLEET_ZAI_TOKEN,CLAUDE_CODE_DISABLE_UNKNOWN_MODEL_WINDOW_ENFORCEMENT=1' ;;
            unset)        printf '%s' 'ANTHROPIC_API_KEY,ANTHROPIC_DEFAULT_SONNET_MODEL,ANTHROPIC_DEFAULT_OPUS_MODEL,ANTHROPIC_DEFAULT_HAIKU_MODEL,ANTHROPIC_DEFAULT_FABLE_MODEL' ;;
            trust_keys)   printf '%s' 'Down,Enter' ;;
            banner_regex) printf '%s' 'glm-5.3-flash' ;;
        esac ;;
    glm-fence)
        case "$1" in
            bin)          printf '%s' '/fixture/home/.claude/cfn-scripts/zai-fence.sh' ;;
            args)         printf '%s' 'claude --model glm-5.3-flash --permission-mode bypassPermissions' ;;
            set)          : ;;
            unset)        printf '%s' 'ANTHROPIC_API_KEY' ;;
            trust_keys)   printf '%s' 'Down,Enter' ;;
            banner_regex) printf '%s' 'glm-5.3-flash' ;;
        esac ;;
    codex)
        case "$1" in
            bin)          printf '%s' 'codex' ;;
            args)         printf '%s' '--sandbox workspace-write --ask-for-approval never' ;;
            set)          : ;;
            unset)        printf '%s\n' 'OPENAI_API_KEY' ;;
            trust_keys)   printf '%s' 'Enter' ;;
            banner_regex) printf '%s' 'provider: openai|OpenAI Codex' ;;
        esac ;;
    esac
}
fleet_engine_get() { _fleet_engine_field "$1" "$2"; }

fleet_engine_resolve_set() { # ENGINE -> one NAME=VALUE per line; 66 on missing $SOURCE_VAR
    local raw item name src var val
    raw=$(_fleet_engine_field set "$1")
    [ -n "$raw" ] || return 0
    local IFS=','
    for item in $raw; do
        [ -n "$item" ] || continue
        name="${item%%=*}"
        src="${item#*=}"
        if [[ $src == \$* ]]; then
            var="${src#\$}"
            val="${!var:-}"
            if [[ -z $val ]]; then
                echo "fleet: engine '$1' needs \$$var set in the master shell (export $var=<value> before spawn)" >&2
                exit 66
            fi
        else
            val="$src"
        fi
        printf '%s=%s\n' "$name" "$val"
    done
}

fleet_engine_default() { # FLEET_DEFAULT_ENGINE (env > fleet.env) > claude-sub
    local d="${FLEET_DEFAULT_ENGINE:-}"
    [ -n "$d" ] || d=$(fleet_env_get FLEET_DEFAULT_ENGINE)
    printf '%s\n' "${d:-claude-sub}"
}

fleet_ws_engine() { # WS -> roster engine column, else fleet_engine_default
    local eng=""
    eng=$(roster_get "$1" engine 2>/dev/null) || eng=""
    [ -n "$eng" ] || eng=$(fleet_engine_default)
    printf '%s\n' "$eng"
}
STUB
if [[ -f $SKILL_DIR/lib/engines.sh ]]; then
    ENGINES_SH="$SKILL_DIR/lib/engines.sh"
else
    ENGINES_SH="$TMP_DIR/stub-engines.sh"
fi

# ----------------------------------------------------------------------------
# Stub engine binaries: if spawn ever EXECUTES an engine locally instead of
# send-keys-ing the pane command into tmux, these log the attempt (argv + the
# credential env they would have seen) and exit. Engine tests also assert the
# stubs were never invoked. The tmux stub records every invocation and scripts
# capture-pane output from $FLEET_CAPTURE_DIR (Nth call replays N.txt; calls
# past the last scripted file keep replaying the highest one).
# ----------------------------------------------------------------------------
mkdir -p "$TMP_DIR/bin"
cat > "$TMP_DIR/bin/tmux" <<'STUB'
#!/usr/bin/env bash
# test stub for tmux: log argv, script capture-pane / show-environment
set -u
printf 'tmux %s\n' "$*" >> "${FLEET_TMUX_LOG:-/dev/null}"
tgt="" prev=""
for a in "$@"; do [ "$prev" = -t ] && tgt="$a"; prev="$a"; done
cmd=""
while [ $# -gt 0 ]; do
    case "$1" in
        -L|-S|-f|-c) shift 2 ;;
        -*) shift ;;
        *) cmd="$1"; break ;;
    esac
done
case "$cmd" in
    capture-pane)
        # Mid-spawn snapshot of the roster and the spawning marker.
        if [[ -n ${FLEET_SNAP_DIR:-} && -n ${FLEET_RUN_DIR:-} && ! -e ${FLEET_SNAP_DIR:-}/roster.snap ]]; then
            cp "$FLEET_RUN_DIR/roster.tsv" "$FLEET_SNAP_DIR/roster.snap" 2>/dev/null
            cp "$FLEET_RUN_DIR/.spawning/WS01" "$FLEET_SNAP_DIR/marker.snap" 2>/dev/null
        fi
        d="${FLEET_CAPTURE_DIR:-}"
        if [[ -n $d && -d $d ]]; then
            # submitted prompts echo as history above the scripted screen
            [[ -n $tgt && -f $d/.hist-$tgt ]] && cat "$d/.hist-$tgt"
            cf="$d/.count"
            n=$(( $(cat "$cf" 2>/dev/null || printf 0) + 1 ))
            printf '%s' "$n" > "$cf"
            f="$d/$n.txt"
            if [[ ! -f $f ]]; then
                f=$(ls "$d" 2>/dev/null | grep -E '^[0-9]+\.txt$' | sort -n | tail -1)
                [[ -n $f ]] && f="$d/$f"
            fi
            [[ -n $f && -f $f ]] && cat "$f"
        fi
        ;;
    send-keys)
        # Pane echo for the first-prompt landing check: text typed with -l and
        # then submitted with Enter shows as "> TEXT" history above the
        # scripted screen. The typed launch line is not echoed.
        # FLEET_STUB_SWALLOW=1 scripts a TUI that eats the prompt (no echo).
        shift; lit=0
        # "--" ends options (tui-prompt.sh sends -l -- TEXT); treating it as the
        # text recorded "--" as the prompt and failed every landing check.
        while [ $# -gt 0 ]; do case "$1" in -t) shift 2 ;; -l) lit=1; shift ;; --) shift; break ;; *) break ;; esac; done
        d="${FLEET_CAPTURE_DIR:-}"
        if [[ -n $d && -d $d && -n $tgt ]]; then
            if [ "$lit" = 1 ]; then
                case "${1:-}" in *cfn-spawn-launch*) ;; *) printf '%s' "${1:-}" > "$d/.typed-$tgt" ;; esac
            elif [ "${1:-}" = Enter ] && [ -f "$d/.typed-$tgt" ]; then
                [ "${FLEET_STUB_SWALLOW:-0}" = 1 ] || { printf '> '; cat "$d/.typed-$tgt"; echo; } >> "$d/.hist-$tgt"
                rm -f "$d/.typed-$tgt"
            fi
        fi
        ;;
    display-message)
        # #{pane_dead}: FLEET_TMUX_PANE_DEAD=1 scripts a pane that died.
        # #{cursor_y} is unknown to the stub (empty): readers fall back to the
        # last input-box line of the scripted screen.
        case "$*" in *cursor_y*) ;; *) printf '%s\n' "${FLEET_TMUX_PANE_DEAD:-0}" ;; esac
        ;;
    show-environment)
        f="${FLEET_TMUX_SERVER_ENV_FILE:-}"
        [[ -n $f && -f $f ]] && cat "$f"
        ;;
    has-session)
        # Scripted by watch-pane tests: FLEET_TMUX_HASSESSION_RC (default 0 =
        # session alive) and FLEET_TMUX_HASSESSION_STDERR (mirrors real tmux's
        # "can't find session" vs "no server running" distinction).
        [[ -n ${FLEET_TMUX_HASSESSION_STDERR:-} ]] && printf '%s\n' "$FLEET_TMUX_HASSESSION_STDERR" >&2
        exit "${FLEET_TMUX_HASSESSION_RC:-0}"
        ;;
esac
exit 0
STUB
cat > "$TMP_DIR/bin/claude" <<'STUB'
#!/usr/bin/env bash
# test stub: claude must be reached via tmux send-keys, never executed here
printf 'ENGINE-STUB claude %s\n' "$*" >> "${FLEET_ENGINE_LOG:-/dev/null}"
env | grep -E '^(ANTHROPIC|CLAUDE_CODE_)' >> "${FLEET_ENGINE_LOG:-/dev/null}" || true
exit 0
STUB
cat > "$TMP_DIR/bin/codex" <<'STUB'
#!/usr/bin/env bash
# test stub: codex must be reached via tmux send-keys, never executed here
printf 'ENGINE-STUB codex %s\n' "$*" >> "${FLEET_ENGINE_LOG:-/dev/null}"
env | grep -E '^OPENAI_' >> "${FLEET_ENGINE_LOG:-/dev/null}" || true
exit 0
STUB
chmod +x "$TMP_DIR/bin/tmux" "$TMP_DIR/bin/claude" "$TMP_DIR/bin/codex"

# ----------------------------------------------------------------------------
# Invocation: mirrors the router contract — source common.sh, then the cmd
# file, then call main with the subcommand's args. Runs in a command
# substitution subshell so fleet_die's exit is captured, not fatal.
# ----------------------------------------------------------------------------
FLEET_OUT=""
FLEET_RC=0
PROJ=""
RUN_DIR=""
TMUX_LOG="$TMP_DIR/tmux-calls.log"
ENGINE_LOG="$TMP_DIR/engine-stub.log"
CAPTURE_DIR=""

_fleet_invoke() { # $1 = cmd file stem, rest = args: the command, run in the caller's subshell
    local sub="$1"; shift
        {
            cd "$PROJ"
            export FLEET_RUN_DIR="$RUN_DIR"
            export PATH="$TMP_DIR/bin:$PATH"
            export FLEET_TMUX_LOG="$TMUX_LOG" FLEET_ENGINE_LOG="$ENGINE_LOG"
            # stub tmux never sources launch scripts; keep them in the suite's temp dir
            [[ ${TMPDIR:-} == "$TMP_DIR"* ]] || { mkdir -p "$TMP_DIR/tmp"; export TMPDIR="$TMP_DIR/tmp"; }
            if [[ -n ${FLEET_TEST_HOME:-} ]]; then
                export HOME="$FLEET_TEST_HOME"
            fi
            # shellcheck disable=SC1090
            source "$COMMON_SH"
            local engines="${FLEET_TEST_ENGINES_SH:-$ENGINES_SH}"
            if [[ -n $engines && -f $engines ]]; then
                # shellcheck disable=SC1090
                source "$engines"
            fi
            # shellcheck disable=SC1090
            source "$SKILL_DIR/lib/cmd-$sub.sh"
            main "$@"
        } 2>&1
}

run_fleet() { # $1 = cmd file stem, rest = args (subcommand already stripped)
    local out rc=0
    out=$(_fleet_invoke "$@") || rc=$?
    FLEET_OUT=$out
    FLEET_RC=$rc
}

run_fleet_head1() { # like run_fleet, but the reader stops after one line (`| head -1`)
    FLEET_OUT=$( ( _fleet_invoke "$@" ) | head -1 ) || true
}

# ----------------------------------------------------------------------------
# Fixtures: hand-built project repo + fleet run dir per SPEC layout.
# ----------------------------------------------------------------------------
make_project() { # $1 = slug [$2 = legacy]: sets PROJ and RUN_DIR. Legacy keeps
    # the pre-engine 10-column header; default rosters carry the engine column
    # appended last per HANDOFF_cfn-fleet-engines.md section 2.
    local slug="$1" legacy="${2:-}"
    PROJ="$TMP_DIR/proj-$slug"
    RUN_DIR="$PROJ/planning/fleet-$slug"
    mkdir -p "$PROJ/src" "$PROJ/docs" "$RUN_DIR/briefs" "$RUN_DIR/handoffs"
    git -C "$PROJ" init -q -b main
    git -C "$PROJ" config user.email fleet@test.local
    git -C "$PROJ" config user.name fleet
    echo a > "$PROJ/src/a.md"
    echo r > "$PROJ/README.md"
    git -C "$PROJ" add -A
    git -C "$PROJ" commit -qm "init $slug"
    if [[ -n $legacy ]]; then
        printf 'ws_id\tname\ttask\tstatus\tclaims\tlanded_sha\tmigration_num\tscratch_db\theartbeat\tnotes\n' > "$RUN_DIR/roster.tsv"
    else
        printf 'ws_id\tname\ttask\tstatus\tclaims\tlanded_sha\tmigration_num\tscratch_db\theartbeat\tnotes\tengine\n' > "$RUN_DIR/roster.tsv"
    fi
    printf 'FLEET_WORKTREE=off\nFLEET_DB=none\n' > "$RUN_DIR/fleet.env"
    touch "$RUN_DIR/.roster.lock"
}

add_ws() { # ws name task status claims [sha] [mig] [db] [hb] [notes] [engine]
    local ws="$1" name="$2" task="$3" status="$4" claims="$5"
    local sha="${6:-}" mig="${7:-}" db="${8:-}" hb="${9:-0}" notes="${10:-}" engine="${11:-}"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$ws" "$name" "$task" "$status" "$claims" "$sha" "$mig" "$db" "$hb" "$notes" "$engine" \
        >> "$RUN_DIR/roster.tsv"
}

fixture_set() { # ws field value — direct fixture edit (bypasses roster_set)
    awk -F'\t' -v OFS='\t' -v ws="$1" -v field="$2" -v val="$3" '
        NR == 1 { for (i = 1; i <= NF; i++) if ($i == field) idx = i; print; next }
        $1 == ws { $idx = val }
        { print }' "$RUN_DIR/roster.tsv" > "$RUN_DIR/roster.tsv.new"
    mv "$RUN_DIR/roster.tsv.new" "$RUN_DIR/roster.tsv"
}

roster_field() { # ws field -> value (fixture read)
    awk -F'\t' -v ws="$1" -v field="$2" '
        NR == 1 { for (i = 1; i <= NF; i++) if ($i == field) idx = i; next }
        $1 == ws { print $idx; exit }' "$RUN_DIR/roster.tsv"
}

# --- engine-spawn fixtures (HANDOFF_cfn-fleet-engines.md cases 2,3,5-9) -----

make_engine_project() { # $1 = slug — fast polls, scripted capture, clean
    # fixture HOME (so the codex auth.json check never reads the real one)
    local slug="$1"
    make_project "$slug"
    printf 'codex=true\n' > "$PROJ/CLAUDE.md"
    printf 'FLEET_TRUST_TIMEOUT=1\nFLEET_BANNER_TIMEOUT=1\n' >> "$RUN_DIR/fleet.env"
    export FLEET_TRUST_SETTLE=0  # stub tmux reads keys instantly
    : > "$TMUX_LOG"
    : > "$ENGINE_LOG"
    CAPTURE_DIR="$TMP_DIR/capture-$slug"
    rm -rf "$CAPTURE_DIR"
    mkdir -p "$CAPTURE_DIR"
    : > "$CAPTURE_DIR/server.env"
    mkdir -p "$TMP_DIR/home/.codex"
    printf '{"auth_mode":"chatgpt","OPENAI_API_KEY":null}\n' > "$TMP_DIR/home/.codex/auth.json"
    export FLEET_TEST_HOME="$TMP_DIR/home"
    export FLEET_CAPTURE_DIR="$CAPTURE_DIR"
    export FLEET_TMUX_SERVER_ENV_FILE="$CAPTURE_DIR/server.env"
}

capture_script() { # file-number content — script the Nth capture-pane replay
    printf '%s\n' "$2" > "$CAPTURE_DIR/$1.txt"
}

tmux_calls() { # [pattern] — recorded stub-tmux invocation lines
    grep -a "${1:-}" "$TMUX_LOG" || true
}

launch_file() { # [session] — path of the launch script the typed pane line sources
    tmux_calls "send-keys -t ${1:-ws01} -l" | grep -o "\. '[^']*/launch'" | head -1 \
        | sed -e "s/^\. '//" -e "s/'$//" || true
}

pane_text() { # [session] — typed send-keys lines plus the launch script body
    local f
    tmux_calls "send-keys -t ${1:-ws01} -l"
    f=$(launch_file "${1:-ws01}")
    [[ -n $f && -f $f ]] && cat "$f"
}

_wt_fixture() { # slug — project in worktree mode with a spawned worker that has one commit
    local slug="$1"
    make_project "$slug"
    printf 'FLEET_WORKTREE=on\nFLEET_DB=none\n' > "$RUN_DIR/fleet.env"
    echo "Isolated brief" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Isolated work" pending "src/a.md"
    run_fleet spawn WS01 --no-tmux
    echo "worker output" > "$PROJ/.claude/worktrees/ws01/feature.md"
    git -C "$PROJ/.claude/worktrees/ws01" add -A
    git -C "$PROJ/.claude/worktrees/ws01" commit -qm "worker work"
}

assert_dir_absent() {
    TEST_TOTAL=$((TEST_TOTAL + 1))
    local path="$1"
    local name="${2:-directory absent: $path}"
    if [[ ! -d $path ]]; then
        TEST_PASSED=$((TEST_PASSED + 1))
        log_success "PASS: $name"
    else
        TEST_FAILED=$((TEST_FAILED + 1))
        log_error "FAIL: $name"
        log_error "Directory unexpectedly present: $path"
        return 1
    fi
}

DOCKER_OK=0
if command -v docker >/dev/null 2>&1 && timeout 15 docker info >/dev/null 2>&1; then
    DOCKER_OK=1
fi

# ============================================================================
# spawn
# ============================================================================
test_spawn_missing_brief_dies_65() {
    log_step "GIVEN a roster row with no brief file"
    make_project brief-missing
    add_ws WS01 ws01 "Do a thing" pending "src/a.md"

    # WHEN spawn runs
    run_fleet spawn WS01

    # THEN it refuses with the data-error code
    assert_equals "65" "$FLEET_RC" "spawn without brief exits 65"
    assert_contains "$FLEET_OUT" "brief" "error names the missing brief"
}

# CFN_PATCH_WS1210: a lane without claims could never commit and stalled with
# "unknown workstream" or an empty claims.txt. Every launch path refuses it;
# FLEET_SPAWN_ALLOW_NO_CLAIMS=1 is the opt-out for read-only (reviewer) lanes.
test_spawn_refuses_row_without_claims_local() {
    log_step "GIVEN a pending local row with no claims, WHEN spawn --no-tmux"
    make_project spawn-noclaims
    echo "Review brief" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Read-only review" pending ""
    run_fleet spawn WS01 --no-tmux
    assert_equals "65" "$FLEET_RC" "no-claims spawn exits 65"
    assert_contains "$FLEET_OUT" "no claims" "message says the row has no claims"
    assert_equals "pending" "$(roster_field WS01 status)" "row stays pending"

    log_step "WHEN FLEET_SPAWN_ALLOW_NO_CLAIMS=1, THEN the read-only lane spawns"
    FLEET_SPAWN_ALLOW_NO_CLAIMS=1 run_fleet spawn WS01 --no-tmux
    assert_equals "0" "$FLEET_RC" "opt-out spawn exits 0"
    assert_equals "started" "$(roster_field WS01 status)" "opt-out row started"
}

test_spawn_dry_run_main_mode() {
    log_step "GIVEN a brief and pending row, WHEN spawn --dry-run in main mode"
    make_project spawn-dry
    echo "Do the login form" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Build login form" pending "src/a.md"
    run_fleet spawn WS01 --dry-run

    assert_equals "0" "$FLEET_RC" "dry-run exits 0"
    assert_contains "$FLEET_OUT" "PLAN spawn WS01 name=ws01" "plan names the session"
    assert_contains "$FLEET_OUT" "cwd=$PROJ" "main-mode session cwd is repo root"
    assert_contains "$FLEET_OUT" "brief=$RUN_DIR/briefs/WS01.md" "plan points at the brief"
    assert_dir_absent "$PROJ/.claude/worktrees/ws01" "dry-run creates no worktree"
    assert_equals "pending" "$(roster_field WS01 status)" "dry-run leaves status untouched"
    assert_equals "0" "$(roster_field WS01 heartbeat)" "dry-run leaves heartbeat untouched"
}

test_spawn_dry_run_worktree_mode() {
    log_step "GIVEN FLEET_WORKTREE=on, WHEN spawn --dry-run"
    make_project spawn-dry-wt
    printf 'FLEET_WORKTREE=on\nFLEET_DB=none\n' > "$RUN_DIR/fleet.env"
    echo "Worktree brief" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Isolated work" pending "src/a.md"
    run_fleet spawn WS01 --dry-run

    assert_equals "0" "$FLEET_RC" "worktree dry-run exits 0"
    assert_contains "$FLEET_OUT" "branch=fleet/WS01" "plan names the worktree branch"
    assert_contains "$FLEET_OUT" "path=$PROJ/.claude/worktrees/ws01" "plan names the worktree path"
    assert_contains "$FLEET_OUT" "cwd=$PROJ/.claude/worktrees/ws01" "session cwd planned as the worktree"
    assert_dir_absent "$PROJ/.claude/worktrees/ws01" "dry-run did not create the worktree"
}

test_spawn_no_tmux_main_marks_started() {
    log_step "GIVEN main mode, WHEN spawn --no-tmux"
    make_project spawn-main
    echo "Main brief" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "In-place work" pending "src/a.md"
    run_fleet spawn WS01 --no-tmux

    assert_equals "0" "$FLEET_RC" "no-tmux spawn exits 0"
    # Dedicated socket per run (handoff decision): every tmux line carries -L
    # fleet-<slug>, so the launch command substring now sits behind the -L flag.
    assert_contains "$FLEET_OUT" "-L fleet-spawn-main new-session -d -s ws01 -c $PROJ" "echoes copy-paste launch command on the run's socket"
    assert_contains "$FLEET_OUT" "send-keys -t ws01" "echoes brief delivery command"
    assert_equals "started" "$(roster_field WS01 status)" "status set to started"
    local hb
    hb=$(roster_field WS01 heartbeat)
    assert_success "heartbeat stamped to now" test "$hb" -gt 0
    assert_success "no-tmux spawn never writes a spawning marker" test ! -e "$RUN_DIR/.spawning"
}

test_spawn_spares_named_without_brief() {
    log_step "GIVEN --spares 2, WHEN spawn --no-tmux"
    make_project spawn-xtras
    echo "Spare brief" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    run_fleet spawn WS01 --spares 2 --no-tmux

    assert_equals "0" "$FLEET_RC" "spawn with spares exits 0"
    local spare_out
    spare_out=$(grep -F -- '-spare' <<<"$FLEET_OUT" || true)
    assert_contains "$spare_out" "ws01-spare1" "first spare named <name>-spare1"
    assert_contains "$spare_out" "ws01-spare2" "second spare named <name>-spare2"
    # Spares are launched to the banner (pane command via send-keys) but never
    # get the thin prompt; the prompt is the only line carrying the brief path.
    assert_not_contains "$spare_out" "and start" "spares get no thin prompt (no brief text)"
}

test_spawn_worktree_no_tmux_creates_worktree() {
    log_step "GIVEN FLEET_WORKTREE=on, WHEN spawn --no-tmux (real git)"
    make_project spawn-wt
    printf 'FLEET_WORKTREE=on\nFLEET_DB=none\n' > "$RUN_DIR/fleet.env"
    echo "Worktree brief" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Isolated work" pending "src/a.md"
    run_fleet spawn WS01 --no-tmux

    assert_equals "0" "$FLEET_RC" "worktree spawn exits 0"
    assert_dir_exists "$PROJ/.claude/worktrees/ws01" "worktree created at .claude/worktrees/<ws-lower>"
    assert_success "branch fleet/WS01 exists" git -C "$PROJ" rev-parse --verify --quiet refs/heads/fleet/WS01
    assert_contains "$FLEET_OUT" "-L fleet-spawn-wt new-session -d -s ws01 -c $PROJ/.claude/worktrees/ws01" "session cwd is the worktree"
    assert_equals "started" "$(roster_field WS01 status)" "status set to started"
}

# ============================================================================
# spawn :: engines (planning/HANDOFF_cfn-fleet-engines.md, cases 2,3,5,6,7,8,9)
# ============================================================================

test_spawn_dry_run_engine_plan() {
    # Case 2: PLAN engine carries set/unset NAME lists, never values.
    log_step "GIVEN each engine, WHEN spawn --dry-run"
    make_engine_project dry-eng
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"

    run_fleet spawn WS01 --dry-run --engine glm
    assert_equals "0" "$FLEET_RC" "dry-run with --engine glm exits 0"
    assert_contains "$FLEET_OUT" "PLAN engine WS01 engine=glm bin=\$HOME/.claude/cfn-scripts/zai-fence.sh " "engine plan names ws and the fence wrapper bin"
    assert_contains "$FLEET_OUT" \
        "set=ANTHROPIC_BASE_URL,ANTHROPIC_AUTH_TOKEN,CLAUDE_CODE_DISABLE_UNKNOWN_MODEL_WINDOW_ENFORCEMENT,CFN_ROLE unset=" \
        "glm set list is NAMES only"
    assert_contains "$FLEET_OUT" \
        "unset=ANTHROPIC_API_KEY,ANTHROPIC_DEFAULT_SONNET_MODEL,ANTHROPIC_DEFAULT_OPUS_MODEL,ANTHROPIC_DEFAULT_HAIKU_MODEL,ANTHROPIC_DEFAULT_FABLE_MODEL" \
        "glm unset list is NAMES only"
    assert_not_contains "$FLEET_OUT" "api.z.ai" "no endpoint value on the plan"
    assert_not_contains "$FLEET_OUT" "FLEET_ZAI_TOKEN" "no source var name or value on the plan"
    assert_not_contains "$FLEET_OUT" "ENFORCEMENT=1" "no set value on the plan"
    assert_contains "$FLEET_OUT" "PLAN spawn WS01 name=ws01" "existing PLAN spawn line kept"

    run_fleet spawn WS01 --dry-run --engine claude-sub
    assert_equals "0" "$FLEET_RC" "dry-run with --engine claude-sub exits 0"
    assert_contains "$FLEET_OUT" \
        "PLAN engine WS01 engine=claude-sub bin=claude set=CFN_ROLE unset=ANTHROPIC_AUTH_TOKEN,ANTHROPIC_API_KEY,ANTHROPIC_BASE_URL,ANTHROPIC_DEFAULT_SONNET_MODEL,ANTHROPIC_DEFAULT_OPUS_MODEL,ANTHROPIC_DEFAULT_HAIKU_MODEL,ANTHROPIC_DEFAULT_FABLE_MODEL" \
        "claude-sub plan: only the worker marker set, every relay var unset"

    run_fleet spawn WS01 --dry-run --engine codex
    assert_equals "0" "$FLEET_RC" "dry-run with --engine codex exits 0"
    assert_contains "$FLEET_OUT" "PLAN engine WS01 engine=codex bin=codex set= unset=OPENAI_API_KEY" \
        "codex plan unsets the API key"

    # Precedence: roster column > FLEET_DEFAULT_ENGINE when no --engine flag.
    fixture_set WS01 engine codex
    run_fleet spawn WS01 --dry-run
    assert_contains "$FLEET_OUT" "PLAN engine WS01 engine=codex" "roster engine column drives the plan"
    fixture_set WS01 engine ""
    printf 'FLEET_DEFAULT_ENGINE=glm\n' >> "$RUN_DIR/fleet.env"
    run_fleet spawn WS01 --dry-run
    assert_contains "$FLEET_OUT" "PLAN engine WS01 engine=glm" "FLEET_DEFAULT_ENGINE fills the empty column"

    run_fleet spawn WS01 --engine nope --dry-run
    assert_equals "65" "$FLEET_RC" "unknown engine exits 65"
    assert_contains "$FLEET_OUT" "nope" "refusal names the engine"
}

test_spawn_roster_without_engine_column_uses_default() {
    # Pre-engine rosters (10 columns) must read as claude-sub, not crash.
    log_step "GIVEN a legacy roster without the engine column, WHEN spawn --dry-run"
    make_project legacy-dry 1
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    printf 'WS01\tws01\tWork\tpending\tsrc/a.md\t\t\t\t0\t\n' >> "$RUN_DIR/roster.tsv"

    run_fleet spawn WS01 --dry-run
    assert_equals "0" "$FLEET_RC" "legacy roster spawns (dry) without error"
    assert_contains "$FLEET_OUT" "PLAN engine WS01 engine=claude-sub" "missing engine column reads claude-sub"
}

test_spawn_real_tmux_engine_env_and_pane_command() {
    # Case 3 + BUG key-in-argv: set-vars never ride `new-session -e` (the
    # tmux server keeps that argv for its lifetime and every process on the
    # Mac can read it with ps). They go in a 0600 file the pane sources and
    # deletes before exec.
    log_step "GIVEN FLEET_ZAI_TOKEN in the master shell, WHEN spawn --engine glm"
    make_engine_project eng-glm
    echo "Glm brief" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Glm work" pending "src/a.md"
    capture_script 1 "glm-5.3-flash with high effort | API Usage Billing"

    export FLEET_ZAI_TOKEN=ztok_secret123
    local envtmp="$TMP_DIR/envtmp-glm"
    rm -rf "$envtmp"; mkdir -p "$envtmp"
    TMPDIR="$envtmp" run_fleet spawn WS01 --engine glm
    unset FLEET_ZAI_TOKEN

    assert_equals "0" "$FLEET_RC" "glm spawn via stub tmux exits 0"
    assert_contains "$FLEET_OUT" 'spawned WS01 engine=glm banner="glm-5.3-flash with high effort | API Usage Billing"' \
        "banner verified and reported"
    local ns
    ns=$(tmux_calls "new-session")
    assert_contains "$ns" "-L fleet-eng-glm new-session -d -s ws01 -c $PROJ" "launch runs on the run's dedicated socket"
    assert_contains "$(cat "$TMUX_LOG")" "new-session" "tmux log is populated (guards the next check against an empty read)"
    assert_not_contains "$(cat "$TMUX_LOG")" "ztok_secret123" "key-in-argv bug: token on no tmux command line"
    assert_not_contains "$ns" " -e " "key-in-argv bug: no env passed on new-session argv"
    # BUG truncated launch (f880ab87): the typed line grew past ~1024 bytes,
    # which a fresh pty silently drops on macOS, so `exec claude ...` was cut
    # off and the wrapped echo (" glm-5.3-flash --permi") false-matched the
    # banner. The typed line is now only `. '<dir>/launch'`.
    local typed envf sk
    typed=$(tmux_calls "send-keys -t ws01 -l" | head -1)
    envf=$(launch_file ws01)
    assert_success "truncated-launch bug: typed pane line stays short (<200 bytes; got ${#typed})" test "${#typed}" -lt 200
    assert_not_contains "$typed" "glm-5.3-flash" "truncated-launch bug: typed line never contains the banner text"
    assert_contains "$envf" "$envtmp/" "pane sources a launch script under TMPDIR"
    assert_equals "600" "$(stat -c %a "$envf" 2>/dev/null || stat -f %Lp "$envf" 2>/dev/null)" "launch script is owner-only (0600)"
    assert_equals "700" "$(stat -c %a "$(dirname "$envf")" 2>/dev/null || stat -f %Lp "$(dirname "$envf")" 2>/dev/null)" "launch dir is owner-only (0700)"
    sk=$(pane_text ws01)
    assert_contains "$sk" "ANTHROPIC_AUTH_TOKEN=ztok_secret123" "token resolved from master env into the file"
    assert_not_contains "$sk" "LANE_PREFLIGHT_REQUIRE_TARGET" "local lanes never get the remote-only target-dir requirement"
    assert_contains "$sk" "ANTHROPIC_BASE_URL=https://api.z.ai/api/anthropic" "endpoint in the file"
    assert_contains "$sk" "CLAUDE_CODE_DISABLE_UNKNOWN_MODEL_WINDOW_ENFORCEMENT=1" "flag set-var in the file"
    assert_contains "$sk" "rm -rf '$(dirname "$envf")'" "launch script deletes its dir before exec"
    # BUG inherited session env: clear the launcher's CLAUDECODE/CLAUDE_CODE_* first,
    # then export the engine's own set-vars so those survive.
    assert_success "inherited-env bug: launch script clears launcher vars before engine exports" \
        test "$(grep -n 'unset _cfn_v CLAUDECODE' "$envf" | cut -d: -f1)" -lt "$(grep -n 'CLAUDE_CODE_DISABLE_UNKNOWN_MODEL_WINDOW_ENFORCEMENT' "$envf" | cut -d: -f1)"
    assert_contains "$sk" "export FLEET_RUN_DIR=$RUN_DIR" "pane command exports FLEET_RUN_DIR"
    assert_contains "$sk" \
        "unset ANTHROPIC_API_KEY ANTHROPIC_DEFAULT_SONNET_MODEL ANTHROPIC_DEFAULT_OPUS_MODEL ANTHROPIC_DEFAULT_HAIKU_MODEL ANTHROPIC_DEFAULT_FABLE_MODEL" \
        "pane command unsets every relay var"
    assert_contains "$sk" "exec \$HOME/.claude/cfn-scripts/zai-fence.sh claude --model glm-5.3-flash --permission-mode bypassPermissions" \
        "pane command execs the engine with its args"
    # BUG launch-prompt contradiction (MDTWII WS327/329/331, 2026-10-13): "coordinate
    # only via roster files" overrode briefs that require a SendMessage on handoff.
    assert_not_contains "$sk" "coordinate only via roster files" "launch prompt no longer forbids messages"
    assert_contains "$sk" "read $RUN_DIR/briefs/WS01.md and start; coordinate as the brief says (roster files unless it asks for messages)" \
        "thin prompt sent after the banner, never the brief body"
    assert_contains "$sk" "source $SKILL_DIR/lib/heartbeat-ticker.sh" \
        "pane command sources the heartbeat-ticker lib"
    assert_contains "$sk" \
        "_fleet_tick_loop fleet-eng-glm ws01 WS01 $SKILL_DIR/lib/../cli/fleet $RUN_DIR 30" \
        "ticker loop baked with socket, session, ws, fleet CLI, run dir and the default 30s tick"
    assert_equals "1" "$(grep -ac 'and start' "$TMUX_LOG")" "thin prompt sent exactly once"
    assert_not_contains "$(tmux_calls)" "Down" "no trust keys when no trust prompt appeared"
    assert_equals "started" "$(roster_field WS01 status)" "banner match sets started"
    assert_success "heartbeat stamped to now" test "$(roster_field WS01 heartbeat)" -gt 0
    assert_equals "glm" "$(roster_field WS01 engine)" "resolved engine written to the roster column"
    assert_equals "0" "$(wc -l < "$ENGINE_LOG" | tr -d " ")" "engine stubs never executed locally"
    assert_equals "" "$(grep -rl ztok_secret123 "$RUN_DIR" 2>/dev/null || true)" "token never lands on disk in the run dir"
}

test_spawn_banner_timeout_stays_pending() {
    # Case 5: bash prompt forever -> 66, pending, pane lines printed, no prompt.
    log_step "GIVEN a pane that never shows the engine banner, WHEN spawn"
    make_engine_project eng-timeout
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "worker@fixture:~\$ "

    run_fleet spawn WS01
    assert_equals "66" "$FLEET_RC" "banner timeout exits 66"
    assert_contains "$FLEET_OUT" "worker@fixture" "last pane lines printed on timeout"
    assert_contains "$FLEET_OUT" "pending" "refusal says the row was left pending"
    assert_equals "pending" "$(roster_field WS01 status)" "status stays pending"
    assert_equals "0" "$(roster_field WS01 heartbeat)" "heartbeat untouched"
    assert_equals "" "$(roster_field WS01 engine)" "engine column left empty"
    assert_equals "0" "$(grep -ac 'and start' "$TMUX_LOG")" "no thin prompt before a verified banner"
    assert_equals "1" "$(grep -ac 'send-keys -t ws01 Enter' "$TMUX_LOG")" "only the pane-command Enter was sent"
    assert_success "spawning marker cleared after a failed spawn" test ! -e "$RUN_DIR/.spawning/WS01"
}

test_spawn_local_row_is_spawning_during_launch() {
    # MDTWII WS350 (2026-10-13): a backgrounded spawn looked dead while it
    # waited for the banner; a second spawn then hit "session already exists".
    log_step "GIVEN a local spawn waiting on the banner, THEN the row reads spawning with a live marker"
    make_engine_project eng-spawning
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "Sonnet 5 with high effort | Claude Team"
    local snap="$TMP_DIR/snap-spawning"
    rm -rf "$snap"; mkdir -p "$snap"
    FLEET_SNAP_DIR="$snap" run_fleet spawn WS01
    assert_equals "0" "$FLEET_RC" "spawn exits 0"
    assert_file_exists "$snap/roster.snap" "roster read mid-spawn"
    assert_equals "spawning" "$(awk -F'\t' 'NR>1 && $1=="WS01" { print $4 }' "$snap/roster.snap")" "status is spawning while the banner is awaited"
    assert_contains "$(cat "$snap/marker.snap")" "pid=" "marker records the spawning pid"
    assert_contains "$(cat "$snap/marker.snap")" "prev_status=pending" "marker records the previous status"
    assert_equals "started" "$(roster_field WS01 status)" "started after the banner"
    assert_success "marker cleared after success" test ! -e "$RUN_DIR/.spawning/WS01"
}

test_spawn_local_refuses_second_spawn_and_clears_stale_marker() {
    log_step "GIVEN a live marker, THEN spawn exits 66 without touching tmux; a dead-pid marker is cleared with a WARN"
    make_engine_project eng-second
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "Sonnet 5 with high effort | Claude Team"
    sleep 30 &
    local live=$!
    mkdir -p "$RUN_DIR/.spawning"
    printf 'pid=%s\nstarted=%s\nprev_status=pending\nprev_host=\n' "$live" "$(( $(date +%s) - 7 ))" > "$RUN_DIR/.spawning/WS01"
    fixture_set WS01 status spawning
    run_fleet spawn WS01
    kill "$live" 2>/dev/null || true
    wait "$live" 2>/dev/null || true
    assert_equals "66" "$FLEET_RC" "second spawn exits 66"
    assert_contains "$FLEET_OUT" "WS01 is already spawning (pid $live, started " "message names pid and age"
    assert_contains "$FLEET_OUT" "wait or kill it" "message says what to do"
    assert_equals "0" "$(grep -ac 'new-session' "$TMUX_LOG")" "tmux never touched"
    assert_equals "spawning" "$(roster_field WS01 status)" "first spawn's row left alone"

    ( exit 0 ) & local dead=$!
    wait "$dead" 2>/dev/null || true
    printf 'pid=%s\nstarted=%s\nprev_status=pending\nprev_host=\n' "$dead" "$(( $(date +%s) - 600 ))" > "$RUN_DIR/.spawning/WS01"
    run_fleet spawn WS01
    assert_equals "0" "$FLEET_RC" "stale marker does not block"
    assert_contains "$FLEET_OUT" "WARN spawn: stale spawning marker for WS01 (pid $dead is gone)" "stale marker WARN"
    assert_equals "started" "$(roster_field WS01 status)" "spawn proceeded to started"
}

test_spawn_banner_match_prompt_once_spares_silent() {
    # Case 6: banner match -> started + heartbeat, thin prompt exactly once,
    # spares launched to the banner but never prompted.
    log_step "GIVEN a clean claude-sub banner and --spares 1, WHEN spawn"
    make_engine_project eng-sub
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "Sonnet 5 with high effort | Claude Team"

    run_fleet spawn WS01 --spares 1
    assert_equals "0" "$FLEET_RC" "claude-sub spawn exits 0"
    assert_contains "$FLEET_OUT" 'spawned WS01 engine=claude-sub banner="Sonnet 5 with high effort | Claude Team"' \
        "banner line reported"
    assert_not_contains "$FLEET_OUT" "WARN tmux" "clean server env stays silent"
    assert_equals "started" "$(roster_field WS01 status)" "banner match sets started"
    assert_success "heartbeat stamped to now" test "$(roster_field WS01 heartbeat)" -gt 0
    assert_equals "1" "$(grep -ac 'and start' "$TMUX_LOG")" "thin prompt sent exactly once (main only)"
    local spare_lines
    spare_lines=$(tmux_calls "ws01-spare1")
    assert_contains "$spare_lines" "new-session -d -s ws01-spare1" "spare session launched"
    assert_contains "$(pane_text ws01-spare1)" "exec claude --model sonnet" "spare gets the same engine launch"
    assert_success "spare gets its own launch script (each deletes itself on use)" \
        test -n "$(launch_file ws01-spare1)" -a "$(launch_file ws01-spare1)" != "$(launch_file ws01)"
    assert_contains "$(pane_text ws01-spare1)" "unset ANTHROPIC_AUTH_TOKEN" "spare gets the same env hygiene"
    assert_not_contains "$spare_lines" "and start" "spare gets no prompt"
}

test_spawn_trust_prompt_claude() {
    # Case 7 (claude): trust text -> Down Enter sent; banner still verified.
    log_step "GIVEN claude's folder-trust prompt followed by the banner, WHEN spawn"
    make_engine_project eng-trust-claude
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "  Do you trust the files in this folder? No, exit"
    capture_script 2 "Sonnet 5 with high effort | Claude Team"

    run_fleet spawn WS01
    assert_equals "0" "$FLEET_RC" "spawn through the trust prompt exits 0"
    assert_contains "$(tmux_calls 'send-keys -t ws01 Down Enter')" "Down Enter" "claude trust keys sent once"
    assert_equals "2" "$(grep -ac 'send-keys -t ws01 Enter' "$TMUX_LOG")" \
        "Enters: pane command + thin prompt (trust rides the Down Enter line)"
    assert_equals "1" "$(grep -ac 'and start' "$TMUX_LOG")" "thin prompt still sent after trust handling"
    assert_equals "started" "$(roster_field WS01 status)" "banner verified after the trust keys"
}

test_spawn_trust_prompt_stale_text_claude_2_1_296() {
    # BUG stale trust text: Claude Code 2.1.296 prints "Is this a project you
    # created or one you trust?" / "Yes, I trust this folder", not the old
    # "Do you trust the files in this folder" the claude regex expects.
    log_step "GIVEN claude 2.1.296 trust wording then the banner, WHEN spawn (plain claude bin)"
    make_engine_project eng-trust-stale
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "  Is this a project you created or one you trust?  1. Yes, I trust this folder  2. No, exit"
    capture_script 2 "Sonnet 5 with high effort | Claude Team"

    run_fleet spawn WS01
    assert_equals "0" "$FLEET_RC" "stale trust text bug: spawn exits 0"
    assert_contains "$(tmux_calls 'send-keys -t ws01 Down Enter')" "Down Enter" \
        "stale trust text bug: 2.1.296 prompt gets trust keys (plain claude bin)"
}

test_spawn_waits_out_fence_scan() {
    # MDTWII field report 2026-11-16: zai-fence's secret scan of big opened
    # folders outlasts the banner timeout; spawn gave up mid-scan.
    log_step "GIVEN a pane showing 'zai-fence: checking' past the banner timeout, WHEN spawn"
    make_engine_project eng-fence-wait
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    local i
    for i in $(seq 1 30); do capture_script "$i" "zai-fence: checking /mnt/c/big for secret files..."; done
    capture_script 31 "Sonnet 5 with high effort | Claude Team"
    run_fleet spawn WS01
    assert_equals "0" "$FLEET_RC" "fence-wait bug: spawn waits while the fence is checking"
    assert_equals "started" "$(roster_field WS01 status)" "fence-wait bug: row reaches started"
}

test_spawn_dead_pane_shows_its_last_lines() {
    # A launch failure (fence refusal) must be visible: the pane's last lines
    # are printed and spawn exits non-zero.
    log_step "GIVEN a pane that dies with a zai-fence refusal before its banner, WHEN spawn"
    make_engine_project eng-dead-pane
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "zai-fence: refusing: /x/.git/hooks is a symlink; remove it and relaunch"
    FLEET_TMUX_PANE_DEAD=1 run_fleet spawn WS01
    assert_success "dead pane: spawn exits non-zero" test "$FLEET_RC" -ne 0
    assert_contains "$FLEET_OUT" "zai-fence: refusing" "dead pane: the fence's refusal is shown"
    assert_contains "$FLEET_OUT" "exited before its banner" "dead pane: spawn says the engine exited"
}

test_spawn_trust_prompt_wrapper_bin_zai_fence() {
    # BUG wrapper bin: bin=zai-fence.sh with args "claude ..." made trust_re
    # empty (exact-name case on bin), so the prompt was never answered.
    log_step "GIVEN a zai-fence.sh wrapper engine and the 2.1.296 trust wording, WHEN spawn --engine glm-fence"
    make_engine_project eng-trust-wrapper
    # the real lib/engines.sh reads the run-dir registry (falling back to the
    # shipped template), not the stub table: seed a run-dir copy, then add the
    # wrapper engine to it.
    [ -f "$RUN_DIR/engines.env" ] || cat "$SKILL_DIR/templates/engines.env" > "$RUN_DIR/engines.env"
    printf '%s\n' \
        'glm-fence | /fixture/home/.claude/cfn-scripts/zai-fence.sh | claude --model glm-5.3-flash --permission-mode bypassPermissions | | ANTHROPIC_API_KEY | Down,Enter | glm-5.3-flash' \
        >> "$RUN_DIR/engines.env"
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "  Is this a project you created or one you trust?  1. Yes, I trust this folder  2. No, exit"
    capture_script 2 "glm-5.3-flash with high effort | API Usage Billing"

    run_fleet spawn WS01 --engine glm-fence
    assert_equals "0" "$FLEET_RC" "wrapper bin bug: spawn exits 0"
    assert_contains "$(tmux_calls 'send-keys -t ws01 Down Enter')" "Down Enter" \
        "wrapper bin bug: zai-fence.sh wrapper sees through to claude trust regex"
}

test_spawn_survives_reader_closing_early() {
    # BUG SIGPIPE (MDTWII 2026-10-12): `fleet spawn WSxx 2>&1 | head -1` read
    # "Preparing worktree", head exited, and spawn's next write killed it with
    # SIGPIPE before the brief prompt step. Workers sat idle at an empty prompt.
    log_step "GIVEN an early warning line and a reader that stops after one line, WHEN spawn"
    make_engine_project eng-sigpipe
    # Any line before the banner reproduces it; a bad autosave knob prints one.
    printf 'FLEET_AUTOSAVE_SECS=garbage\n' >> "$RUN_DIR/fleet.env"
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "Sonnet 5 with high effort | Claude Team"

    run_fleet_head1 spawn WS01
    assert_contains "$FLEET_OUT" "WARN spawn: FLEET_AUTOSAVE_SECS" "reader got the early warning line and stopped"
    assert_equals "1" "$(grep -ac 'and start' "$TMUX_LOG")" "SIGPIPE bug: brief prompt still sent after the reader closed"
    assert_equals "started" "$(roster_field WS01 status)" "SIGPIPE bug: row reaches started"
}

test_spawn_trust_prompt_codex() {
    # Case 7 (codex): codex trust text -> Enter only.
    log_step "GIVEN codex's folder-trust prompt followed by the banner, WHEN spawn --engine codex"
    make_engine_project eng-trust-codex
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "Allow Codex to work in this folder? Yes/No"
    capture_script 2 "model: gpt-5.6-sol provider: openai"

    run_fleet spawn WS01 --engine codex
    assert_equals "0" "$FLEET_RC" "codex spawn through the trust prompt exits 0"
    assert_not_contains "$(tmux_calls)" "Down" "codex trust wants Enter only, no Down"
    assert_equals "3" "$(grep -ac 'send-keys -t ws01 Enter' "$TMUX_LOG")" \
        "Enters: pane command, trust confirm, thin prompt"
    assert_contains "$FLEET_OUT" 'spawned WS01 engine=codex banner="model: gpt-5.6-sol provider: openai"' \
        "codex banner verified"
}

test_spawn_codex_update_modal() {
    # codex-cli 0.153+ opens an update modal at startup ("Update available
    # ... Press enter to continue"); bare Enter picks "1. Update now" = a
    # surprise npm install -g. Spawn must dismiss with "2" (Skip) then Enter.
    # Live-measured 2026-09-10 on 0.153.4.
    log_step "GIVEN codex's update modal then the banner, WHEN spawn --engine codex"
    make_engine_project eng-codexmodal
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "  Update available! 0.153.4 -> 0.154.0"
    capture_script 2 "  2. Skip"
    capture_script 3 "Ask Codex to do anything"

    run_fleet spawn WS01 --engine codex
    assert_equals "0" "$FLEET_RC" "spawn through the update modal exits 0"
    assert_contains "$(tmux_calls 'send-keys -t ws01 -l 2')" "-l 2" "modal dismissed with literal 2 (Skip)"
    assert_contains "$FLEET_OUT" "Ask Codex" "banner verified past the modal"
    assert_equals "started" "$(roster_field WS01 status)" "row started after modal + banner"
}

# --- first-prompt landing (shared cfn-scripts/lib/tui-prompt.sh) ----------
# BUG glm-first-prompt-lost (2026-11-17): Claude Code 2.1.326's "Flicker-free
# output" opt-in modal draws "❯ 1. Yes, try it" after the banner. Fleet's ready
# check took that menu cursor for the input box, typed the thin prompt into the
# modal (lost), and reported the lane started. Now one shared helper dismisses
# the modal, and spawn fails loudly when the prompt never lands.
test_spawn_first_prompt_modal_then_lands() {
    log_step "GIVEN the flicker-free modal after the banner, WHEN spawn"
    make_engine_project eng-fpmodal
    printf 'FLEET_READY_TIMEOUT=3\n' >> "$RUN_DIR/fleet.env"
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    # the banner header stays on screen above the modal and the input box
    local banner="Sonnet 5 with high effort | Claude Team" modal
    modal=$(printf '%s\n  Flicker-free output: no more flashing\n  ❯ 1. Yes, try it\n    2. Not now\n  Enter to confirm · Esc to cancel' "$banner")
    capture_script 1 "$banner"
    capture_script 2 "$modal"
    capture_script 3 "$modal"
    capture_script 4 "$(printf '%s\n❯' "$banner")"

    FLEET_SUBMIT_SETTLE=0 FLEET_SUBMIT_VERIFY=1 run_fleet spawn WS01
    assert_equals "0" "$FLEET_RC" "spawn through the flicker-free modal exits 0"
    local esc_n prompt_n
    esc_n=$(grep -an 'send-keys -t ws01 Escape' "$TMUX_LOG" | head -1 | cut -d: -f1 || true)
    prompt_n=$(grep -an 'send-keys -t ws01 -l' "$TMUX_LOG" | grep -v cfn-spawn-launch | head -1 | cut -d: -f1 || true)
    assert_success "glm-first-prompt-lost bug: modal dismissed with Escape (line ${esc_n:-none}) before the prompt is typed (line ${prompt_n:-none})" \
        test -n "$esc_n" -a -n "$prompt_n" -a "${esc_n:-0}" -lt "${prompt_n:-0}"
    assert_equals "started" "$(roster_field WS01 status)" "row started once the prompt landed"
}

test_spawn_first_prompt_never_lands_fails_loudly() {
    log_step "GIVEN a TUI that swallows the first prompt, WHEN spawn"
    make_engine_project eng-fplost
    printf 'FLEET_READY_TIMEOUT=1\n' >> "$RUN_DIR/fleet.env"
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "Sonnet 5 with high effort | Claude Team"
    capture_script 2 "$(printf 'Sonnet 5 with high effort | Claude Team\n❯')"

    FLEET_STUB_SWALLOW=1 FLEET_SUBMIT_SETTLE=0 FLEET_SUBMIT_VERIFY=1 run_fleet spawn WS01
    assert_success "lost first prompt fails the spawn (rc=$FLEET_RC)" test "$FLEET_RC" -ne 0
    assert_contains "$FLEET_OUT" "WS01" "failure names the lane"
    assert_contains "$FLEET_OUT" "first prompt did not land" "failure says the prompt did not land"
    assert_equals "pending" "$(roster_field WS01 status)" "row restored to pending, never started"
    assert_not_contains "$(tmux_calls 'kill-session')" "ws01" "session kept alive for inspection"
}

test_spawn_first_prompt_normal_start() {
    log_step "GIVEN a plain input box after the banner, WHEN spawn"
    make_engine_project eng-fpnormal
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "Sonnet 5 with high effort | Claude Team"
    capture_script 2 "$(printf 'Sonnet 5 with high effort | Claude Team\n❯')"

    FLEET_SUBMIT_SETTLE=0 FLEET_SUBMIT_VERIFY=1 run_fleet spawn WS01
    assert_equals "0" "$FLEET_RC" "normal start exits 0"
    assert_not_contains "$(tmux_calls)" "Escape" "no Escape without a modal"
    assert_equals "2" "$(grep -ac 'send-keys -t ws01 Enter' "$TMUX_LOG")" "one Enter for the launch, one for the landed prompt"
    assert_equals "started" "$(roster_field WS01 status)" "row started"
}

test_spawn_no_trust_text_sends_no_keys() {
    # Case 7 (negative): no prompt text -> no trust keys at all.
    log_step "GIVEN a pane that goes straight to the banner, WHEN spawn"
    make_engine_project eng-notrust
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "Sonnet 5 with high effort | Claude Team"

    run_fleet spawn WS01
    assert_equals "0" "$FLEET_RC" "spawn exits 0"
    assert_not_contains "$(tmux_calls)" "Down" "no trust keys when the prompt never appears"
    assert_equals "2" "$(grep -ac 'send-keys -t ws01 Enter' "$TMUX_LOG")" \
        "only pane-command and thin-prompt Enters"
}

test_spawn_codex_flag_gate() {
    # Codex delegation gate (global CLAUDE.md): the codex engine may only
    # run in projects whose CLAUDE.md carries a literal codex=true line.
    # Applies however the engine was chosen: --engine flag, roster column,
    # or FLEET_DEFAULT_ENGINE (the guard runs after engine resolution).
    log_step "GIVEN a project with no CLAUDE.md, WHEN spawning codex"
    make_engine_project eng-codexflag
    rm -f "$PROJ/CLAUDE.md"
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "model: gpt-5.6-sol provider: openai"

    run_fleet spawn WS01 --engine codex
    assert_equals "66" "$FLEET_RC" "codex without codex=true refuses spawn"
    assert_contains "$FLEET_OUT" "codex=true" "refusal names the gate"
    assert_equals "pending" "$(roster_field WS01 status)" "refusal leaves the row pending"
    assert_not_contains "$(tmux_calls)" "new-session" "no session launched on refusal"

    log_step "GIVEN CLAUDE.md with a literal codex=true line, WHEN spawning codex"
    printf '# project\n\ncodex=true\n' > "$PROJ/CLAUDE.md"
    run_fleet spawn WS01 --engine codex
    assert_equals "0" "$FLEET_RC" "codex=true passes the gate"
    assert_contains "$FLEET_OUT" "engine=codex" "spawn proceeds"
}

test_spawn_codex_billing_guard() {
    # Case 8: a set OPENAI_API_KEY silently bills the API. The default codex
    # registry unsets it in the pane (proceeds); an engine whose unset list
    # dropped it must refuse.
    log_step "GIVEN OPENAI_API_KEY set in the master env, WHEN spawning default codex"
    make_engine_project eng-billing
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "model: gpt-5.6-sol provider: openai"

    export OPENAI_API_KEY=sk-live-999
    run_fleet spawn WS01 --engine codex
    unset OPENAI_API_KEY
    assert_equals "0" "$FLEET_RC" "key covered by the engine unset list: proceeds"
    assert_contains "$(pane_text ws01)" "unset OPENAI_API_KEY" "pane command unsets the key"

    log_step "GIVEN a codex engine whose unset list dropped OPENAI_API_KEY, WHEN spawning"
    make_engine_project eng-billing-refuse
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    local noset="$TMP_DIR/stub-engines-codex-nounset.sh"
    {
        cat "$TMP_DIR/stub-engines.sh"
        cat <<'PATCH'

# billing-guard fixture: codex that no longer unsets OPENAI_API_KEY
fleet_engine_get() {
    if [ "$1" = "unset" ] && [ "$2" = "codex" ]; then :; else _fleet_engine_field "$@"; fi
}
PATCH
    } > "$noset"
    export FLEET_TEST_ENGINES_SH="$noset"
    export OPENAI_API_KEY=sk-live-999
    run_fleet spawn WS01 --engine codex
    unset OPENAI_API_KEY FLEET_TEST_ENGINES_SH
    assert_equals "66" "$FLEET_RC" "uncovered API key refuses spawn"
    assert_contains "$FLEET_OUT" "OPENAI_API_KEY" "refusal names the key"
    assert_equals "pending" "$(roster_field WS01 status)" "refusal leaves the row pending"

    log_step "GIVEN ~/.codex/auth.json auth_mode != chatgpt, WHEN spawning codex"
    make_engine_project eng-authwarn
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "model: gpt-5.6-sol provider: openai"
    printf '{"auth_mode":"apikey","OPENAI_API_KEY":"x"}\n' > "$TMP_DIR/home/.codex/auth.json"
    run_fleet spawn WS01 --engine codex
    assert_equals "0" "$FLEET_RC" "auth-mode mismatch warns, does not refuse"
    assert_contains "$FLEET_OUT" "auth_mode" "warn names the auth mode problem"
}

test_spawn_claude_sub_warns_on_armed_settings() {
    # claude-sub extra: armed (no _ prefix) ANTHROPIC_* keys in the target
    # repo's settings files apply at startup regardless of the pane env.
    log_step "GIVEN the repo arms ANTHROPIC_BASE_URL in settings.local.json, WHEN spawning claude-sub"
    make_engine_project eng-armed
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "Sonnet 5 with high effort | Claude Team"
    mkdir -p "$PROJ/.claude"
    cat > "$PROJ/.claude/settings.local.json" <<'JSON'
{
  "env": {
    "ANTHROPIC_BASE_URL": "https://relay.example"
  }
}
JSON
    run_fleet spawn WS01
    assert_equals "0" "$FLEET_RC" "warn only: spawn proceeds"
    assert_contains "$FLEET_OUT" "ANTHROPIC_BASE_URL" "warn names the armed var"
    assert_contains "$FLEET_OUT" "settings.local.json:3" "warn cites file:line"

    log_step "GIVEN the same key disarmed with a _ prefix, WHEN spawning"
    cat > "$PROJ/.claude/settings.local.json" <<'JSON'
{
  "env": {
    "_ANTHROPIC_BASE_URL": "https://relay.example"
  }
}
JSON
    run_fleet spawn WS01 --engine claude-sub
    assert_equals "0" "$FLEET_RC" "disarmed-key spawn exits 0"
    assert_not_contains "$FLEET_OUT" "WARN claude" "disarmed key does not warn"
}

test_spawn_warns_on_dirty_tmux_server_env() {
    # Handoff section 4: warn (never fail) when the target server's global env
    # carries inherited ANTHROPIC_*/OPENAI_* vars.
    log_step "GIVEN the tmux server global env carries a relay var, WHEN spawn"
    make_engine_project eng-serverenv
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "Sonnet 5 with high effort | Claude Team"
    printf 'ANTHROPIC_AUTH_TOKEN=relay-token\nPATH=/usr/bin\n' > "$CAPTURE_DIR/server.env"

    run_fleet spawn WS01
    assert_equals "0" "$FLEET_RC" "server-env check is warn only"
    assert_contains "$FLEET_OUT" "ANTHROPIC_AUTH_TOKEN" "warn names the inherited var"
    assert_contains "$FLEET_OUT" "set-environment -gu ANTHROPIC_AUTH_TOKEN" "warn suggests the clearing command"

    log_step "GIVEN a clean server env, WHEN spawning again"
    : > "$CAPTURE_DIR/server.env"
    run_fleet spawn WS01
    assert_equals "0" "$FLEET_RC" "clean-server spawn exits 0"
    assert_not_contains "$FLEET_OUT" "WARN tmux" "clean server stays silent"
}

test_spawn_missing_source_var_blocks_before_tmux() {
    # Flow-order guard: resolution (66 on missing $SOURCE_VAR) happens before
    # any tmux call and before worktree creation; the roster stays pending.
    log_step "GIVEN FLEET_ZAI_TOKEN unset, WHEN spawning glm for real"
    make_engine_project eng-novar
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    unset FLEET_ZAI_TOKEN

    run_fleet spawn WS01 --engine glm
    assert_equals "66" "$FLEET_RC" "missing source var exits 66"
    assert_contains "$FLEET_OUT" "FLEET_ZAI_TOKEN" "refusal names the variable"
    assert_equals "pending" "$(roster_field WS01 status)" "roster stays pending"
    assert_equals "0" "$(wc -l < "$TMUX_LOG" | tr -d " ")" "no tmux call was made"
    assert_dir_absent "$PROJ/.claude/worktrees/ws01" "no worktree created either"
}

test_spawn_no_tmux_prints_var_references() {
    # Case 9: paste-safe output. Values are replaced by $SOURCE_VAR references;
    # the resolved token must not leak into stdout or the run dir.
    log_step "GIVEN FLEET_ZAI_TOKEN in the master shell, WHEN spawn --no-tmux --engine glm"
    make_engine_project eng-notmux
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    export FLEET_ZAI_TOKEN=ztok_secret123
    run_fleet spawn WS01 --no-tmux --engine glm
    unset FLEET_ZAI_TOKEN

    assert_equals "0" "$FLEET_RC" "no-tmux spawn exits 0"
    assert_not_contains "$FLEET_OUT" '-e "ANTHROPIC_AUTH_TOKEN' "key-in-argv bug: pasted new-session never carries the token"
    assert_contains "$FLEET_OUT" "read -rs ANTHROPIC_AUTH_TOKEN" "pane prompts silently for the token instead"
    assert_contains "$FLEET_OUT" '$FLEET_ZAI_TOKEN' "printout names the source var to paste"
    assert_contains "$FLEET_OUT" '-e "ANTHROPIC_BASE_URL=https://api.z.ai/api/anthropic"' "literal values printed as-is"
    assert_contains "$FLEET_OUT" "unset ANTHROPIC_API_KEY" "pane-command line shows the unset list"
    assert_contains "$FLEET_OUT" "read $RUN_DIR/briefs/WS01.md and start" "thin prompt line printed for manual paste"
    assert_not_contains "$FLEET_OUT" "ztok_secret123" "resolved token never printed"
    assert_equals "" "$(grep -rl ztok_secret123 "$RUN_DIR" 2>/dev/null || true)" "resolved token never written to the run dir"
    assert_equals "started" "$(roster_field WS01 status)" "manual launch still marks the row started"
}

test_spawn_socket_default_and_override() {
    # Dedicated-socket decision: FLEET_TMUX_SOCKET=fleet-<slug> default,
    # fleet.env override wins. Every tmux line carries -L.
    log_step "GIVEN no FLEET_TMUX_SOCKET in fleet.env, WHEN spawn --no-tmux"
    make_engine_project eng-sock
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"

    run_fleet spawn WS01 --no-tmux
    assert_contains "$FLEET_OUT" "tmux -L fleet-eng-sock new-session" "default socket is fleet-<slug>"

    printf 'FLEET_TMUX_SOCKET=fleet-custom\n' >> "$RUN_DIR/fleet.env"
    run_fleet spawn WS01 --no-tmux
    assert_contains "$FLEET_OUT" "tmux -L fleet-custom new-session" "fleet.env socket override wins"
}

test_spawn_ticker_knob_and_hostile_ws_guard() {
    # Ticker knob: FLEET_TICK_SECS=7 bakes 7 as the tick interval; =off strips
    # the whole ticker segment (no lib source, no loop call). Hostile ws id:
    # the id is baked unquoted into the pane shell string, so it must die 64
    # before anything is composed into a pane.
    log_step "GIVEN FLEET_TICK_SECS=7, WHEN spawn via stub tmux"
    make_engine_project eng-tick7
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "Sonnet 5 with high effort | Claude Team"

    export FLEET_TICK_SECS=7
    run_fleet spawn WS01
    unset FLEET_TICK_SECS
    assert_equals "0" "$FLEET_RC" "spawn with FLEET_TICK_SECS=7 exits 0"
    local sk
    sk=$(pane_text ws01)
    assert_contains "$sk" \
        "_fleet_tick_loop fleet-eng-tick7 ws01 WS01 $SKILL_DIR/lib/../cli/fleet $RUN_DIR 7" \
        "FLEET_TICK_SECS=7 bakes 7 as the tick interval"

    log_step "GIVEN FLEET_TICK_SECS=off, WHEN spawn via stub tmux"
    make_engine_project eng-tickoff
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "Sonnet 5 with high effort | Claude Team"

    export FLEET_TICK_SECS=off
    run_fleet spawn WS01
    unset FLEET_TICK_SECS
    assert_equals "0" "$FLEET_RC" "spawn with FLEET_TICK_SECS=off exits 0"
    sk=$(pane_text ws01)
    assert_contains "$sk" "exec " "pane text was read (guards the absence checks below)"
    assert_not_contains "$sk" "_fleet_tick_loop" "off removes the ticker loop call"
    assert_not_contains "$sk" "heartbeat-ticker.sh" "off removes the ticker lib source"
    assert_contains "$sk" "exec claude" "off keeps the plain engine pane command"

    log_step "GIVEN a hostile ws id, WHEN spawn"
    make_engine_project eng-tickevil
    echo "b" > "$RUN_DIR/briefs/a;evil.md"
    add_ws "a;evil" a-evil "Work" pending "src/a.md"

    run_fleet spawn "a;evil"
    assert_equals "64" "$FLEET_RC" "hostile ws id exits 64"
    assert_contains "$FLEET_OUT" "invalid workstream id" "refusal names the ws guard"
    assert_not_contains "$(tmux_calls)" "new-session" "no pane composed for a hostile ws id"
    assert_equals "pending" "$(roster_field 'a;evil' status)" "hostile ws row stays pending"
}

# ============================================================================
# heartbeat ticker (lib/heartbeat-ticker.sh): activity-gated sidecar unit tests
# Sourced directly like the cmd files. _fleet_tick_once reads
# FLEET_TICK_FLEET_CLI + FLEET_RUN_DIR from the env and captures the pane via
# the same stub tmux the spawn tests use ($FLEET_CAPTURE_DIR, Nth call replays
# N.txt). The spy CLI logs every beat, then delegates to the REAL cli/fleet so
# the roster heartbeat stamp exercises the production heartbeat command.
# ============================================================================
make_ticker_fixture() { # $1 = slug: run dir, scripted captures, spy fleet CLI
    local slug="$1"
    make_project "$slug"
    add_ws WS01 ws01 "Work" working "src/a.md"
    CAPTURE_DIR="$TMP_DIR/capture-$slug"
    rm -rf "$CAPTURE_DIR"
    mkdir -p "$CAPTURE_DIR"
    SPY_LOG="$TMP_DIR/tick-beats-$slug.log"
    : > "$SPY_LOG"
    cat > "$TMP_DIR/spy-fleet.sh" <<STUB
#!/usr/bin/env bash
printf 'beat %s\n' "\$*" >> "$SPY_LOG"
exec "$SKILL_DIR/cli/fleet" "\$@"
STUB
    chmod +x "$TMP_DIR/spy-fleet.sh"
}

tick_beats() { grep -ac 'beat heartbeat WS01' "$SPY_LOG" || true; }

tick_once_fixture() { # SOCKET WS: one _fleet_tick_once call on the stub PATH
    PATH="$TMP_DIR/bin:$PATH" FLEET_RUN_DIR="$RUN_DIR" \
        FLEET_TICK_FLEET_CLI="$TMP_DIR/spy-fleet.sh" FLEET_CAPTURE_DIR="$CAPTURE_DIR" \
        _fleet_tick_once "$1" ws01 WS01
}

test_ticker_beats_on_visible_content_change() {
    log_step "GIVEN the ticker lib, WHEN the pane's filtered visible output changes, THEN the heartbeat is stamped"
    make_ticker_fixture tick-beat
    # content A: a welcome line plus a spinner line (glyph, esc hint, elapsed
    # token all filter away, leaving "Deliberating" as the content).
    capture_script 1 "Welcome to Claude Code
✻ Deliberating (esc to interrupt · 11s)"
    # real content change: a new content line under the same spinner.
    capture_script 2 "Welcome to Claude Code
✻ Deliberating (esc to interrupt · 12s)
Wrote src/login.ts"

    # shellcheck disable=SC1091
    source "$SKILL_DIR/lib/heartbeat-ticker.sh"
    TICK_LAST_HASH=""
    tick_once_fixture fleet-tick-beat
    assert_equals "1" "$(tick_beats)" "first capture (content A) beats once"
    assert_success "roster heartbeat advanced by the real heartbeat command" \
        test "$(roster_field WS01 heartbeat)" -gt 0

    tick_once_fixture fleet-tick-beat
    assert_equals "2" "$(tick_beats)" "real content change beats again"
    TICK_LAST_HASH=""
}

test_ticker_spinner_only_diff_does_not_beat() {
    # Pins _fleet_tick_filter: braille frames, the star-family dingbats
    # (U+2722-274B: the frame advanced ✻ -> ✽) and elapsed tokens are
    # animation, not content; a capture differing only by them must hash
    # equal to the previous one and not beat.
    log_step "GIVEN a beat on content A, WHEN the next capture differs only by spinner glyphs and elapsed tokens, THEN no beat"
    make_ticker_fixture tick-spin
    capture_script 1 "Welcome to Claude Code
✻ Deliberating (esc to interrupt · 11s)"
    capture_script 2 "Welcome to Claude Code
✽ Deliberating (esc to interrupt · 12s)
⠋"

    # shellcheck disable=SC1091
    source "$SKILL_DIR/lib/heartbeat-ticker.sh"
    TICK_LAST_HASH=""
    tick_once_fixture fleet-tick-spin
    assert_equals "1" "$(tick_beats)" "content A beats once (seeds the tick hash)"

    tick_once_fixture fleet-tick-spin
    assert_equals "1" "$(tick_beats)" "spinner-only diff does not beat"
    TICK_LAST_HASH=""
}

test_ticker_empty_capture_skips() {
    log_step "GIVEN a capture that filters to empty, WHEN a tick runs, THEN it skips silently"
    make_ticker_fixture tick-empty
    : > "$CAPTURE_DIR/1.txt"

    # shellcheck disable=SC1091
    source "$SKILL_DIR/lib/heartbeat-ticker.sh"
    TICK_LAST_HASH=""
    local out
    out=$(tick_once_fixture fleet-tick-empty 2>&1)
    assert_equals "0" "$(tick_beats)" "empty capture beats nothing"
    assert_equals "" "$out" "empty-capture skip is silent"
    TICK_LAST_HASH=""
}

test_ticker_tmux_absent_skips_silently() {
    # Tooling tolerance (mirrors watch's missing-tmux rule): no tmux binary is
    # a skipped tick, never an error and never a beat.
    log_step "GIVEN no tmux binary on PATH, WHEN a tick runs, THEN rc 0, no output, no beat"
    make_ticker_fixture tick-notmux
    capture_script 1 "Welcome to Claude Code"
    mkdir -p "$TMP_DIR/bin-notmux"
    local b
    for b in awk basename cat date dirname grep head mv sed sort tr; do
        ln -sf "$(command -v "$b")" "$TMP_DIR/bin-notmux/$b"
    done

    # shellcheck disable=SC1091
    source "$SKILL_DIR/lib/heartbeat-ticker.sh"
    TICK_LAST_HASH=""
    local out rc=0
    out=$(PATH="$TMP_DIR/bin-notmux" FLEET_RUN_DIR="$RUN_DIR" \
        FLEET_TICK_FLEET_CLI="$TMP_DIR/spy-fleet.sh" FLEET_CAPTURE_DIR="$CAPTURE_DIR" \
        _fleet_tick_once fleet-tick-notmux ws01 WS01 2>&1) || rc=$?
    assert_equals "0" "$rc" "missing tmux returns 0"
    assert_equals "" "$out" "missing-tmux tick prints nothing"
    assert_equals "0" "$(tick_beats)" "missing-tmux tick beats nothing"
    TICK_LAST_HASH=""
}

# ============================================================================
# land
# ============================================================================
test_land_main_mode_clean() {
    log_step "GIVEN clean repo, WHEN land in main mode"
    make_project land-main
    add_ws WS01 ws01 "Work" working "src/a.md"
    run_fleet land WS01

    assert_equals "0" "$FLEET_RC" "land clean repo exits 0"
    assert_equals "landed" "$(roster_field WS01 status)" "status set to landed"
    local sha
    sha=$(git -C "$PROJ" rev-parse --short HEAD)
    assert_equals "$sha" "$(roster_field WS01 landed_sha)" "landed_sha recorded as HEAD"
    assert_contains "$FLEET_OUT" "$sha" "land echoes the sha"
}

test_land_main_mode_unclaimed_dirty_refused() {
    # Guard class this kills: unclaimed files swept into a workstream's landing
    # (FormField incident, run e59a7826).
    log_step "GIVEN an unclaimed dirty file, WHEN land in main mode"
    make_project land-dirty
    add_ws WS01 ws01 "Work" working "src/a.md"
    echo stray > "$PROJ/stray.txt"
    run_fleet land WS01

    assert_equals "66" "$FLEET_RC" "unclaimed dirty files exit 66"
    assert_contains "$FLEET_OUT" "stray.txt" "refusal lists the offending file"
    assert_equals "working" "$(roster_field WS01 status)" "status untouched on refusal"
}

test_land_main_mode_claimed_dirty_ok() {
    log_step "GIVEN a dirty file inside the WS's exact claim, WHEN land"
    make_project land-claimed
    add_ws WS01 ws01 "Work" working "src/a.md"
    add_ws WS02 ws02 "Docs work" working "docs"
    echo more >> "$PROJ/src/a.md"
    run_fleet land WS01

    assert_equals "0" "$FLEET_RC" "exact-claim dirty file does not block land"
    assert_equals "landed" "$(roster_field WS01 status)" "WS01 landed"
    assert_equals "working" "$(roster_field WS02 status)" "other row untouched"
}

test_land_main_mode_glob_claim() {
    log_step "GIVEN a glob claim (src/*) covering a new dirty file, WHEN land"
    make_project land-glob
    add_ws WS01 ws01 "Glob work" working "src/*"
    echo new > "$PROJ/src/new.md"
    run_fleet land WS01

    assert_equals "0" "$FLEET_RC" "glob claim (src/*) covers new dirty file in tree"
    assert_equals "landed" "$(roster_field WS01 status)" "WS01 landed"
}

test_land_worktree_ff() {
    log_step "GIVEN a worker commit on fleet/WS01 in a worktree, WHEN land (default ff)"
    _wt_fixture land-wt
    local branch_sha
    branch_sha=$(git -C "$PROJ" rev-parse fleet/WS01)
    run_fleet land WS01

    assert_equals "0" "$FLEET_RC" "worktree land exits 0"
    assert_dir_absent "$PROJ/.claude/worktrees/ws01" "worktree removed after land"
    assert_equals "$branch_sha" "$(git -C "$PROJ" rev-parse HEAD)" "ff-only merge moved main to branch tip"
    assert_equals "$(git -C "$PROJ" rev-parse --short HEAD)" "$(roster_field WS01 landed_sha)" "landed_sha recorded"
    assert_equals "landed" "$(roster_field WS01 status)" "status set to landed"
    assert_success "ff merge has a single parent" test "$(git -C "$PROJ" rev-list --parents -n 1 HEAD | wc -w)" -eq 2
}

test_land_worktree_no_ff() {
    log_step "GIVEN --no-ff, WHEN land"
    _wt_fixture land-wt-noff
    run_fleet land WS01 --no-ff

    assert_equals "0" "$FLEET_RC" "no-ff land exits 0"
    assert_success "merge commit has two parents" test "$(git -C "$PROJ" rev-list --parents -n 1 HEAD | wc -w)" -eq 3
    assert_dir_absent "$PROJ/.claude/worktrees/ws01" "worktree removed after no-ff merge"
    assert_equals "landed" "$(roster_field WS01 status)" "status set to landed"
}

test_land_worktree_dirty_refused() {
    log_step "GIVEN an uncommitted file left in the worktree, WHEN land"
    _wt_fixture land-wt-dirty
    echo "half done" > "$PROJ/.claude/worktrees/ws01/wip.md"
    run_fleet land WS01

    assert_equals "66" "$FLEET_RC" "dirty worktree refuses land"
    assert_dir_exists "$PROJ/.claude/worktrees/ws01" "worktree kept on refusal"
    assert_equals "started" "$(roster_field WS01 status)" "status untouched on refusal (spawn set started)"
}

test_land_residual_sweep_reports_addressed_files() {
    # Process change (fleet-nitpicky-fixes): landing a lane orphans later
    # residuals by design; the sweep surfaces handoffs/ files addressed to the
    # landed ws so the master dispatches or records them open.
    log_step "GIVEN handoffs/ files addressed to WS01, WHEN land"
    make_project land-residual
    add_ws WS01 ws01 "Work" working "src/a.md"
    echo "relay note" > "$RUN_DIR/handoffs/TO_WS01_note.md"
    echo "lowercase address" > "$RUN_DIR/handoffs/relays-from-ws01-quick.md"
    echo "other lane" > "$RUN_DIR/handoffs/TO_WS02_other.md"
    echo "authored here" > "$RUN_DIR/handoffs/NOTES-from-WS03.md"
    run_fleet land WS01

    assert_equals "0" "$FLEET_RC" "land with residuals still exits 0"
    assert_contains "$FLEET_OUT" "residual: TO_WS01_note.md (dispatch or record open)" \
        "sweep names the addressed file verbatim"
    assert_contains "$FLEET_OUT" "residual: relays-from-ws01-quick.md (dispatch or record open)" \
        "match is case-insensitive on the ws id"
    assert_not_contains "$FLEET_OUT" "TO_WS02_other.md" "files for other lanes are not reported"
    assert_not_contains "$FLEET_OUT" "NOTES-from-WS03.md" "files authored by other lanes are not reported"
    assert_equals "landed" "$(roster_field WS01 status)" "status set to landed"
}

test_land_residual_sweep_silent_without_matches() {
    log_step "GIVEN handoffs/ with no files addressed to the landed ws, WHEN land"
    make_project land-residual-none
    add_ws WS01 ws01 "Work" working "src/a.md"
    echo "other lane" > "$RUN_DIR/handoffs/TO_WS02_other.md"
    run_fleet land WS01

    assert_equals "0" "$FLEET_RC" "land exits 0"
    assert_not_contains "$FLEET_OUT" "residual:" "no residual line without matching handoffs"
    assert_contains "$FLEET_OUT" "landed WS01" "land output unchanged apart from the sweep"
}

test_land_residual_sweep_tolerates_unreadable_handoffs() {
    # Best-effort contract: a broken handoffs path can never fail the land.
    log_step "GIVEN handoffs/ unreadable (chmod 000), WHEN land"
    make_project land-residual-perm
    add_ws WS01 ws01 "Work" working "src/a.md"
    echo note > "$RUN_DIR/handoffs/TO_WS01_note.md"
    chmod 000 "$RUN_DIR/handoffs"
    run_fleet land WS01
    chmod 755 "$RUN_DIR/handoffs"

    assert_equals "0" "$FLEET_RC" "unreadable handoffs dir does not fail land"
    assert_equals "landed" "$(roster_field WS01 status)" "status set to landed"

    log_step "GIVEN handoffs replaced by a plain file, WHEN land"
    make_project land-residual-notdir
    add_ws WS01 ws01 "Work" working "src/a.md"
    rm -rf "$RUN_DIR/handoffs"
    printf 'not a dir\n' > "$RUN_DIR/handoffs"
    run_fleet land WS01

    assert_equals "0" "$FLEET_RC" "handoffs as a plain file does not fail land"
    assert_equals "landed" "$(roster_field WS01 status)" "status set to landed"
}

# ============================================================================
# handoff
# ============================================================================
test_handoff_fills_from_roster_and_git() {
    log_step "GIVEN a fully-populated roster row and dirty files, WHEN handoff"
    make_project handoff
    add_ws WS01 ws01 "Build the export API" working "src/a.md docs" "deadbee" "0042" "" "$(date +%s)" "waiting on schema review"
    echo "half" > "$PROJ/src/wip.txt"
    run_fleet handoff WS01

    assert_equals "0" "$FLEET_RC" "handoff exits 0"
    local f="$RUN_DIR/handoffs/HANDOFF_WS01.md"
    assert_file_exists "$f" "handoff file written to handoffs/HANDOFF_WSxx.md"
    local body
    body=$(<"$f")
    assert_contains "$body" "WS01" "ws id present"
    assert_contains "$body" "Build the export API" "task filled"
    assert_contains "$body" "src/a.md" "claims filled"
    assert_contains "$body" "deadbee" "landed_sha filled"
    assert_contains "$body" "0042" "migration_num filled"
    assert_contains "$body" "waiting on schema review" "notes filled"
    assert_contains "$body" "src/wip.txt" "dirty files listed"
}

# ============================================================================
# db
# ============================================================================
test_db_refuses_when_fleet_db_not_docker() {
    log_step "GIVEN FLEET_DB=none, WHEN db"
    make_project db-guard
    add_ws WS01 ws01 "Needs a db" working "src/a.md"
    run_fleet db WS01

    assert_equals "66" "$FLEET_RC" "db without FLEET_DB=docker exits 66"
    assert_contains "$FLEET_OUT" "FLEET_DB" "hint names the toggle"

    # data-error path is independent of the docker gate
    printf 'FLEET_DB=docker\n' > "$RUN_DIR/fleet.env"
    run_fleet db WS99
    assert_equals "65" "$FLEET_RC" "db for unknown ws exits 65"
}

test_db_docker_lifecycle() {
    if (( ! DOCKER_OK )); then
        log_info "SKIP db lifecycle: docker unavailable"
        return 0
    fi
    if ! docker image inspect postgres:16-alpine >/dev/null 2>&1; then
        log_info "SKIP db lifecycle: postgres:16-alpine image not present"
        return 0
    fi
    log_step "GIVEN FLEET_DB=docker, WHEN db then db-clean"
    make_project dblc
    printf 'FLEET_DB=docker\n' > "$RUN_DIR/fleet.env"
    add_ws WS01 ws01 "Needs a db" working "src/a.md"

    run_fleet db WS01
    assert_equals "0" "$FLEET_RC" "db provisions a container"
    assert_contains "$FLEET_OUT" "DATABASE_URL=postgres://fleet:fleet@127.0.0.1:" "echoes DATABASE_URL"
    local url
    url=$(roster_field WS01 scratch_db)
    assert_contains "$url" "postgres://fleet:fleet@127.0.0.1:" "scratch_db recorded in roster"
    assert_equals "dblc-ws01" "$(docker ps --format '{{.Names}}' --filter label=cfn-fleet=fleet-dblc | head -1)" "container named <slug>-<ws-lower>"
    DOCKER_CONTAINERS+=("$(docker ps -aq --filter label=cfn-fleet=fleet-dblc)")

    run_fleet db WS01
    assert_equals "0" "$FLEET_RC" "second db call exits 0"
    assert_contains "$FLEET_OUT" "DATABASE_URL=$url" "idempotent: echoes existing URL"
    assert_equals "1" "$(docker ps -aq --filter label=cfn-fleet=fleet-dblc | wc -l)" "no duplicate container"

    run_fleet db-clean
    assert_equals "0" "$FLEET_RC" "db-clean exits 0"
    assert_equals "0" "$(docker ps -aq --filter label=cfn-fleet=fleet-dblc | wc -l)" "db-clean removed the run's container"
    DOCKER_CONTAINERS=()

    run_fleet db-clean
    assert_contains "$FLEET_OUT" "no matching containers" "db-clean with nothing to do says so"

    # Regression: cleanup is not gated on the FLEET_DB provision flag (a fleet
    # switched back to FLEET_DB=none must still be able to reap its containers).
    printf 'FLEET_WORKTREE=off\nFLEET_DB=none\n' > "$RUN_DIR/fleet.env"
    run_fleet db-clean
    assert_equals "0" "$FLEET_RC" "db-clean works with FLEET_DB=none"
    assert_contains "$FLEET_OUT" "no matching containers" "db-clean under FLEET_DB=none finds nothing to reap"
}

# ============================================================================
# watch
# ============================================================================
test_watch_once_stale_and_not_stale() {
    log_step "GIVEN one 6-min-stale working row, one fresh started row, one pending, WHEN watch --once"
    make_project watch-stale
    local now
    now=$(date +%s)
    add_ws WS01 ws01 "Slow worker" working "src/a.md" "" "" "" "$((now - 360))"
    add_ws WS02 ws02 "Fresh worker" started "src/b.md" "" "" "" "$now"
    add_ws WS03 ws03 "Not picked up" pending "src/c.md"
    run_fleet watch --once

    assert_equals "0" "$FLEET_RC" "watch --once exits 0"
    assert_contains "$FLEET_OUT" "STALE WS01 6" "6-min heartbeat flagged STALE at default 5m (would not fire at the old 15m default)"
    assert_not_contains "$FLEET_OUT" "STALE WS02" "fresh heartbeat not stale"
    assert_not_contains "$FLEET_OUT" "STALE WS03" "pending row (heartbeat 0) never stale"
    assert_not_contains "$FLEET_OUT" "ALL-DONE" "running fleet emits no ALL-DONE"

    run_fleet watch --once --stale-min 30
    assert_not_contains "$FLEET_OUT" "STALE WS01" "--stale-min 30 hides 6-min heartbeat"
}

test_watch_once_dead() {
    log_step "GIVEN dead rows with fresh and ancient heartbeats, WHEN watch --once"
    make_project watch-dead
    add_ws WS03 ws03 "Crashed fresh" dead "src/a.md" "" "" "" "$(date +%s)"
    add_ws WS04 ws04 "Crashed long ago" dead "src/b.md" "" "" "" "12345"
    run_fleet watch --once

    assert_contains "$FLEET_OUT" "DEAD WS03" "dead row flagged DEAD"
    assert_contains "$FLEET_OUT" "DEAD WS04" "ancient dead row flagged DEAD not STALE"
    assert_not_contains "$FLEET_OUT" "STALE" "dead status never emits STALE"
}

test_watch_once_all_done() {
    log_step "GIVEN every row landed|done, WHEN watch --once"
    make_project watch-done
    add_ws WS01 ws01 "a" landed "src/a.md" "abc1234"
    # shellcheck disable=SC1010  # 'done' is a roster status value, not the keyword
    add_ws WS02 ws02 "b" done "src/b.md"
    run_fleet watch --once

    assert_contains "$FLEET_OUT" "ALL-DONE" "all landed|done emits ALL-DONE"
    assert_equals "0" "$FLEET_RC" "ALL-DONE exits 0"
}

# watch shares the released-status list with the claim check (FLEET_RELEASED_STATUSES):
# merged, skipped, superseded and abandoned rows are finished too.
test_watch_once_all_done_released_statuses() {
    log_step "GIVEN rows merged|skipped|superseded|abandoned, WHEN watch --once"
    make_project watch-released
    add_ws WS01 ws01 "a" merged "src/a.md"
    add_ws WS02 ws02 "b" skipped "src/b.md"
    add_ws WS03 ws03 "c" superseded "src/c.md"
    add_ws WS04 ws04 "d" abandoned "src/d.md"
    run_fleet watch --once
    assert_contains "$FLEET_OUT" "ALL-DONE" "released statuses count as finished"
}

test_watch_change_detection() {
    log_step "GIVEN a roster edited between --once scans, WHEN watch --once twice"
    make_project watch-change
    add_ws WS01 ws01 "Original task" working "src/a.md" "" "" "" "$(date +%s)"

    run_fleet watch --once
    assert_not_contains "$FLEET_OUT" "CHANGE" "baseline scan emits no CHANGE"

    fixture_set WS01 task "Revised task"
    run_fleet watch --once
    assert_contains "$FLEET_OUT" "CHANGE WS01 task" "field-level change reported"
    assert_not_contains "$FLEET_OUT" "CHANGE WS01 claims" "unchanged fields stay silent"

    run_fleet watch --once
    assert_not_contains "$FLEET_OUT" "CHANGE" "no phantom CHANGE on identical roster"
}

test_watch_heartbeat_only_diff_emits_no_change() {
    # The activity-gated ticker rewrites the heartbeat column every tick; a
    # heartbeat-only roster diff must stay silent (no CHANGE flood) while a
    # real field diff still emits, and the new value must still be recorded
    # in .watch.state for the next scan's diff.
    log_step "GIVEN a roster whose only diff between scans is the heartbeat column, WHEN watch --once twice"
    make_project watch-noise
    local now
    now=$(date +%s)
    add_ws WS01 ws01 "Ticker worker" working "src/a.md" "" "" "" "$((now - 60))"

    run_fleet watch --once
    assert_not_contains "$FLEET_OUT" "CHANGE" "baseline scan emits no CHANGE"

    fixture_set WS01 heartbeat "$now"
    run_fleet watch --once
    assert_not_contains "$FLEET_OUT" "CHANGE WS01 heartbeat" "heartbeat-only diff emits no CHANGE"
    assert_not_contains "$FLEET_OUT" "CHANGE" "no other field rides along"
    assert_not_contains "$FLEET_OUT" "STALE" "fresh heartbeat not stale"
    assert_success "new heartbeat value still recorded in .watch.state" \
        grep -qF "WS01|heartbeat"$'\t'"$now" "$RUN_DIR/.watch.state"

    fixture_set WS01 status blocked
    run_fleet watch --once
    assert_contains "$FLEET_OUT" "CHANGE WS01 status" "status diff still emits CHANGE"
}

# --- watch :: dead-pane detection (engine rewrite: spawn's exec makes the pane
# die with the engine, so a gone tmux session means the worker is gone even
# while its heartbeat looks fresh) -------------------------------------------

test_watch_dead_pane_detected() {
    log_step "GIVEN started+working rows whose tmux sessions are gone, WHEN watch --once"
    make_project watch-panedead
    add_ws WS01 ws01 "Died quietly" started "src/a.md" "" "" "" "$(date +%s)"
    add_ws WS02 ws02 "Died too" working "src/b.md" "" "" "" "$(date +%s)"
    export FLEET_TMUX_HASSESSION_RC=1
    export FLEET_TMUX_HASSESSION_STDERR="can't find session: ws01"
    run_fleet watch --once
    unset FLEET_TMUX_HASSESSION_RC FLEET_TMUX_HASSESSION_STDERR

    assert_equals "0" "$FLEET_RC" "watch --once with dead panes exits 0"
    assert_contains "$FLEET_OUT" "DEAD WS01 (pane exited)" "gone session on a started row flagged DEAD (pane exited)"
    assert_contains "$FLEET_OUT" "DEAD WS02 (pane exited)" "working row probed too"
    assert_contains "$(tmux_calls 'has-session')" "-L fleet-watch-panedead has-session -t ws01" \
        "pane probe runs on the run's dedicated socket"
}

test_watch_alive_pane_emits_no_dead() {
    log_step "GIVEN live panes (stub has-session rc 0), WHEN watch --once"
    make_project watch-panealive
    add_ws WS01 ws01 "Running" started "src/a.md" "" "" "" "$(date +%s)"
    add_ws WS02 "" "No name cell" started "src/b.md" "" "" "" "$(date +%s)"
    : > "$TMUX_LOG"
    run_fleet watch --once

    assert_equals "0" "$FLEET_RC" "watch --once with live panes exits 0"
    assert_not_contains "$FLEET_OUT" "DEAD" "alive pane never flagged DEAD"
    assert_not_contains "$FLEET_OUT" "STALE" "fresh heartbeat stays silent"
    assert_equals "1" "$(grep -ac 'has-session' "$TMUX_LOG")" \
        "only rows with a name cell are probed (empty name skipped)"
}

test_watch_missing_tmux_skips_silently() {
    # Tooling absence must never read as a dead worker: no tmux binary on PATH
    # -> no DEAD lines, watch still exits 0.
    log_step "GIVEN no tmux binary on PATH, WHEN watch --once"
    make_project watch-notmux
    add_ws WS01 ws01 "No tmux host" started "src/a.md" "" "" "" "$(date +%s)"
    mkdir -p "$TMP_DIR/bin-notmux"
    local b
    for b in awk basename cat date dirname grep head mv sed sort tr; do
        ln -sf "$(command -v "$b")" "$TMP_DIR/bin-notmux/$b"
    done
    mv "$TMP_DIR/bin/tmux" "$TMP_DIR/bin/tmux.hidden"
    # SC2031 here is a false positive: this PATH swap is this function's own
    # scope; the warning stems from run_fleet's unrelated subshell (line 277).
    # shellcheck disable=SC2031
    local saved_path="$PATH"
    # shellcheck disable=SC2031
    export PATH="$TMP_DIR/bin-notmux"
    run_fleet watch --once
    export PATH="$saved_path"
    mv "$TMP_DIR/bin/tmux.hidden" "$TMP_DIR/bin/tmux"

    assert_equals "0" "$FLEET_RC" "missing tmux never fails watch"
    assert_not_contains "$FLEET_OUT" "DEAD" "tooling absence is never a false DEAD"
}

test_watch_tmux_no_server_is_not_a_dead_pane() {
    # Real tmux answers has-session with rc 1 AND "no server running" when the
    # whole socket server is absent: tooling failure, not a dead worker.
    log_step "GIVEN has-session failing with no-server-running, WHEN watch --once"
    make_project watch-noserver
    add_ws WS01 ws01 "Worker" started "src/a.md" "" "" "" "$(date +%s)"
    export FLEET_TMUX_HASSESSION_RC=1
    export FLEET_TMUX_HASSESSION_STDERR="no server running on /tmp/tmux-501/fleet-watch-noserver"
    run_fleet watch --once
    unset FLEET_TMUX_HASSESSION_RC FLEET_TMUX_HASSESSION_STDERR

    assert_equals "0" "$FLEET_RC" "watch --once exits 0"
    assert_not_contains "$FLEET_OUT" "DEAD" "a missing tmux server is tooling, not a dead worker"
}

test_watch_landed_done_dead_rows_never_pane_dead() {
    # Only started|working rows are pane-probed. A status-dead row keeps its
    # original plain DEAD line; landed/done never probe (and still end the loop).
    log_step "GIVEN landed+done rows and a status-dead row with all panes gone, WHEN watch --once"
    make_project watch-pane-landed
    add_ws WS01 ws01 "Landed" landed "src/a.md" "abc1234"
    # shellcheck disable=SC1010  # 'done' is a roster status value, not the keyword
    add_ws WS02 ws02 "Done" done "src/b.md"
    export FLEET_TMUX_HASSESSION_RC=1
    export FLEET_TMUX_HASSESSION_STDERR="can't find session: ws01"
    run_fleet watch --once
    assert_not_contains "$FLEET_OUT" "(pane exited)" "landed/done rows never pane-DEAD"
    assert_contains "$FLEET_OUT" "ALL-DONE" "landed/done only: loop still ends"

    make_project watch-pane-statusdead
    add_ws WS03 ws03 "Crashed" dead "src/a.md"
    run_fleet watch --once
    unset FLEET_TMUX_HASSESSION_RC FLEET_TMUX_HASSESSION_STDERR
    assert_contains "$FLEET_OUT" "DEAD WS03" "status-dead row keeps the plain DEAD line"
    assert_not_contains "$FLEET_OUT" "(pane exited)" "status-dead rows are not pane-probed"
}

test_watch_ignores_spawning_rows() {
    log_step "GIVEN a spawning row with a stale heartbeat and no session, WHEN watch --once"
    make_project watch-spawning
    add_ws WS01 ws01 "Launching" spawning "src/a.md" "" "" "" "1"
    export FLEET_TMUX_HASSESSION_RC=1
    export FLEET_TMUX_HASSESSION_STDERR="can't find session: ws01"
    run_fleet watch --once --stale-min 1
    unset FLEET_TMUX_HASSESSION_RC FLEET_TMUX_HASSESSION_STDERR
    assert_not_contains "$FLEET_OUT" "DEAD" "a spawning row is never DEAD (no session yet is expected)"
    assert_not_contains "$FLEET_OUT" "STALE" "a spawning row is never STALE (no heartbeat yet is expected)"
    assert_not_contains "$FLEET_OUT" "ALL-DONE" "a spawning row keeps the loop alive"
}

test_watch_pane_dead_workbench_bridge_unaffected() {
    # --emit-events still regenerates the run-plan and anchors loop_started on
    # the same scan; the pane-DEAD line stays stdout-only (no workbench type).
    log_step "GIVEN a dead pane with --emit-events, WHEN watch --once"
    make_project watch-pane-bridge
    add_ws WS01 ws01 "Bridged" started "src/a.md" "" "" "" "$(date +%s)"
    local emit_log="$TMP_DIR/emit-watch-pane.log"
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\nexit 0\n' "$emit_log" > "$TMP_DIR/emit-watch-pane.sh"
    chmod +x "$TMP_DIR/emit-watch-pane.sh"
    : > "$emit_log"
    export FLEET_WB_EMIT_EVENT="$TMP_DIR/emit-watch-pane.sh"
    export FLEET_TMUX_HASSESSION_RC=1
    export FLEET_TMUX_HASSESSION_STDERR="can't find session: ws01"
    run_fleet watch --once --emit-events
    unset FLEET_TMUX_HASSESSION_RC FLEET_TMUX_HASSESSION_STDERR FLEET_WB_EMIT_EVENT

    assert_equals "0" "$FLEET_RC" "bridge scan exits 0"
    assert_contains "$FLEET_OUT" "DEAD WS01 (pane exited)" "pane-DEAD still on watch stdout"
    assert_file_exists "$RUN_DIR/run-plan-fleet-watch-pane-bridge.json" "run-plan still regenerated"
    assert_contains "$(cat "$emit_log")" "loop_started" "loop_started still anchored"
    assert_not_contains "$(cat "$emit_log")" "lane_spawned" "pane exit has no workbench event type (stdout only)"
}

# ============================================================================
# usage / data errors
# ============================================================================
test_usage_and_data_errors() {
    log_step "GIVEN missing args and unknown ws ids"
    make_project errs
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "t" pending "src/a.md"

    run_fleet spawn
    assert_equals "64" "$FLEET_RC" "spawn without ws exits 64"

    run_fleet spawn WS01 --engine
    assert_equals "64" "$FLEET_RC" "spawn --engine without a value exits 64"

    run_fleet spawn WS01 --engine nope --dry-run
    assert_equals "65" "$FLEET_RC" "spawn with an unknown engine exits 65"

    run_fleet land WS99
    assert_equals "65" "$FLEET_RC" "land unknown ws exits 65"

    run_fleet handoff WS99
    assert_equals "65" "$FLEET_RC" "handoff unknown ws exits 65"

    run_fleet watch --bogus
    assert_equals "64" "$FLEET_RC" "watch unknown flag exits 64"
}

# ============================================================================
# spawn :: dashboard URL line (operator pointer after a real-tmux launch)
# ============================================================================
test_spawn_tmux_branch_prints_dashboard_url() {
    # Hint variant only: a fresh run dir has no .dashboard.pid, so
    # _fleet_dash_serve_is_serving is false. The "live" variant needs a real
    # http.server process behind the pidfile and is not faked here.
    log_step "GIVEN a stub-tmux spawn with no dashboard server running, WHEN the banner matches"
    make_engine_project eng-dashurl
    echo "b" > "$RUN_DIR/briefs/WS01.md"
    add_ws WS01 ws01 "Work" pending "src/a.md"
    capture_script 1 "Sonnet 5 with high effort | Claude Team"

    run_fleet spawn WS01
    assert_equals "0" "$FLEET_RC" "spawn exits 0"
    assert_success "stdout carries the dashboard URL shape" \
        grep -Eq 'dashboard.*http://127\.0\.0\.1:[0-9]+/dashboard\.html' <<<"$FLEET_OUT"
    assert_contains "$FLEET_OUT" "start: fleet dashboard --open" "not-serving variant carries the start hint"
}

# ============================================================================
# heartbeat :: --files (dashboard "now editing" source, files/<ws>.txt)
# ============================================================================
test_heartbeat_files_writes_and_bare_heartbeat_leaves_untouched() {
    log_step "GIVEN a roster row, WHEN heartbeat --files with two paths"
    make_project hb-files
    add_ws WS01 ws01 "Work" working "src/a.md"

    run_fleet heartbeat WS01 --files "src/a.ts,src/b.ts"
    assert_equals "0" "$FLEET_RC" "heartbeat --files exits 0"
    assert_file_exists "$RUN_DIR/files/WS01.txt" "files/<ws>.txt written in the run dir"
    assert_equals "2" "$(wc -l < "$RUN_DIR/files/WS01.txt" | tr -d " ")" "exactly two lines"
    assert_equals "src/a.ts" "$(sed -n 1p "$RUN_DIR/files/WS01.txt")" "first path on line 1"
    assert_equals "src/b.ts" "$(sed -n 2p "$RUN_DIR/files/WS01.txt")" "second path on line 2"

    log_step "GIVEN the existing files/<ws>.txt, WHEN heartbeat without --files"
    local before_content before_mtime
    before_content=$(cat "$RUN_DIR/files/WS01.txt")
    before_mtime=$(stat -c %Y "$RUN_DIR/files/WS01.txt" 2>/dev/null || stat -f %m "$RUN_DIR/files/WS01.txt")
    sleep 1
    run_fleet heartbeat WS01 "still on it"
    assert_equals "0" "$FLEET_RC" "bare heartbeat exits 0"
    assert_equals "$before_content" "$(cat "$RUN_DIR/files/WS01.txt")" "content untouched without --files"
    assert_equals "$before_mtime" "$(stat -c %Y "$RUN_DIR/files/WS01.txt" 2>/dev/null || stat -f %m "$RUN_DIR/files/WS01.txt")" "mtime untouched without --files"
}

test_heartbeat_files_empty_value_truncates() {
    log_step "GIVEN an existing files/<ws>.txt, WHEN heartbeat --files ''"
    make_project hb-empty
    add_ws WS01 ws01 "Work" working "src/a.md"
    mkdir -p "$RUN_DIR/files"
    printf 'src/old.ts\n' > "$RUN_DIR/files/WS01.txt"

    run_fleet heartbeat WS01 --files ""
    assert_equals "0" "$FLEET_RC" "empty --files value exits 0"
    assert_equals "" "$(cat "$RUN_DIR/files/WS01.txt")" "file truncated to empty"
}

test_heartbeat_files_caps_at_20_paths() {
    log_step "GIVEN a 25-path comma list, WHEN heartbeat --files"
    make_project hb-cap
    add_ws WS01 ws01 "Work" working "src/a.md"
    local i list=""
    for i in $(seq 1 25); do list+="${list:+,}src/f$i.ts"; done

    run_fleet heartbeat WS01 --files "$list"
    assert_equals "0" "$FLEET_RC" "heartbeat with 25 paths exits 0"
    assert_equals "20" "$(wc -l < "$RUN_DIR/files/WS01.txt" | tr -d " ")" "capped at 20 lines"
    assert_equals "src/f20.ts" "$(tail -n 1 "$RUN_DIR/files/WS01.txt")" "cap keeps the first 20 paths"
}

test_heartbeat_files_refuses_traversal_ws_id() {
    # Plan 3.2 guard: ws ids are user-typed and compose files/<ws>.txt, so a
    # traversal id must exit 64 before any roster lookup or path composition.
    log_step "GIVEN ws id ../evil with --files, WHEN heartbeat"
    make_project hb-evil
    add_ws WS01 ws01 "Work" working "src/a.md"

    run_fleet heartbeat ../evil --files "src/a.ts"
    assert_equals "64" "$FLEET_RC" "traversal ws id exits 64 (guard, not unknown-workstream 65)"
    assert_success "nothing written outside the run dir" test ! -e "$PROJ/planning/evil.txt"
    assert_success "no files dir created by the refused call" test ! -e "$RUN_DIR/files"
}

# ============================================================================
# init :: run goal (extra words after the slug become goal.txt)
# ============================================================================
test_init_goal_words_written_and_absent_without() {
    log_step "GIVEN extra non-flag words after the slug, WHEN fleet init"
    make_project init-goal
    run_fleet init demo goal text words
    assert_equals "0" "$FLEET_RC" "init with goal words exits 0"
    local g="$PROJ/planning/fleet-demo/goal.txt"
    assert_file_exists "$g" "goal.txt written in the new run dir"
    assert_equals "goal text words" "$(cat "$g")" "goal is the joined single-line text"

    log_step "GIVEN no extra words, WHEN fleet init"
    run_fleet init nogoal
    assert_equals "0" "$FLEET_RC" "init without goal words exits 0"
    assert_success "no goal.txt without goal words" test ! -e "$PROJ/planning/fleet-nogoal/goal.txt"
}

# ============================================================================
run_all_tests() {
    # setup_test() is skipped on purpose: it hard-fails without a Redis server,
    # which this suite never touches. Initialize the same counters/log it would.
    TEST_LOG="/tmp/cfn-fleet-spawn-watch-$(date +%s).log"
    export TEST_LOG
    export TEST_TOTAL=0 TEST_PASSED=0 TEST_FAILED=0
    annotate "Test Suite: cfn-fleet-spawn-watch"
    log_info "common.sh in use: $COMMON_SH"
    (( DOCKER_OK )) || log_info "docker unavailable: db lifecycle test will skip"

    test_spawn_missing_brief_dies_65
    test_spawn_refuses_row_without_claims_local
    test_spawn_dry_run_main_mode
    test_spawn_dry_run_worktree_mode
    test_spawn_no_tmux_main_marks_started
    test_spawn_spares_named_without_brief
    test_spawn_worktree_no_tmux_creates_worktree
    test_spawn_dry_run_engine_plan
    test_spawn_roster_without_engine_column_uses_default
    test_spawn_real_tmux_engine_env_and_pane_command
    test_spawn_banner_timeout_stays_pending
    test_spawn_local_row_is_spawning_during_launch
    test_spawn_local_refuses_second_spawn_and_clears_stale_marker
    test_watch_ignores_spawning_rows
    test_spawn_banner_match_prompt_once_spares_silent
    test_spawn_trust_prompt_claude
    test_spawn_trust_prompt_codex
    test_spawn_trust_prompt_stale_text_claude_2_1_296
    test_spawn_trust_prompt_wrapper_bin_zai_fence
    test_spawn_waits_out_fence_scan
    test_spawn_dead_pane_shows_its_last_lines
    test_spawn_survives_reader_closing_early
    test_spawn_codex_update_modal
    test_spawn_first_prompt_modal_then_lands
    test_spawn_first_prompt_never_lands_fails_loudly
    test_spawn_first_prompt_normal_start
    test_spawn_no_trust_text_sends_no_keys
    test_spawn_codex_flag_gate
    test_spawn_codex_billing_guard
    test_spawn_claude_sub_warns_on_armed_settings
    test_spawn_warns_on_dirty_tmux_server_env
    test_spawn_missing_source_var_blocks_before_tmux
    test_spawn_no_tmux_prints_var_references
    test_spawn_socket_default_and_override
    test_spawn_ticker_knob_and_hostile_ws_guard
    test_ticker_beats_on_visible_content_change
    test_ticker_spinner_only_diff_does_not_beat
    test_ticker_empty_capture_skips
    test_ticker_tmux_absent_skips_silently
    test_land_main_mode_clean
    test_land_main_mode_unclaimed_dirty_refused
    test_land_main_mode_claimed_dirty_ok
    test_land_main_mode_glob_claim
    test_land_worktree_ff
    test_land_worktree_no_ff
    test_land_worktree_dirty_refused
    test_land_residual_sweep_reports_addressed_files
    test_land_residual_sweep_silent_without_matches
    test_land_residual_sweep_tolerates_unreadable_handoffs
    test_handoff_fills_from_roster_and_git
    test_db_refuses_when_fleet_db_not_docker
    test_db_docker_lifecycle
    test_watch_once_stale_and_not_stale
    test_watch_once_dead
    test_watch_once_all_done
    test_watch_once_all_done_released_statuses
    test_watch_change_detection
    test_watch_heartbeat_only_diff_emits_no_change
    test_watch_dead_pane_detected
    test_watch_alive_pane_emits_no_dead
    test_watch_missing_tmux_skips_silently
    test_watch_tmux_no_server_is_not_a_dead_pane
    test_watch_landed_done_dead_rows_never_pane_dead
    test_watch_pane_dead_workbench_bridge_unaffected
    test_usage_and_data_errors
    test_spawn_tmux_branch_prints_dashboard_url
    test_heartbeat_files_writes_and_bare_heartbeat_leaves_untouched
    test_heartbeat_files_empty_value_truncates
    test_heartbeat_files_caps_at_20_paths
    test_heartbeat_files_refuses_traversal_ws_id
    test_init_goal_words_written_and_absent_without

    print_test_summary
}

run_all_tests
