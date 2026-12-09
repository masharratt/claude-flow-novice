#!/usr/bin/env bash
# tests/test-cfn-tasks.sh
# Phase A :: cfn-tasks ledger + land probe + reconciler acceptance (AC1-AC10)
# Priority 1. Spec: docs/FEATURE_cfn-tasks.md ("Review changes" + cut Phase A line win).
# Evidence for why: the 12 PASSed-never-landed items (REPORT-dropped-tasks-2026-12-07):
# every tracker closed an item on a message, none on the outcome.
# Isolation: temp git repos (bare origin + work clone), temp CFN_TASKS_DB, temp policy,
# CFN_TASKS_MAIL_CMD pointed at a logging stub. Fixture ids are synthetic (ZZ-*).
# Time is pinned with CFN_TASKS_NOW (epoch seconds); git ref age uses the wall clock.
set -euo pipefail
PROJECT_ROOT=$(git rev-parse --show-toplevel)
# shellcheck source=/dev/null
source "$PROJECT_ROOT/tests/test-utils.sh"

CLI="$PROJECT_ROOT/.claude/skills/cfn-tasks/cli/cfn-tasks"
BASE_TMP=$(mktemp -d "${TMPDIR:-/tmp}/cfn-tasks-test-XXXXXX") || exit 1
cleanup() { cfn_safe_rm_tmp "$BASE_TMP" >/dev/null 2>&1 || true; }
trap cleanup EXIT

# Temp repos must not run the developer's global hooks or config.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid
export GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid
# Actor default must not reach the real mailbox; G3 sets a stub explicitly.
export CFN_TASKS_WHOAMI_CMD=""

T0=1764547200                      # 2025-12-01T00:00:00Z, synthetic clock origin
MIN=60; HOUR=3600; DAY=86400

# ---------------------------------------------------------------- helpers
# Non-fatal assertion wrappers: test-utils asserts return 1 on failure, which
# set -e would turn into an abort; we want every failure in one run.
eq()  { assert_equals "$1" "$2" "$3" || true; }
has() { assert_contains "$1" "$2" "$3" || true; }
hasnt() { assert_not_contains "$1" "$2" "$3" || true; }
nonzero() { if [ "$1" -ne 0 ]; then eq nonzero nonzero "$2 (exit $1)"; else eq nonzero "exit 0" "$2"; fi; }

# ct <args>: run the CLI, capture OUT and RC without tripping set -e.
ct() { OUT=$("$CLI" "$@" 2>&1) && RC=0 || RC=$?; }
at() { export CFN_TASKS_NOW=$((T0 + $1)); }
sql() { python3 -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); print("\n".join("|".join(str(x) for x in r) for r in c.execute(sys.argv[2])))' "$CFN_TASKS_DB" "$1" 2>&1 || true; }
stage_of() { sql "SELECT stage FROM tasks WHERE id='$1'"; }
mails() { if [ -f "$MAIL_LOG" ]; then grep -c '^TO=' "$MAIL_LOG" || true; else echo 0; fi; }

# fresh_env <name>: new origin+work repo, ledger, policy, mail stub.
fresh_env() {
    local name=$1
    T="$BASE_TMP/$name"; mkdir -p "$T"
    git init -q --bare -b main "$T/origin.git"
    git init -q -b main "$T/work"
    git -C "$T/work" remote add origin "$T/origin.git"
    echo base > "$T/work/base.txt"
    git -C "$T/work" add base.txt && git -C "$T/work" commit -qm base
    git -C "$T/work" push -q origin main
    export CFN_TASKS_DB="$T/ledger.db" CFN_TASKS_REPO="$T/work" CFN_TASKS_POLICY="$T/policy.json"
    export MAIL_LOG="$T/mail.log" CFN_TASKS_MAIL_CMD="$T/mail.sh"
    export CFN_TASKS_HEARTBEAT="$T/reconcile.heartbeat"
    cat > "$T/mail.sh" <<'SH'
#!/usr/bin/env bash
# Records the address that follows "--" (review fix 7: the address can never be read as a flag).
all="$*"; to=""
while [ $# -gt 0 ]; do if [ "$1" = "--" ]; then to="$2"; break; fi; shift; done
printf 'TO=%s ARGS=%q\n' "${to:-NO-DASHDASH}" "$all" >> "$MAIL_LOG"
SH
    chmod +x "$T/mail.sh"
    write_policy '{}'
}
# write_policy <json merged over the test base policy>
write_policy() {
    python3 - "$CFN_TASKS_POLICY" "$1" <<'PY'
import json, sys
base = {"main_ref": {"remote": "origin", "branch": "main", "fetch": True, "max_ref_age_minutes": 60},
        "roles": {"landing": "landing-desk@test", "master": "master@test"},
        "mail": {"enabled": True},
        "ladder": {"l2_after_minutes": 120}}
def merge(a, b):
    for k, v in b.items():
        a[k] = merge(a.get(k, {}), v) if isinstance(v, dict) and isinstance(a.get(k), dict) else v
    return a
json.dump(merge(base, json.loads(sys.argv[2])), open(sys.argv[1], "w"))
PY
}
# branch_commit <branch> <file>: commit on a new branch off main, echo the sha
branch_commit() {
    git -C "$T/work" checkout -q -b "$1" main
    echo "$1" > "$T/work/$2"; git -C "$T/work" add "$2"; git -C "$T/work" commit -qm "work $1"
    git -C "$T/work" rev-parse HEAD
    git -C "$T/work" checkout -q main
}
land_merge() { git -C "$T/work" merge -q --no-ff -m "land $1" "$1" && git -C "$T/work" push -q origin main; }

# ---------------------------------------------------------------- AC1
test_ac1_replay_audit_items() {
    log_step "AC1 GIVEN 12 passed/landing items (synthetic) past SLA with shas not on main"
    fresh_env ac1
    local i sha stage json="["
    for i in $(seq 1 12); do
        sha=$(branch_commit "fleet/zz-$i-s1" "f$i.txt")
        stage=passed; [ $((i % 2)) -eq 0 ] && stage=landing
        json+="{\"id\":\"ZZ-$i-S1\",\"title\":\"fixture $i\",\"stage\":\"$stage\",\"owner\":\"landing\",\"stage_since\":\"$T0\",\"refs\":{\"sha\":\"$sha\",\"branch\":\"fleet/zz-$i-s1\"}},"
    done
    json="${json%,}]"; echo "$json" > "$T/seed.json"
    at 0; ct import --json "$T/seed.json" --seed
    eq 0 "$RC" "AC1 seed import exits 0"
    at $((3 * DAY))
    ct reconcile --act
    eq 1 "$RC" "AC1 reconcile exits 1 on breaches"
    eq 12 "$(grep -c '^BREACH' <<<"$OUT" || true)" "AC1 12 breach lines"
    has "$OUT" "breaches=12" "AC1 summary breaches=12"
    has "$OUT" "tasks=12 open=12" "AC1 summary counts tasks"
    has "$OUT" "missing=[" "AC1 breach line names what is missing"

    log_step "AC1 WHEN the same 12 shas are on main"
    for i in $(seq 1 12); do git -C "$T/work" merge -q --no-ff -m "land $i" "fleet/zz-$i-s1"; done
    git -C "$T/work" push -q origin main
    export CFN_TASKS_DB="$T/ledger2.db"
    at 0; ct import --json "$T/seed.json" --seed
    at $((3 * DAY)); ct reconcile --act
    eq 0 "$RC" "AC1 reconcile exits 0 when all landed"
    eq 12 "$(grep -c '^MOVE' <<<"$OUT" || true)" "AC1 12 auto moves"
    has "$OUT" "breaches=0" "AC1 summary breaches=0"
    eq 12 "$(sql "SELECT count(*) FROM tasks WHERE stage='landed'")" "AC1 12 tasks now landed"
    eq 12 "$(sql "SELECT count(*) FROM events WHERE to_stage='landed' AND evidence LIKE '%git-landed%'")" "AC1 every auto move carries probe evidence"
}

# ---------------------------------------------------------------- AC2
test_ac2_reply_never_moves() {
    log_step "AC2 GIVEN a passed task whose sha is not on main"
    fresh_env ac2
    local sha; sha=$(branch_commit fleet/zz-r1 r1.txt)
    at 0; ct add ZZ-R1 --title reply --stage passed --sha "$sha"
    eq 0 "$RC" "AC2 add exits 0"
    ct note ZZ-R1 "landed it, queued behind nightly, all done"
    eq 0 "$RC" "AC2 note exits 0"
    eq passed "$(stage_of ZZ-R1)" "AC2 a note does not move the stage"
    ct snooze ZZ-R1 --minutes 120 --reason "reply: on it"
    eq passed "$(stage_of ZZ-R1)" "AC2 a snooze (reply) does not move the stage"
    at $((2 * DAY)); ct reconcile --act
    eq passed "$(stage_of ZZ-R1)" "AC2 reconcile after a reply leaves the task open"
    has "$OUT" "BREACH ZZ-R1" "AC2 the replied-to task still breaches"
    eq 0 "$(sql "SELECT count(*) FROM events WHERE task_id='ZZ-R1' AND (field='stage' OR (to_stage IS NOT NULL AND field != 'created'))")" "AC2 no stage-change event exists after note + snooze"
    eq "$(sql "SELECT at FROM events WHERE task_id='ZZ-R1' AND field='created'")" "$(sql "SELECT stage_since FROM tasks WHERE id='ZZ-R1'")" "AC2 stage_since still the creation time"
}

# ---------------------------------------------------------------- AC3
test_ac3_landed_requires_probe() {
    log_step "AC3 GIVEN a landing task whose sha is not on main"
    fresh_env ac3
    local sha; sha=$(branch_commit fleet/zz-l1 l1.txt)
    at 0; ct add ZZ-L1 --title land --stage landing --sha "$sha"
    ct move ZZ-L1 landed --evidence note=trust-me
    nonzero "$RC" "AC3 move to landed refused"
    has "$OUT" "git-landed" "AC3 refusal names the failed check"
    has "$OUT" "missing=[" "AC3 refusal lists what is missing"
    eq landing "$(stage_of ZZ-L1)" "AC3 stage unchanged after refusal"
    ct add ZZ-L2 --title direct --stage landed --sha "$sha"
    nonzero "$RC" "AC3 add straight into landed refused without proof"
    log_step "AC3 WHEN the sha lands on main"
    land_merge fleet/zz-l1
    ct move ZZ-L1 landed
    eq 0 "$RC" "AC3 move to landed accepted with proof"
    eq landed "$(stage_of ZZ-L1)" "AC3 stage landed"
    ct move ZZ-L1 building
    nonzero "$RC" "AC3 terminal stage cannot be left"
}

# ---------------------------------------------------------------- AC4
test_ac4_ladder() {
    log_step "AC4 GIVEN a passed task past its SLA (1440 min)"
    fresh_env ac4
    local sha; sha=$(branch_commit fleet/zz-d1 d1.txt)
    at 0; ct add ZZ-D1 --title ladder --stage passed --sha "$sha"
    at $((DAY + HOUR)); ct reconcile --act
    eq 1 "$(mails)" "AC4 L1 mails the owner once"
    has "$(cat "$MAIL_LOG")" "TO=landing-desk@test" "AC4 L1 goes to the owner role address"
    has "$OUT" "level=L1" "AC4 breach line shows L1"
    at $((DAY + HOUR + 10 * MIN)); ct reconcile --act
    eq 1 "$(mails)" "AC4 no second L1 on the next tick"
    eq 2 "$(sql "SELECT count FROM alerts WHERE task_id='ZZ-D1'")" "AC4 alert count increments per tick"
    at $((DAY + 4 * HOUR)); ct reconcile --act
    has "$OUT" "level=L2" "AC4 L2 after the policy delay"
    eq 2 "$(mails)" "AC4 L2 mails the fallback role"
    has "$(tail -n1 "$MAIL_LOG")" "TO=master@test" "AC4 L2 recipient is the fallback role"
    at $((DAY + 4 * HOUR + 10 * MIN)); ct reconcile --act
    eq 2 "$(mails)" "AC4 no repeat L2"
    log_step "AC4 WHEN the stage changes, the ladder resets"
    ct move ZZ-D1 landing
    at $((DAY + 18 * HOUR)); ct reconcile --act
    has "$OUT" "level=L1" "AC4 back to L1 after stage change"
    eq 3 "$(mails)" "AC4 fresh L1 mail after reset"
}

# ---------------------------------------------------------------- AC5
test_ac5_probe_failure() {
    log_step "AC5 GIVEN a policy probe (ext-land) whose command exits non-zero"
    fresh_env ac5
    printf '#!/usr/bin/env bash\necho boom >&2\nexit 3\n' > "$T/badprobe.sh"; chmod +x "$T/badprobe.sh"
    printf '#!/usr/bin/env bash\ncat >/dev/null\necho not-json\n' > "$T/junkprobe.sh"; chmod +x "$T/junkprobe.sh"
    printf '#!/usr/bin/env bash\ncat >/dev/null\necho "{\\"ZZ-P1\\": {\\"landed\\": \\"false\\"}}"\n' > "$T/strprobe.sh"; chmod +x "$T/strprobe.sh"
    ext() { write_policy "{\"stages\":{\"passed\":{\"probe\":\"ext-land\"}},\"probes\":{\"ext-land\":\"$1\"},\"probe_skip_breach_ticks\":3}"; }
    ext "$T/badprobe.sh"
    local sha; sha=$(branch_commit fleet/zz-p1 p1.txt)
    at 0; ct add ZZ-P1 --title probe --stage passed --sha "$sha"
    local before; before=$(sql "SELECT count(*) FROM events")
    at $((2 * DAY)); ct reconcile --act
    has "$OUT" "PROBE-FAIL ext-land" "AC5 probe failure reported on the probe"
    has "$OUT" "probe_failures=1" "AC5 summary counts the probe failure"
    has "$OUT" "breaches=0" "AC5 task skipped this tick (no breach)"
    eq passed "$(stage_of ZZ-P1)" "AC5 task stage untouched"
    eq "$before" "$(sql "SELECT count(*) FROM events")" "AC5 no event written for the task"
    eq 1 "$(sql "SELECT count(*) FROM alerts WHERE task_id='probe:ext-land'")" "AC5 alert recorded on the probe"
    eq 0 "$(mails)" "AC5 owner not mailed for a probe failure"
    ext "$T/junkprobe.sh"
    at $((2 * DAY + HOUR)); ct reconcile --act
    has "$OUT" "bad JSON" "AC5 bad JSON is a probe failure"
    at $((2 * DAY + 2 * HOUR)); ct reconcile --act
    has "$OUT" "probe-skipped" "AC5 K=3 skipped ticks become a breach on the task"
    eq passed "$(stage_of ZZ-P1)" "AC5 still untouched after K skips"
    log_step "AC5 review fix 1: only landed=true (a JSON bool) counts"
    land_merge fleet/zz-p1
    ext "$T/strprobe.sh"
    at $((2 * DAY + 3 * HOUR)); ct reconcile --act
    eq passed "$(stage_of ZZ-P1)" "AC5 landed=\"false\" (a string) never auto-lands"
    log_step "AC5 review fix 8: probe alerts clear when the probe succeeds again"
    eq 0 "$(sql "SELECT count(*) FROM alerts WHERE task_id='probe:ext-land'")" "AC5 probe alert cleared after a good run"
    log_step "AC5 review fix 1: policy may not override a built-in probe name"
    write_policy "{\"probes\":{\"git-landed\":\"$T/badprobe.sh\"}}"
    ct reconcile --act
    eq 2 "$RC" "AC5 overriding git-landed is refused at policy load"
    has "$OUT" "unexpected=[probes.git-landed]" "AC5 refusal names the overridden probe"
}

# ---------------------------------------------------------------- AC6
test_ac6_patch_equivalent() {
    log_step "AC6 GIVEN a branch commit landed on main by cherry-pick (rebase shape)"
    fresh_env ac6
    local sha_r sha_s sha_n
    sha_r=$(branch_commit fleet/zz-rb1 rb1.txt)
    # main moves first, so the picked commit gets a new parent and therefore a new sha
    echo moved > "$T/work/main-moved.txt"; git -C "$T/work" add main-moved.txt; git -C "$T/work" commit -qm "main moves"
    git -C "$T/work" cherry-pick "$sha_r" >/dev/null && git -C "$T/work" push -q origin main
    [ "$(git -C "$T/work" rev-parse HEAD)" != "$sha_r" ] || eq "different sha" "same sha" "AC6 fixture: picked sha differs"
    log_step "AC6 GIVEN a two-commit branch landed by squash merge"
    git -C "$T/work" checkout -q -b fleet/zz-sq1 main~1
    echo a > "$T/work/sq1.txt"; git -C "$T/work" add sq1.txt; git -C "$T/work" commit -qm sq-a
    echo b >> "$T/work/sq1.txt"; git -C "$T/work" add sq1.txt; git -C "$T/work" commit -qm sq-b
    sha_s=$(git -C "$T/work" rev-parse HEAD)
    git -C "$T/work" checkout -q main
    git -C "$T/work" merge -q --squash fleet/zz-sq1 >/dev/null && git -C "$T/work" commit -qm "squash zz-sq1"
    git -C "$T/work" push -q origin main
    at 0
    ct add ZZ-RB1 --title rebased --stage landing --sha "$sha_r"
    ct add ZZ-SQ1 --title squashed --stage passed --sha "$sha_s"
    at $((2 * DAY)); ct reconcile --act
    eq landed "$(stage_of ZZ-RB1)" "AC6 rebased (different sha) counts as landed"
    eq landed "$(stage_of ZZ-SQ1)" "AC6 squashed counts as landed"
    has "$(sql "SELECT evidence FROM events WHERE task_id='ZZ-RB1' AND to_stage='landed'")" '"method": "cherry"' "AC6 rebased evidence method=cherry"
    has "$(sql "SELECT evidence FROM events WHERE task_id='ZZ-SQ1' AND to_stage='landed'")" '"method": "patch-id"' "AC6 squash evidence method=patch-id"
    has "$(sql "SELECT evidence FROM events WHERE task_id='ZZ-RB1' AND to_stage='landed'")" '"ref_age_seconds"' "AC6 evidence reports ref age"

    log_step "AC6 WHEN the ref's own reflog is 3h old (fetch off), even with a fresh FETCH_HEAD"
    sha_n=$(branch_commit fleet/zz-st1 st1.txt)
    at $((2 * DAY)); ct add ZZ-ST1 --title stale --stage passed --sha "$sha_n"
    write_policy '{"main_ref":{"fetch":false,"max_ref_age_minutes":60}}'
    local old="@$(( $(date +%s) - 3 * HOUR )) +0000" ref=refs/remotes/origin/main
    GIT_COMMITTER_DATE="$old" git -C "$T/work" update-ref -m stale-a "$ref" "$ref~1"
    GIT_COMMITTER_DATE="$old" git -C "$T/work" update-ref -m stale-b "$ref" main
    touch "$T/work/.git/FETCH_HEAD"
    at $((4 * DAY)); ct reconcile --act
    has "$OUT" "PROBE-FAIL git-landed" "AC6 stale ref is a probe failure"
    has "$OUT" "stale" "AC6 failure names the stale ref"
    has "$OUT" "breaches=0" "AC6 stale ref is not a breach"
    eq passed "$(stage_of ZZ-ST1)" "AC6 task untouched on stale ref"
    log_step "AC6 WHEN the remote cannot be fetched"
    write_policy '{}'
    git -C "$T/work" remote set-url origin "$T/missing-origin.git"
    at $((4 * DAY + HOUR)); ct reconcile --act
    has "$OUT" "PROBE-FAIL git-landed" "AC6 failed fetch is a probe failure"
    eq passed "$(stage_of ZZ-ST1)" "AC6 task untouched on failed fetch"
    log_step "AC6 review fix 8: a failing git patch-id is a probe failure, not 'not landed'"
    git -C "$T/work" remote set-url origin "$T/origin.git"
    mkdir -p "$T/shim"
    # shellcheck disable=SC2016  # the generated script's own text stays literal
    printf '#!/usr/bin/env bash
for a in "$@"; do [ "$a" = patch-id ] && exit 7; done
exec %s "$@"
' "$(command -v git)" > "$T/shim/git"
    chmod +x "$T/shim/git"
    at $((4 * DAY + 2 * HOUR)); OUT=$(PATH="$T/shim:$PATH" "$CLI" reconcile --act 2>&1) || true
    has "$OUT" "PROBE-FAIL git-landed" "AC6 patch-id failure is a probe failure"
    has "$OUT" "patch-id" "AC6 failure names patch-id"
    hasnt "$OUT" "kind=deadline" "AC6 patch-id failure is not a deadline breach (task skipped)"
    eq passed "$(stage_of ZZ-ST1)" "AC6 task untouched on patch-id failure"
}

# ---------------------------------------------------------------- AC7
test_ac7_zero_tasks() {
    log_step "AC7 GIVEN an empty ledger"
    fresh_env ac7
    ct reconcile
    eq 2 "$RC" "AC7 zero tasks read exits 2"
    has "$OUT" "tasks=0 open=0 breaches=0 acted=0 probe_failures=0" "AC7 summary printed on zero tasks"
    ct list
    eq 2 "$RC" "AC7 list on zero tasks exits 2"
    log_step "AC7 GIVEN an unreadable ledger"
    echo "not a database" > "$T/garbage.db"
    OUT=$(CFN_TASKS_DB="$T/garbage.db" "$CLI" reconcile 2>&1) && RC=0 || RC=$?
    eq 2 "$RC" "AC7 unreadable ledger exits 2"
    has "$OUT" "tasks=0" "AC7 summary printed on unreadable ledger"
    log_step "AC7 GIVEN one planned task (no SLA in Phase A)"
    at 0; ct add ZZ-Q1 --title planned
    at $((30 * DAY)); ct reconcile
    eq 0 "$RC" "AC7 clean ledger exits 0"
    has "$OUT" "tasks=1 open=1 breaches=0" "AC7 summary on clean run"
    if [ -s "$CFN_TASKS_HEARTBEAT" ]; then eq yes yes "AC7 reconciler heartbeat written"; else eq written missing "AC7 reconciler heartbeat written"; fi
}

# ---------------------------------------------------------------- AC8
test_ac8_snooze_alias_import() {
    log_step "AC8 GIVEN a passed task"
    fresh_env ac8
    local sha n; sha=$(branch_commit fleet/zz-s1 s1.txt)
    at 0; ct add ZZ-S1 --title snooze --stage passed --sha "$sha" --alias fleet/ZZ-S1-ALT
    ct snooze ZZ-S1 --minutes 60; eq 0 "$RC" "AC8 snooze 1 accepted"
    ct snooze ZZ-S1 --minutes 60; eq 0 "$RC" "AC8 snooze 2 accepted"
    ct snooze ZZ-S1 --minutes 60
    eq 1 "$RC" "AC8 snooze 3 refused"
    has "$OUT" "snooze cap" "AC8 refusal names the cap"
    eq 1 "$(sql "SELECT count(*) FROM alerts WHERE task_id='ZZ-S1' AND key LIKE 'snooze-cap%'")" "AC8 refused snooze raises an alert"
    at $((2 * HOUR)); ct reconcile --act
    has "$OUT" "snooze-cap" "AC8 reconcile reports the snooze-cap breach"
    ct assign ZZ-S1 master
    at $((3 * HOUR)); ct reconcile --act
    case "$OUT" in *"BREACH ZZ-S1 kind=snooze-cap"*) eq reset kept "AC8 snooze-cap breach resets on owner change (review fix 5)";;
                   *) eq reset reset "AC8 snooze-cap breach resets on owner change (review fix 5)";; esac
    ct move ZZ-S1 landing
    ct snooze ZZ-S1 --minutes 60; eq 0 "$RC" "AC8 new stage resets the snooze count"
    ct add ZZ-S9 --title dropped --stage dropped --reason fixture
    ct snooze ZZ-S9 --minutes 60
    eq 1 "$RC" "AC8 snooze on a terminal task refused (review fix 8)"

    log_step "AC8 aliases normalise and refuse doubles"
    ct show FLEET/zz-s1-alt; eq 0 "$RC" "AC8 alias resolves case/prefix-insensitively"
    has "$OUT" '"id": "ZZ-S1"' "AC8 alias shows the right task"
    ct show land/zz-s1; has "$OUT" '"id": "ZZ-S1"' "AC8 land/ prefix normalised"
    ct add ZZ-S2 --title other --alias zz-s1-alt
    eq 1 "$RC" "AC8 alias mapping to a second task refused"
    has "$OUT" "unexpected=[" "AC8 alias refusal names the conflict"
    eq "" "$(sql "SELECT id FROM tasks WHERE id='ZZ-S2'")" "AC8 refused add wrote nothing"

    log_step "AC8 unmatched import ids are held, matched ones upserted idempotently"
    echo '[{"id":"fleet/zz-s1","title":"renamed"},{"id":"ZZ-NOPE-9","title":"stray"}]' > "$T/up.json"
    ct import --json "$T/up.json"
    has "$OUT" "held=[ZZ-NOPE-9]" "AC8 unmatched id goes to holding list"
    eq "" "$(sql "SELECT id FROM tasks WHERE id='ZZ-NOPE-9'")" "AC8 unmatched id did not create a task"
    eq 1 "$(sql "SELECT count(*) FROM held_imports WHERE import_id='ZZ-NOPE-9'")" "AC8 held row recorded"
    eq renamed "$(sql "SELECT title FROM tasks WHERE id='ZZ-S1'")" "AC8 matched id upserted by alias"
    n=$(sql "SELECT count(*) FROM events")
    ct import --json "$T/up.json"
    eq "$n" "$(sql "SELECT count(*) FROM events")" "AC8 re-import is idempotent (no new events)"
    eq 1 "$(sql "SELECT count(*) FROM held_imports WHERE import_id='ZZ-NOPE-9'")" "AC8 held row not duplicated"
}

# ---------------------------------------------------------------- AC9
test_ac9_grouped_alert() {
    log_step "AC9 GIVEN 5 breaching tasks for one owner"
    fresh_env ac9
    local i sha m
    at 0
    for i in 1 2 3 4 5; do
        sha=$(branch_commit "fleet/zz-g$i" "g$i.txt")
        ct add "ZZ-G$i" --title "group $i" --stage passed --sha "$sha"
    done
    at $((2 * DAY)); ct reconcile --act
    eq 5 "$(grep -c '^BREACH' <<<"$OUT" || true)" "AC9 5 breaches"
    eq 1 "$(mails)" "AC9 one mail for one owner"
    m=$(cat "$MAIL_LOG")
    for i in 1 2 3 4 5; do has "$m" "ZZ-G$i" "AC9 mail lists ZZ-G$i"; done
    has "$m" "--kind ask" "AC9 mail sent as an ask"
    has "$m" "cfn-tasks move" "AC9 mail carries the CLI line to resolve"
    at $((2 * DAY + 10 * MIN)); ct reconcile --act
    eq 1 "$(mails)" "AC9 no mail next tick when the set is unchanged"
    sha=$(branch_commit fleet/zz-g6 g6.txt)
    at 0; ct add ZZ-G6 --title "group 6" --stage passed --sha "$sha"
    at $((2 * DAY + 20 * MIN)); ct reconcile --act
    eq 2 "$(mails)" "AC9 new mail when the set changes"
    has "$(tail -n1 "$MAIL_LOG")" "ZZ-G6" "AC9 second mail includes the new breach"
    log_step "AC9 mail disabled = dry, prints what it would send"
    write_policy '{"mail":{"enabled":false}}'
    sha=$(branch_commit fleet/zz-g7 g7.txt)
    at 0; ct add ZZ-G7 --title "group 7" --stage passed --sha "$sha"
    at $((2 * DAY + 30 * MIN)); ct reconcile --act
    has "$OUT" "MAIL dry to=landing-desk@test" "AC9 dry mail printed"
    eq 2 "$(mails)" "AC9 dry mode sends nothing"
}

# ---------------------------------------------------------------- review fixes
test_review_fixes() {
    log_step "REVIEW 7 GIVEN ids and owners that could act as flags or shell"
    fresh_env review
    at 0
    ct add --title x -- "-ZZ-FLAG"; eq 1 "$RC" "R7 id with leading '-' refused"
    ct add "ZZ BAD;rm" --title x; eq 1 "$RC" "R7 id with space/semicolon refused"
    has "$OUT" "unexpected=[" "R7 refusal names the bad id"
    ct add ZZ-OK1 --title x --owner 'bad owner;rm'; eq 1 "$RC" "R7 bad owner refused at add"
    ct add ZZ-OK1 --title x --alias=-x; eq 1 "$RC" "R7 bad alias refused at add"
    # shellcheck disable=SC2016  # literal $(x): an id that must be refused, not expanded
    echo '[{"id":"ZZ $(x)","title":"x"},{"id":"ZZ-OK2","title":"y","owner":"-o"}]' > "$T/bad.json"
    ct import --json "$T/bad.json" --seed
    eq 1 "$RC" "R7 import with bad id/owner exits 1"
    eq 0 "$(sql "SELECT count(*) FROM tasks")" "R7 no task created from bad import rows"
    ct add ZZ-OK1 --title x; eq 0 "$RC" "R7 a valid id is accepted"
    ct assign ZZ-OK1 -- -rf; eq 1 "$RC" "R7 bad owner refused at assign"

    log_step "REVIEW 7 mail passes -- before the address"
    local sha; sha=$(branch_commit fleet/zz-m1 m1.txt)
    ct add ZZ-M1 --title mail --stage passed --sha "$sha"
    at $((2 * DAY)); ct reconcile --act
    has "$(cat "$MAIL_LOG" 2>/dev/null)" "TO=landing-desk@test" "R7 address follows --"
    hasnt_dashdash=$(grep -c 'NO-DASHDASH' "$MAIL_LOG" || true)
    eq 0 "$hasnt_dashdash" "R7 every mail call carries --"

    log_step "REVIEW 6 a second concurrent reconcile backs off"
    python3 -c 'import fcntl,sys,time; f=open(sys.argv[1],"a"); fcntl.flock(f,fcntl.LOCK_EX); open(sys.argv[2],"w").close(); time.sleep(4)' "$CFN_TASKS_DB.reconcile.lock" "$T/locked" &
    local lp=$!
    while [ ! -f "$T/locked" ]; do sleep 0.05; done
    local m0; m0=$(mails)
    at $((5 * DAY)); ct reconcile --act
    eq 0 "$RC" "R6 locked-out reconcile exits 0"
    has "$OUT" "reconcile already running" "R6 locked-out reconcile says so"
    eq "$m0" "$(mails)" "R6 locked-out reconcile sends no mail"
    wait "$lp" || true

    log_step "REVIEW owner/deadline change resets the ladder"
    at $((2 * DAY + 10 * MIN)); ct reconcile --act
    local m1; m1=$(mails)
    ct assign ZZ-M1 master
    at $((2 * DAY + 20 * MIN)); ct reconcile --act
    eq $((m1 + 1)) "$(mails)" "R ladder: owner change gives a fresh L1 mail"
    has "$(tail -n1 "$MAIL_LOG")" "TO=master@test" "R ladder: fresh L1 goes to the new owner"
    ct assign ZZ-M1 master --deadline $((T0 + DAY + 12 * HOUR))
    at $((2 * DAY + 30 * MIN)); ct reconcile --act
    eq $((m1 + 2)) "$(mails)" "R ladder: deadline change gives a fresh L1 mail"

    log_step "REVIEW 2 reconcile-vs-move race: a move between snapshot and write wins"
    local sha2; sha2=$(branch_commit fleet/zz-race1 race1.txt)
    at 0; ct add ZZ-RACE1 --title race --stage landing --sha "$sha2"
    land_merge fleet/zz-race1
    at $((3 * DAY))
    OUT=$(CFN_TASKS_TEST_HOOK_PRE_AUTOLAND="$CLI move ZZ-RACE1 parked --reason race --until $((T0 + 9 * DAY))" "$CLI" reconcile --act 2>&1) || true
    eq parked "$(stage_of ZZ-RACE1)" "R2 the concurrent move is kept"
    eq 0 "$(sql "SELECT count(*) FROM events WHERE task_id='ZZ-RACE1' AND to_stage='landed'")" "R2 no landed event written over the move"
    has "$OUT" "SKIP ZZ-RACE1" "R2 reconcile reports the skipped auto-land"

    log_step "REVIEW 8 rework never auto-lands (no rework probe yet)"
    write_policy '{"stages":{"rework":{"probe":"git-landed"}}}'
    local sha3; sha3=$(branch_commit fleet/zz-rw1 rw1.txt)
    at 0; ct add ZZ-RW1 --title rework --stage rework --sha "$sha3"
    land_merge fleet/zz-rw1
    at $((3 * DAY)); ct reconcile --act
    eq rework "$(stage_of ZZ-RW1)" "R8 rework task not auto-landed"

    log_step "REVIEW 3 sqlite errors exit 2 with one line, reconcile keeps summary + heartbeat"
    python3 -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute("DROP TABLE alerts"); c.commit()' "$CFN_TASKS_DB"
    rm -f "$CFN_TASKS_HEARTBEAT"
    ct show ZZ-M1
    eq 2 "$RC" "R3 show on a broken ledger exits 2"
    hasnt "$OUT" "Traceback" "R3 show prints no traceback"
    eq 1 "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" "R3 show prints one line"
    at $((6 * DAY)); ct reconcile --act
    eq 2 "$RC" "R3 reconcile on a broken ledger exits 2"
    hasnt "$OUT" "Traceback" "R3 reconcile prints no traceback"
    has "$OUT" "probe_failures=" "R3 reconcile still prints its summary line"
    if [ -s "$CFN_TASKS_HEARTBEAT" ]; then eq yes yes "R3 heartbeat still written"; else eq written missing "R3 heartbeat still written"; fi
}

# ---------------------------------------------------------------- MDTWII dry-trial feedback
test_trial_feedback() {
    log_step "TRIAL 1 GIVEN seed records without evidence time"
    fresh_env trial
    at $((10 * DAY))
    echo '[{"id":"ZZ-T1","title":"no time","stage":"passed"}]' > "$T/nots.json"
    ct import --json "$T/nots.json" --seed
    eq 1 "$RC" "T1 seed record without stage_since refused"
    has "$OUT" "missing=[stage_since" "T1 refusal names stage_since"
    eq "" "$(sql "SELECT id FROM tasks WHERE id='ZZ-T1'")" "T1 refused record created nothing"
    at 0; ct import --json "$T/nots.json" --seed --since-now
    eq 0 "$RC" "T1 --since-now accepts it"
    has "$OUT" "WARN ZZ-T1" "T1 --since-now warns"
    at $((10 * DAY))
    log_step "TRIAL 1 stage_since_from a file's mtime"
    touch -d '@'"$((T0 + 2 * DAY))" "$T/pass-verdict.md"
    printf '[{"id":"ZZ-T2","title":"f","stage":"passed","stage_since_from":{"file":"%s"}},{"id":"ZZ-T3","title":"g","stage":"passed","stage_since_from":{"file":"%s"}}]' \
        "$T/pass-verdict.md" "$T/no-such-file.md" > "$T/fromfile.json"
    ct import --json "$T/fromfile.json" --seed
    eq 1 "$RC" "T1 a missing evidence file refuses that record"
    eq 2025-12-03T00:00:00Z "$(sql "SELECT stage_since FROM tasks WHERE id='ZZ-T2'")" "T1 stage_since taken from the file mtime"
    eq "" "$(sql "SELECT id FROM tasks WHERE id='ZZ-T3'")" "T1 missing-file record created nothing"
    has "$OUT" "ZZ-T3" "T1 refusal names the record"

    log_step "TRIAL 2 reconcile --quiet: one line per breach + summary"
    write_policy '{"mail":{"enabled":false},"main_ref":{"remote":""}}'
    at $((10 * DAY)); ct reconcile --act --quiet
    hasnt "$OUT" "MAIL" "T2 quiet prints no mail block"
    hasnt "$OUT" "snooze" "T2 quiet prints no snooze hint"
    hasnt "$OUT" "resolve" "T2 quiet prints no move hint"
    eq 2 "$(grep -c '^BREACH' <<<"$OUT" || true)" "T2 one line per breach"
    eq 3 "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" "T2 breach lines + summary only"
    has "$OUT" "BREACH ZZ-T2 stage=passed owner=landing age=192.0h over_sla=168.0h" "T2 breach line carries id stage owner age over-SLA"
    has "$OUT" "tasks=2 open=2 breaches=2" "T2 summary line"

    log_step "TRIAL 3 hints once per alert group"
    write_policy '{"main_ref":{"remote":""}}'
    at $((10 * DAY + HOUR)); ct reconcile --act
    eq 1 "$(mails)" "T3 one grouped mail"
    eq 1 "$(grep -o 'snooze' "$MAIL_LOG" | wc -l | tr -d ' ')" "T3 snooze hint once in the group mail"
    eq 1 "$(grep -o 'resolve' "$MAIL_LOG" | wc -l | tr -d ' ')" "T3 move hint once in the group mail"
    write_policy '{"mail":{"enabled":false},"main_ref":{"remote":""}}'
    echo '[{"id":"ZZ-T4","title":"h","stage":"passed","owner":"master","stage_since":"'"$T0"'"}]' > "$T/t4.json"
    ct import --json "$T/t4.json" --seed
    at $((10 * DAY + 2 * HOUR)); ct reconcile --act
    eq 1 "$(grep -c 'MAIL dry to=landing-desk@test' <<<"$OUT" || true)" "T3 changed group printed once"
    eq "$(grep -c '^MAIL dry' <<<"$OUT" || true)" "$(grep -o 'snooze' <<<"$OUT" | wc -l | tr -d ' ')" "T3 one hint per group, not per task"
    at $((10 * DAY + 3 * HOUR)); ct reconcile --act
    hasnt "$OUT" "MAIL dry" "T3 unchanged dry group not reprinted next run"
}

# ---------------------------------------------------------------- MDTWII bug: one ledger path resolver
test_ledger_resolver() {
    log_step "PATH GIVEN no CFN_TASKS_DB and a repo policy with a ledger key"
    fresh_env resolver
    mkdir -p "$T/work/.cfn-tasks" "$T/fakehome"
    printf '{"ledger": "~/cache/tasks/ledger.db", "main_ref": {"remote": ""}}\n' > "$T/work/.cfn-tasks/policy.json"
    git -C "$T/work" worktree add -q "$T/wt" -b wt-branch
    run_in() { local dir=$1; shift; OUT=$(cd "$dir" && env -u CFN_TASKS_DB -u CFN_TASKS_REPO -u CFN_TASKS_POLICY HOME="$T/fakehome" XDG_STATE_HOME="$T/xdg" "$CLI" "$@" 2>&1) && RC=0 || RC=$?; }
    at 0
    run_in "$T/work" add ZZ-PATH1 --title path --stage passed
    eq 0 "$RC" "PATH add via policy ledger key"
    if [ -f "$T/fakehome/cache/tasks/ledger.db" ]; then eq yes yes "PATH policy ledger (~ expanded) used"; else eq created missing "PATH policy ledger (~ expanded) used"; fi
    run_in "$T/wt" show ZZ-PATH1
    eq 0 "$RC" "PATH show from a linked worktree finds the same ledger"
    has "$OUT" '"id": "ZZ-PATH1"' "PATH worktree show returns the task"
    run_in "$T/wt" list
    eq 0 "$RC" "PATH list from the worktree uses the same resolver"
    at $((3 * DAY)); run_in "$T/wt" reconcile --quiet
    has "$OUT" "BREACH ZZ-PATH1" "PATH reconcile from the worktree uses the same resolver"
    run_in "$T/wt" where
    has "$OUT" "policy" "PATH where names the rule"
    log_step "PATH CFN_TASKS_DB beats the policy key; not-found names the rule"
    OUT=$(cd "$T/work" && env -u CFN_TASKS_REPO -u CFN_TASKS_POLICY CFN_TASKS_DB="$T/nowhere/ledger.db" HOME="$T/fakehome" "$CLI" list 2>&1) && RC=0 || RC=$?
    eq 2 "$RC" "PATH missing env ledger exits 2"
    has "$OUT" "chosen by CFN_TASKS_DB" "PATH not-found names CFN_TASKS_DB"
    rm "$T/work/.cfn-tasks/policy.json"
    run_in "$T/work" show ZZ-PATH1
    eq 2 "$RC" "PATH no policy key falls back to XDG (absent here)"
    has "$OUT" "chosen by XDG default" "PATH not-found names the XDG rule"
    has "$OUT" "$T/xdg/cfn-tasks/" "PATH XDG path printed"
    printf '{"ledger": "%s/other.db"}\n' "$T" > "$T/work/.cfn-tasks/policy.json"
    run_in "$T/work" show ZZ-PATH1
    has "$OUT" "chosen by policy" "PATH not-found names the policy rule"

    log_step "QUIET breach lines name the blocker"
    fresh_env blockers
    write_policy '{"main_ref":{"remote":""}}'
    at 0
    ct add ZZ-DEP1 --title dep
    ct add ZZ-BL1 --title blocked
    ct move ZZ-BL1 blocked --reason "waits on save format" --until $((T0 + DAY)) --blocked-by ZZ-DEP1
    ct add ZZ-WT1 --title waiting --stage passed
    at $((3 * DAY)); ct reconcile --quiet
    has "$OUT" "BREACH ZZ-BL1" "QUIET blocked task breaches past until"
    has "$(grep '^BREACH ZZ-BL1' <<<"$OUT")" "blocked_by=[ZZ-DEP1]" "QUIET blocked line names blocked_by ids"
    has "$(grep '^BREACH ZZ-BL1' <<<"$OUT")" "reason='waits on save format'" "QUIET blocked line carries the reason"
    has "$(grep '^BREACH ZZ-WT1' <<<"$OUT")" "waiting_on=landing" "QUIET unblocked line names the waiting-on party"
}

# ---------------------------------------------------------------- MDTWII bug: non-utf-8 diffs
test_non_utf8_diff() {
    log_step "UTF8 GIVEN a two-commit branch adding latin-1 bytes (0xea), landed by squash"
    fresh_env utf8
    git -C "$T/work" checkout -q -b fleet/zz-u1 main
    printf 'caf\xea au lait\n' > "$T/work/latin1.txt"; git -C "$T/work" add latin1.txt; git -C "$T/work" commit -qm u-a
    printf 'cr\xeape\n' >> "$T/work/latin1.txt"; git -C "$T/work" add latin1.txt; git -C "$T/work" commit -qm u-b
    local sha; sha=$(git -C "$T/work" rev-parse HEAD)
    git -C "$T/work" checkout -q main
    echo other > "$T/work/other.txt"; git -C "$T/work" add other.txt; git -C "$T/work" commit -qm other
    git -C "$T/work" merge -q --squash fleet/zz-u1 >/dev/null && git -C "$T/work" commit -qm "squash zz-u1"
    git -C "$T/work" push -q origin main
    at 0; ct add ZZ-U1 --title latin1 --stage landing --sha "$sha"
    at $((2 * DAY)); ct reconcile --act
    hasnt "$OUT" "codec can't decode" "UTF8 reconcile does not crash on non-utf-8 diff bytes"
    eq landed "$(stage_of ZZ-U1)" "UTF8 squashed latin-1 change still matched patch-equivalent"
    has "$(sql "SELECT evidence FROM events WHERE task_id='ZZ-U1' AND to_stage='landed'")" '"method": "patch-id"' "UTF8 matched by patch-id"
}

# ---------------------------------------------------------------- owner rename + team queries
test_owner_rename() {
    log_step "OWNER GIVEN open tasks owned by an old session name"
    fresh_env owners
    write_policy '{"main_ref":{"remote":""},"stages":{"passed":{"owner_role":null,"fallback_role":null}}}'
    at 0
    ct add ZZ-O1 --title a --stage passed --owner old-master
    ct add ZZ-O2 --title b --stage review --owner old-master
    ct add ZZ-O3 --title c --stage passed --owner someone-else
    ct add ZZ-O4 --title d --stage dropped --owner old-master --reason fixture
    ct assign ZZ-O3 mdtwii-master
    eq 0 "$RC" "OWNER assign accepts a session name like mdtwii-master"
    eq mdtwii-master "$(sql "SELECT owner FROM tasks WHERE id='ZZ-O3'")" "OWNER assign stored the session name"
    python3 -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute("UPDATE tasks SET fallback=? WHERE id=?", ("old-master","ZZ-O3")); c.commit()' "$CFN_TASKS_DB"
    ct owner rename old-master mdtwii-master
    eq 0 "$RC" "OWNER rename exits 0"
    has "$OUT" "renamed=3" "OWNER rename reports owner + fallback changes"
    eq "mdtwii-master|mdtwii-master" "$(sql "SELECT group_concat(owner,'|') FROM tasks WHERE id IN ('ZZ-O1','ZZ-O2')")" "OWNER open tasks renamed"
    eq mdtwii-master "$(sql "SELECT fallback FROM tasks WHERE id='ZZ-O3'")" "OWNER fallback renamed too"
    eq old-master "$(sql "SELECT owner FROM tasks WHERE id='ZZ-O4'")" "OWNER terminal tasks untouched"
    eq 3 "$(sql "SELECT count(*) FROM events WHERE field IN ('owner','fallback') AND old='old-master' AND new='mdtwii-master'")" "OWNER one event per changed field"
    ct owner rename old-master 'bad name;x'
    eq 1 "$RC" "OWNER rename refuses an invalid new name"
    ct owner rename nobody-here mdtwii-master
    eq 1 "$RC" "OWNER rename with no matching open task exits 1"
    has "$OUT" "missing=[nobody-here]" "OWNER rename names the unmatched owner"
}

test_team_queries() {
    log_step "QUERY GIVEN a small ledger"
    fresh_env queries
    write_policy '{"main_ref":{"remote":""},"queries":{"mine":"SELECT id, stage FROM tasks WHERE owner = '"'"'landing'"'"' ORDER BY id","sneaky":"DELETE FROM tasks WHERE id = '"'"'ZZ-Q1'"'"'","chained":"SELECT 1; DELETE FROM tasks WHERE id = '"'"'ZZ-Q1'"'"'","cte":"WITH x AS (SELECT 1) DELETE FROM tasks WHERE id = '"'"'ZZ-Q1'"'"'"}}'
    at 0
    ct add ZZ-Q0 --title dep
    ct add ZZ-Q1 --title one --stage passed
    ct add ZZ-Q2 --title two --stage landing
    ct add ZZ-Q3 --title blocked
    ct move ZZ-Q3 blocked --reason "waits for q0" --until $((T0 + DAY)) --blocked-by ZZ-Q0
    ct note ZZ-Q1 "fixture note"
    at $((3 * DAY))
    log_step "QUERY views exist in the schema"
    eq "v_by_owner v_open v_overdue v_recent v_waiting_on" "$(sql "SELECT group_concat(name,' ') FROM (SELECT name FROM sqlite_master WHERE type='view' ORDER BY name)")" "QUERY five read-only views created with the schema"
    ct query v_open --tsv
    eq 0 "$RC" "QUERY v_open runs"
    has "$OUT" "overdue_minutes" "QUERY v_open has overdue minutes"
    has "$OUT" "waiting_on" "QUERY v_open has waiting_on"
    has "$OUT" "last_evidence" "QUERY v_open has last evidence"
    ct query v_overdue --json
    has "$OUT" '"id": "ZZ-Q1"' "QUERY v_overdue lists the overdue task"
    ct query v_waiting_on --tsv
    has "$OUT" "ZZ-Q3	ZZ-Q0" "QUERY v_waiting_on shows what blocks"
    ct query v_by_owner --tsv
    has "$OUT" "landing	passed	1" "QUERY v_by_owner counts per owner per stage"
    ct query v_recent --tsv
    eq 0 "$RC" "QUERY v_recent runs"
    ct query mine --json
    eq 0 "$RC" "QUERY saved query runs"
    has "$OUT" '"id": "ZZ-Q2"' "QUERY saved query returns rows"
    ct query sneaky
    eq 1 "$RC" "QUERY write statement in a saved query refused"
    has "$OUT" "SELECT-only" "QUERY refusal says SELECT-only"
    ct query chained
    eq 1 "$RC" "QUERY chained statement refused"
    ct query cte
    eq 1 "$RC" "QUERY WITH ... DELETE refused (read-only connection)"
    eq 1 "$(sql "SELECT count(*) FROM tasks WHERE id='ZZ-Q1'")" "QUERY refused queries changed nothing"
    ct query no-such-view
    eq 1 "$RC" "QUERY unknown name refused"
    has "$OUT" "missing=[no-such-view]" "QUERY unknown name named"
    log_step "STATUS one-screen summary"
    ct status
    eq 0 "$RC" "STATUS exits 0"
    has "$OUT" "passed=1" "STATUS counts per stage"
    has "$OUT" "OVERDUE ZZ-Q1" "STATUS lists overdue tasks"
    ct status --owner landing --json
    has "$OUT" '"mine"' "STATUS --json has my tasks"
    has "$OUT" '"ZZ-Q2"' "STATUS --owner lists that owner's tasks"
    ct status --stage blocked
    has "$OUT" "ZZ-Q3" "STATUS --stage filters"
}

# ---------------------------------------------------------------- AC10
writer() {
    local p=$1 i
    # barrier: both writers exist before either writes, so the runs overlap
    touch "$T/ready.$p"
    while [ ! -f "$T/ready.A" ] || [ ! -f "$T/ready.B" ]; do sleep 0.05; done
    date +%s%N > "$T/start.$p"
    for i in $(seq 1 50); do
        if [ $((i % 2)) -eq 1 ]; then "$CLI" add "ZZ-C$p-$i" --title "c $p $i" >/dev/null || return 1
        else "$CLI" note ZZ-SHARED "writer $p note $i" >/dev/null || return 1; fi
    done
    date +%s%N > "$T/end.$p"
}
test_ac10_concurrent_writers() {
    log_step "AC10 GIVEN two processes writing 50 times each"
    fresh_env ac10
    at 0; ct add ZZ-SHARED --title shared
    local pa pb ra=0 rb=0
    writer A & pa=$!
    writer B & pb=$!
    wait "$pa" || ra=$?
    wait "$pb" || rb=$?
    eq "0 0" "$ra $rb" "AC10 both writers exit 0"
    local overlap=no
    if [ "$(cat "$T/start.A")" -lt "$(cat "$T/end.B")" ] && [ "$(cat "$T/start.B")" -lt "$(cat "$T/end.A")" ]; then overlap=yes; fi
    eq yes "$overlap" "AC10 the two writers ran at the same time"
    eq 51 "$(sql "SELECT count(*) FROM tasks")" "AC10 50 adds + 1 shared task, none lost"
    eq 50 "$(sql "SELECT count(*) FROM events WHERE task_id='ZZ-SHARED' AND field='note'")" "AC10 50 notes on the shared task, none lost"
}

# ---------------------------------------------------------------- batch B1: planning, actor, refs, evidence, gantt
# make_v0_ledger <path>: a ledger in the pre-B1 (user_version 0) shape, one blocked task.
make_v0_ledger() {
    python3 - "$1" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.executescript("""
CREATE TABLE tasks(id TEXT PRIMARY KEY, project TEXT, title TEXT, kind TEXT NOT NULL DEFAULT 'task',
  stage TEXT NOT NULL, owner TEXT, fallback TEXT, stage_since TEXT NOT NULL, deadline_at TEXT, next_check_at TEXT,
  reason TEXT, until_at TEXT, deps TEXT NOT NULL DEFAULT '[]', refs TEXT NOT NULL DEFAULT '{}',
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL);
CREATE TABLE events(seq INTEGER PRIMARY KEY AUTOINCREMENT, task_id TEXT NOT NULL, at TEXT NOT NULL, actor TEXT,
  from_stage TEXT, to_stage TEXT, field TEXT, old TEXT, new TEXT, evidence TEXT, note TEXT);
CREATE TABLE alerts(task_id TEXT NOT NULL, stage TEXT NOT NULL, level INTEGER NOT NULL, key TEXT NOT NULL,
  first_at TEXT NOT NULL, last_at TEXT NOT NULL, count INTEGER NOT NULL DEFAULT 1,
  delivered_to TEXT NOT NULL DEFAULT '[]', PRIMARY KEY(task_id, stage, key));
CREATE TABLE aliases(alias TEXT PRIMARY KEY, task_id TEXT NOT NULL);
CREATE TABLE held_imports(import_id TEXT PRIMARY KEY, source TEXT, first_at TEXT NOT NULL, last_at TEXT NOT NULL,
  payload TEXT NOT NULL);
INSERT INTO tasks(id, title, stage, stage_since, until_at, reason, deps, created_at, updated_at)
  VALUES('ZZ-OLD', 'old', 'blocked', '2025-12-01T00:00:00Z', '2025-12-09T00:00:00Z', 'old block', '["ZZ-OLDDEP"]',
         '2025-12-01T00:00:00Z', '2025-12-01T00:00:00Z');
INSERT INTO aliases VALUES('zz-old', 'ZZ-OLD');
""")
c.commit()
PY
}

test_b1_planning() {
    log_step "G1 GIVEN planning fields on add and set"
    fresh_env b1plan
    write_policy '{"main_ref":{"remote":""}}'
    at 0
    ct add ZZ-P1 --title plan --group art --plan-start 2025-12-02 --plan-end 2025-12-04 --estimate 90 --notes "first pass" --attrs '{"lane":"a"}'
    eq 0 "$RC" "G1 add with planning fields exits 0"
    eq "art|2025-12-02T00:00:00Z|2025-12-04T00:00:00Z|90|first pass" "$(sql "SELECT grp, plan_start, plan_end, estimate, notes FROM tasks WHERE id='ZZ-P1'")" "G1 planning fields stored"
    ct set ZZ-P1 estimate=120 group=code attrs.size=L
    eq 0 "$RC" "G1 set exits 0"
    eq "code|120" "$(sql "SELECT grp, estimate FROM tasks WHERE id='ZZ-P1'")" "G1 set changed group and estimate"
    has "$(sql "SELECT attrs FROM tasks WHERE id='ZZ-P1'")" '"size": "L"' "G1 attrs.k merges one key"
    has "$(sql "SELECT attrs FROM tasks WHERE id='ZZ-P1'")" '"lane": "a"' "G1 attrs merge keeps the other keys"
    eq 3 "$(sql "SELECT count(*) FROM events WHERE task_id='ZZ-P1' AND field IN ('estimate','group','attrs')")" "G1 one event per changed field"
    ct set ZZ-P1 colour=red
    eq 1 "$RC" "G1 unknown field refused"
    has "$OUT" "unexpected=[colour]" "G1 refusal names the field"
    ct set ZZ-P1 estimate=lots
    eq 1 "$RC" "G1 non-integer estimate refused"
    ct set ZZ-P1 plan_end=2025-12-01
    eq 1 "$RC" "G1 plan_end before plan_start refused"
    eq 3 "$(sql "PRAGMA user_version")" "G1 new ledger is schema version 3"

    log_step "G1 WHEN a v0 ledger is written by this version"
    make_v0_ledger "$T/v0.db"
    OUT=$(CFN_TASKS_DB="$T/v0.db" "$CLI" set ZZ-OLD estimate=5 2>&1) && RC=0 || RC=$?
    eq 0 "$RC" "G1 set on a v0 ledger migrates and writes"
    OUT=$(CFN_TASKS_DB="$T/v0.db" "$CLI" list 2>&1) && RC=0 || RC=$?
    eq 0 "$RC" "G1 a second open of the migrated ledger is a no-op"
    eq "3|5|[\"ZZ-OLDDEP\"]" "$(CFN_TASKS_DB="$T/v0.db" sql "SELECT (SELECT user_version FROM pragma_user_version), estimate, blocked_by FROM tasks WHERE id='ZZ-OLD'")" "G1 migration: version 3, columns added, blocked deps copied to blocked_by"

    log_step "G3 actor: --actor, CFN_TASKS_ACTOR, mailbox whoami, else cli"
    ct note ZZ-P1 "flagged" --actor lane-7
    eq lane-7 "$(sql "SELECT actor FROM events WHERE task_id='ZZ-P1' AND note='flagged'")" "G3 --actor stored in events.actor"
    OUT=$(CFN_TASKS_ACTOR=env-actor "$CLI" note ZZ-P1 by-env 2>&1) || true
    eq env-actor "$(sql "SELECT actor FROM events WHERE task_id='ZZ-P1' AND note='by-env'")" "G3 CFN_TASKS_ACTOR is the default"
    printf '#!/usr/bin/env bash\necho owner=someone\necho session=sess-9\necho address=x@y\n' > "$T/whoami.sh"; chmod +x "$T/whoami.sh"
    OUT=$(CFN_TASKS_WHOAMI_CMD="$T/whoami.sh" "$CLI" note ZZ-P1 by-whoami 2>&1) || true
    eq sess-9 "$(sql "SELECT actor FROM events WHERE task_id='ZZ-P1' AND note='by-whoami'")" "G3 mailbox whoami session is the next default"
    ct note ZZ-P1 by-default
    eq cli "$(sql "SELECT actor FROM events WHERE task_id='ZZ-P1' AND note='by-default'")" "G3 cli when nothing else answers"
    ct note ZZ-P1 x --actor 'bad;actor'
    eq 1 "$RC" "G3 invalid actor refused"
    OUT=$(env -u CFN_TASKS_NOW "$CLI" note ZZ-P1 recent --actor lane-8 2>&1) || true  # v_recent uses the wall clock
    ct query v_recent --tsv
    has "$OUT" "lane-8" "G3 v_recent shows the actor"

    log_step "G4 refs: --ref on add/move/set, history per key"
    ct move ZZ-P1 building --ref lane=lane-1 --ref batch=B7 --actor lane-7
    eq 0 "$RC" "G4 move with --ref exits 0"
    ct set ZZ-P1 --ref lane=lane-2
    eq 0 "$RC" "G4 set --ref exits 0"
    eq 2 "$(sql "SELECT count(*) FROM ref_history WHERE task_id='ZZ-P1' AND key='lane'")" "G4 two lanes recorded over time"
    eq "lane-1|lane-7" "$(sql "SELECT value, actor FROM ref_history WHERE task_id='ZZ-P1' AND key='lane' ORDER BY rowid LIMIT 1")" "G4 history row carries the actor"
    eq "lane-2|B7" "$(sql "SELECT json_extract(refs,'\$.lane'), json_extract(refs,'\$.batch') FROM tasks WHERE id='ZZ-P1'")" "G4 current refs are the latest per key"
    ct add ZZ-P2 --title second --group art --ref batch=B8 --plan-start 2025-12-01 --plan-end 2025-12-02
    eq B8 "$(sql "SELECT json_extract(refs,'\$.batch') FROM tasks WHERE id='ZZ-P2'")" "G4 add --ref"
    ct show ZZ-P1
    has "$OUT" '"ref_history"' "G4 show lists ref history"

    log_step "G5 evidence: an evidence-only event"
    local n; n=$(sql "SELECT count(*) FROM events WHERE task_id='ZZ-P1' AND field='stage'")
    ct evidence ZZ-P1 build=ok landed=true
    eq 0 "$RC" "G5 evidence exits 0"
    eq building "$(stage_of ZZ-P1)" "G5 evidence never moves the stage"
    eq "$n" "$(sql "SELECT count(*) FROM events WHERE task_id='ZZ-P1' AND field='stage'")" "G5 no stage event"
    has "$(sql "SELECT evidence FROM events WHERE task_id='ZZ-P1' AND field='evidence'")" '"build": "ok"' "G5 evidence recorded"
    ct evidence ZZ-P1
    eq 1 "$RC" "G5 evidence without k=v refused"

    log_step "G13 list --batch and probes see refs.batch"
    ct list --batch B7
    has "$OUT" "ZZ-P1" "G13 list --batch shows the batch"
    hasnt "$OUT" "ZZ-P2" "G13 list --batch hides other batches"
    printf '#!/usr/bin/env bash\ncat > "%s"\necho "{}"\n' "$T/probe-input.json" > "$T/spy.sh"; chmod +x "$T/spy.sh"
    write_policy '{"main_ref":{"remote":""},"stages":{"building":{"probe":"spy"}},"probes":{"spy":"'"$T/spy.sh"'"}}'
    ct reconcile
    has "$(cat "$T/probe-input.json" 2>/dev/null)" '"batch": "B7"' "G13 probe input carries refs.batch"
    has "$(cat "$T/probe-input.json" 2>/dev/null)" '"group": "code"' "G13 probe input carries the group"

    log_step "GANTT export --format gantt"
    write_policy '{"main_ref":{"remote":""}}'
    at $((2 * DAY))
    ct export --format gantt
    eq 0 "$RC" "GANTT export exits 0"
    eq "ZZ-P2,ZZ-P1" "$(python3 -c 'import json,sys; print(",".join(r["id"] for r in json.load(sys.stdin)))' <<<"$OUT" 2>&1)" "GANTT rows sorted by group then plan_start"
    eq "deps,estimate,group,id,notes,overdue_min,owner,plan_end,plan_start,stage,title,attrs" "$(python3 -c 'import json,sys; r=json.load(sys.stdin)[0]; k=sorted(x for x in r if x!="attrs"); print(",".join(k+["attrs"]))' <<<"$OUT" 2>&1)" "GANTT row has every column"
    eq 1440 "$(python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["overdue_min"])' <<<"$OUT" 2>&1)" "GANTT overdue_min past plan_end"
}

test_b1_import() {
    log_step "G2 GIVEN history rows: landed on main, landed not on main, no sha, dropped"
    fresh_env b1hist
    local sha_on sha_off
    sha_on=$(branch_commit fleet/zz-h1 h1.txt); land_merge fleet/zz-h1
    sha_off=$(branch_commit fleet/zz-h2 h2.txt)
    cat > "$T/hist.json" <<JSON
[{"id":"ZZ-H1","title":"a","stage":"landed","refs":{"sha":"$sha_on"},"evidence_source":"report.md"},
 {"id":"ZZ-H2","title":"b","stage":"landed","refs":{"sha":"$sha_off"}},
 {"id":"ZZ-H3","title":"c","stage":"landed"},
 {"id":"ZZ-H4","title":"d","stage":"dropped","reason":"superseded"},
 {"id":"ZZ-H5","title":"e","stage":"passed"}]
JSON
    mkdir -p "$T/shim"
    # shellcheck disable=SC2016  # the generated script's own text stays literal
    printf '#!/usr/bin/env bash\necho "$*" >> "%s"\nexec %s "$@"\n' "$T/git-calls.log" "$(command -v git)" > "$T/shim/git"
    chmod +x "$T/shim/git"
    at 0; OUT=$(PATH="$T/shim:$PATH" "$CLI" import --json "$T/hist.json" --history 2>&1) && RC=0 || RC=$?
    eq 1 "$RC" "G2 a non-terminal history row is refused (exit 1)"
    has "$OUT" "ZZ-H5" "G2 refusal names the non-terminal row"
    eq "landed|landed|landed|dropped" "$(sql "SELECT group_concat(stage,'|') FROM (SELECT stage FROM tasks ORDER BY id)")" "G2 terminal rows stored, none refused for lacking proof"
    has "$(sql "SELECT evidence FROM events WHERE task_id='ZZ-H1'")" '"verified": 1' "G2 landed sha verified=1"
    has "$(sql "SELECT evidence FROM events WHERE task_id='ZZ-H1'")" '"evidence_source": "report.md"' "G2 evidence_source kept"
    has "$(sql "SELECT evidence FROM events WHERE task_id='ZZ-H2'")" '"verified": 0' "G2 sha not on main stored verified=0"
    has "$(sql "SELECT evidence FROM events WHERE task_id='ZZ-H3'")" '"verified": 0' "G2 row without sha stored verified=0"
    eq 1 "$(grep -c ' fetch ' "$T/git-calls.log" || true)" "G2 one fetch for the whole import"

    log_step "G8 collisions within one import and onto existing tasks"
    fresh_env b1coll
    write_policy '{"main_ref":{"remote":""}}'
    at 0
    ct add ZZ-E1 --title e1; ct add ZZ-E2 --title e2
    echo '[{"id":"ZZ-C1","title":"x"},{"id":"fleet/zz-c1","title":"y"},{"id":"ZZ-E1","title":"z","aliases":["ZZ-E2"]},{"id":"ZZ-C2","title":"ok"}]' > "$T/coll.json"
    ct import --json "$T/coll.json" --seed --since-now
    eq 1 "$RC" "G8 collisions exit 1"
    has "$OUT" "collisions=[ZZ-C1, fleet/zz-c1, ZZ-E1]" "G8 collisions listed"
    has "$OUT" "missing=[" "G8 missing= printed"
    has "$OUT" "unexpected=[" "G8 unexpected= printed"
    eq 3 "$(sql "SELECT count(*) FROM held_imports WHERE reason='collision'")" "G8 colliding rows held with reason collision"
    eq "" "$(sql "SELECT id FROM tasks WHERE id='ZZ-C1'")" "G8 colliding row created nothing"
    eq ZZ-C2 "$(sql "SELECT id FROM tasks WHERE id='ZZ-C2'")" "G8 clean row still created"
    eq e1 "$(sql "SELECT title FROM tasks WHERE id='ZZ-E1'")" "G8 existing task untouched"

    log_step "G10 upsert updates deps, blocked_by, refs, planning fields"
    ct add ZZ-U0 --title dep; ct add ZZ-U9 --title dep2
    ct add ZZ-U1 --title u1
    ct add ZZ-U2 --title u2
    ct move ZZ-U2 blocked --reason r --until $((T0 + DAY)) --blocked-by ZZ-U0
    echo '[{"id":"ZZ-U1","deps":["ZZ-U0"],"refs":{"lane":"l9"},"estimate":30,"group":"g1"},{"id":"ZZ-U2","title":"u2 renamed","deps":["ZZ-U9"]},{"id":"ZZ-U4","title":"seeded","stage":"blocked","reason":"r","until":"'"$((T0 + DAY))"'","blocked_by":["ZZ-U0"],"stage_since":"'"$T0"'"}]' > "$T/up.json"
    ct import --json "$T/up.json" --seed
    eq 0 "$RC" "G10 upsert import exits 0"
    eq '["ZZ-U0"]|30|g1|l9' "$(sql "SELECT deps, estimate, grp, json_extract(refs,'\$.lane') FROM tasks WHERE id='ZZ-U1'")" "G10 deps, planning fields and refs upserted"
    eq 4 "$(sql "SELECT count(*) FROM events WHERE task_id='ZZ-U1' AND field IN ('deps','estimate','group','refs.lane')")" "G10 one event per changed field"
    eq 'blocked|["ZZ-U0"]|u2 renamed' "$(sql "SELECT stage, blocked_by, title FROM tasks WHERE id='ZZ-U2'")" "G10 upsert of a blocked task keeps its stage and blocked_by when the record does not set them"
    eq '["ZZ-U0"]' "$(sql "SELECT blocked_by FROM tasks WHERE id='ZZ-U4'")" "G10 import accepts blocked_by on seed"
    echo '[{"id":"ZZ-U2","blocked_by":["ZZ-U9"]}]' > "$T/up2.json"
    ct import --json "$T/up2.json"
    eq 'blocked|["ZZ-U9"]' "$(sql "SELECT stage, blocked_by FROM tasks WHERE id='ZZ-U2'")" "G10 a record that sets blocked_by replaces it in place"
    eq 1 "$(sql "SELECT count(*) FROM events WHERE task_id='ZZ-U2' AND field='blocked_by'")" "G10 blocked_by change is one event"

    log_step "G11 held list / bind / create / drop"
    echo '[{"id":"ZZ-HX","title":"hx"},{"id":"ZZ-HY","title":"hy","stage_since":"'"$T0"'"},{"id":"ZZ-HZ","title":"hz"}]' > "$T/held.json"
    ct import --json "$T/held.json"
    ct held list
    eq 0 "$RC" "G11 held list exits 0"
    has "$OUT" "ZZ-HX" "G11 held list shows held rows"
    ct held bind ZZ-HX ZZ-U1
    eq 0 "$RC" "G11 held bind exits 0"
    ct show ZZ-HX
    has "$OUT" '"id": "ZZ-U1"' "G11 bound held id is now an alias"
    ct held create ZZ-HY
    eq 0 "$RC" "G11 held create exits 0"
    eq hy "$(sql "SELECT title FROM tasks WHERE id='ZZ-HY'")" "G11 held create made the task from the record"
    ct held drop ZZ-HZ
    eq 1 "$RC" "G11 held drop without a reason refused"
    ct held drop ZZ-HZ --reason "not ours"
    eq 0 "$RC" "G11 held drop with a reason"
    ct held list
    hasnt "$OUT" "ZZ-HX" "G11 bound row leaves the list"
    hasnt "$OUT" "ZZ-HZ" "G11 dropped row leaves the list"
    eq "dropped|not ours" "$(sql "SELECT state, resolution FROM held_imports WHERE import_id='ZZ-HZ'")" "G11 drop keeps the row with its reason"
}

test_b1_block_conditions() {
    log_step "G7 GIVEN a condition probed by policy and tasks blocked on it"
    fresh_env b1cond
    printf '#!/usr/bin/env bash\ncat >/dev/null\nif [ -f "%s" ]; then echo "{\\"cond:assets\\": {\\"met\\": true}}"; else echo "{\\"cond:assets\\": {\\"met\\": false}}"; fi\n' "$T/cond-met" > "$T/condprobe.sh"
    chmod +x "$T/condprobe.sh"
    write_policy '{"main_ref":{"remote":""},"probes":{"cond-probe":"'"$T/condprobe.sh"'"}}'
    at 0
    ct cond add assets --probe cond-probe
    eq 0 "$RC" "G7 cond add exits 0"
    ct add ZZ-B0 --title dep --stage building --sha "$(git -C "$T/work" rev-parse main)"
    ct add ZZ-B1 --title b1 --stage building
    ct add ZZ-B3 --title b3 --stage review
    ct block ZZ-B1 --by cond:assets --reason "needs assets"
    eq 1 "$RC" "BLOCK block without --until refused"
    has "$OUT" "--until" "BLOCK refusal names --until"
    ct block ZZ-B1 --by cond:assets --reason "needs assets" --until $((T0 + 5 * DAY))
    eq 0 "$RC" "G7 block exits 0"
    eq 'blocked|["cond:assets"]' "$(sql "SELECT stage, blocked_by FROM tasks WHERE id='ZZ-B1'")" "G7 blocked on the condition"
    ct block ZZ-B3 --by cond:assets,ZZ-B0 --reason both --until $((T0 + 5 * DAY))
    eq '["ZZ-B0", "cond:assets"]' "$(sql "SELECT blocked_by FROM tasks WHERE id='ZZ-B3'")" "G7 --by takes a comma list"
    ct block ZZ-B0 --by cond:nope --reason x --until $((T0 + DAY))
    eq 1 "$RC" "G7 unknown condition refused"
    has "$OUT" "missing=[cond:nope]" "G7 refusal names the condition"
    at $HOUR; ct reconcile --act
    eq blocked "$(stage_of ZZ-B1)" "G7 unmet condition keeps the block"
    eq unmet "$(sql "SELECT state FROM conditions WHERE name='assets'")" "G7 condition state recorded"
    touch "$T/cond-met"
    at $((2 * HOUR)); ct reconcile
    has "$OUT" "UNBLOCK ZZ-B1" "G7 dry run reports the unblock"
    eq blocked "$(stage_of ZZ-B1)" "G7 dry run writes nothing"
    at $((3 * HOUR)); ct reconcile --act
    eq building "$(stage_of ZZ-B1)" "G7 satisfied condition unblocks to the previous stage"
    has "$(sql "SELECT evidence FROM events WHERE task_id='ZZ-B1' AND to_stage='building' AND from_stage='blocked'")" "cond:assets" "G7 unblock event carries evidence"
    eq blocked "$(stage_of ZZ-B3)" "G7 a task also blocked on an unlanded task stays blocked"
    ct move ZZ-B0 landed
    at $((4 * HOUR)); ct reconcile --act
    eq review "$(stage_of ZZ-B3)" "G7 condition met + dep landed unblocks"

    log_step "BLOCK re-block replaces blocked_by in place"
    ct add ZZ-B4 --title b4 --stage building
    ct block ZZ-B4 --by ZZ-B1 --reason r --until $((T0 + 5 * DAY))
    ct block ZZ-B4 --by ZZ-B3
    eq 0 "$RC" "BLOCK block on a blocked task exits 0"
    eq 'blocked|["ZZ-B3"]' "$(sql "SELECT stage, blocked_by FROM tasks WHERE id='ZZ-B4'")" "BLOCK block replaces blocked_by without leaving the stage"
    ct move ZZ-B4 blocked --blocked-by ZZ-B1
    eq 0 "$RC" "BLOCK move blocked on a blocked task exits 0"
    has "$OUT" "blocked_by" "BLOCK move says blocked_by changed, not unchanged"
    eq '["ZZ-B1"]' "$(sql "SELECT blocked_by FROM tasks WHERE id='ZZ-B4'")" "BLOCK move --blocked-by replaces blocked_by"
    eq 2 "$(sql "SELECT count(*) FROM events WHERE task_id='ZZ-B4' AND field='blocked_by'")" "BLOCK one event per blocked_by change"
    eq 1 "$(sql "SELECT count(*) FROM events WHERE task_id='ZZ-B4' AND field='stage'")" "BLOCK still one stage event"
    ct block --help
    has "$OUT" "--reason and --until" "BLOCK help states --reason and --until"
    ct move --help
    has "$OUT" "--reason and --until" "BLOCK move help states --reason and --until"
    ct park --help
    has "$OUT" "--reason and --until" "BLOCK park help states --reason and --until"

    log_step "PARK needs a reason and an until"
    ct add ZZ-K1 --title k1 --stage building
    ct park ZZ-K1 --reason later
    eq 1 "$RC" "PARK without --until refused"
    ct park ZZ-K1 --reason later --until $((T0 + 9 * DAY))
    eq 0 "$RC" "PARK exits 0"
    eq parked "$(stage_of ZZ-K1)" "PARK moved to parked"

    log_step "G6 probe overrides by group"
    printf '#!/usr/bin/env bash\npython3 -c '"'"'import json,sys; print(json.dumps({t["id"]: {"landed": True} for t in json.load(sys.stdin)}))'"'"'\n' > "$T/art.sh"; chmod +x "$T/art.sh"
    write_policy '{"main_ref":{"remote":""},"probes":{"art-landed":"'"$T/art.sh"'"},"probe_overrides":[{"match":{"group":"art"},"stage":"landing","probe":"art-landed"}]}'
    ct add ZZ-A1 --title art --stage landing --group art
    ct add ZZ-A2 --title code --stage landing --group code
    ct add ZZ-A3 --title art3 --stage landing --group art
    ct move ZZ-A3 landed
    eq landed "$(stage_of ZZ-A3)" "G6 move landed uses the override probe"
    at $((5 * HOUR)); ct reconcile --act
    eq landed "$(stage_of ZZ-A1)" "G6 art task auto-landed by the override probe"
    eq landing "$(stage_of ZZ-A2)" "G6 other groups keep the stage probe"
    write_policy '{"main_ref":{"remote":""},"probe_overrides":[{"match":{"colour":"art"},"stage":"bogus","probe":"x"}]}'
    ct reconcile
    eq 2 "$RC" "G6 bad override refused at policy load"
    has "$OUT" "probe_overrides[0]" "G6 refusal names the override"
}

test_b1_policy() {
    log_step "G9 policy extends and git config pointer"
    fresh_env b1pol
    mkdir -p "$T/fakehome/shared" "$T/work/.cfn-tasks"
    printf '{"main_ref":{"remote":""},"queries":{"shared-q":"SELECT 1 AS one"}}\n' > "$T/fakehome/shared/policy.json"
    printf '{"extends":"~/shared/policy.json","queries":{"local-q":"SELECT 2 AS two"}}\n' > "$T/work/.cfn-tasks/policy.json"
    at 0; ct add ZZ-G1 --title g
    pol() { OUT=$(cd "$T/work" && env -u CFN_TASKS_POLICY -u CFN_TASKS_REPO HOME="$T/fakehome" "$CLI" "$@" 2>&1) && RC=0 || RC=$?; }
    pol query shared-q --tsv
    eq 0 "$RC" "G9 extended policy loaded"
    pol query local-q --tsv
    eq 0 "$RC" "G9 repo keys overlay the extended policy"
    pol where
    has "$OUT" "$T/fakehome/shared/policy.json" "G9 where prints the extends chain"
    printf '{"main_ref":{"remote":""},"queries":{"git-q":"SELECT 3 AS three"}}\n' > "$T/git-policy.json"
    git -C "$T/work" config cfn-tasks.policy "$T/git-policy.json"
    pol query git-q --tsv
    eq 0 "$RC" "G9 git config cfn-tasks.policy honoured"
    pol where
    has "$OUT" "git config cfn-tasks.policy" "G9 where names the git config rule"

    log_step "G12 SLAs per stage from policy"
    write_policy '{"main_ref":{"remote":""},"stages":{"building":{"sla_minutes":60},"review":{"sla_start":30,"sla_verdict":120}}}'
    ct add ZZ-S1 --title s --stage building
    eq 2025-12-01T01:00:00Z "$(sql "SELECT deadline_at FROM tasks WHERE id='ZZ-S1'")" "G12 building SLA from policy"
    at $HOUR; ct move ZZ-S1 review
    eq 2025-12-01T01:30:00Z "$(sql "SELECT deadline_at FROM tasks WHERE id='ZZ-S1'")" "G12 review deadline from sla_start"
    at $((HOUR + 10 * MIN)); ct evidence ZZ-S1 review_started=yes
    eq 2025-12-01T03:10:00Z "$(sql "SELECT deadline_at FROM tasks WHERE id='ZZ-S1'")" "G12 review_started evidence switches to sla_verdict"
    eq "ready,assigned,building,review,blocked,parked" "$(python3 -c 'import json,sys; s=json.load(open(sys.argv[1]))["stages"]; print(",".join(k for k in ("ready","assigned","building","review","blocked","parked") if k in s and s[k].get("sla_minutes") is None))' "$PROJECT_ROOT/.claude/skills/cfn-tasks/templates/policy.json" 2>&1)" "G12 template lists every pre-passed stage with a null SLA"
}

# ---------------------------------------------------------------- batch B1 review fixes
# make_v0_realistic <path>: a v0 ledger as a fleet would have it: triggers, old views, a blocked task
# whose deps are its blockers, an unblocked task with ordinary deps, events and alerts.
make_v0_realistic() {
    python3 - "$1" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.executescript("""
CREATE TABLE tasks(id TEXT PRIMARY KEY, project TEXT, title TEXT, kind TEXT NOT NULL DEFAULT 'task',
  stage TEXT NOT NULL, owner TEXT, fallback TEXT, stage_since TEXT NOT NULL, deadline_at TEXT, next_check_at TEXT,
  reason TEXT, until_at TEXT, deps TEXT NOT NULL DEFAULT '[]', refs TEXT NOT NULL DEFAULT '{}',
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL);
CREATE TABLE events(seq INTEGER PRIMARY KEY AUTOINCREMENT, task_id TEXT NOT NULL, at TEXT NOT NULL, actor TEXT,
  from_stage TEXT, to_stage TEXT, field TEXT, old TEXT, new TEXT, evidence TEXT, note TEXT);
CREATE TABLE alerts(task_id TEXT NOT NULL, stage TEXT NOT NULL, level INTEGER NOT NULL, key TEXT NOT NULL,
  first_at TEXT NOT NULL, last_at TEXT NOT NULL, count INTEGER NOT NULL DEFAULT 1,
  delivered_to TEXT NOT NULL DEFAULT '[]', PRIMARY KEY(task_id, stage, key));
CREATE TABLE aliases(alias TEXT PRIMARY KEY, task_id TEXT NOT NULL);
CREATE TABLE held_imports(import_id TEXT PRIMARY KEY, source TEXT, first_at TEXT NOT NULL, last_at TEXT NOT NULL,
  payload TEXT NOT NULL);
CREATE TRIGGER events_append_only_u BEFORE UPDATE ON events BEGIN SELECT RAISE(ABORT, 'events are append-only'); END;
CREATE TRIGGER events_append_only_d BEFORE DELETE ON events BEGIN SELECT RAISE(ABORT, 'events are append-only'); END;
CREATE VIEW v_waiting_on AS SELECT t.id, j.value AS blocked_by FROM tasks t, json_each(t.deps) j WHERE t.stage = 'blocked';
CREATE VIEW v_open AS SELECT t.id, t.stage FROM tasks t WHERE t.stage NOT IN ('landed','dropped');
""")
T = "2025-12-01T00:00:00Z"
rows = [("ZZ-V1", "blocked", '["ZZ-V2", "ZZ-V3"]', "2025-12-09T00:00:00Z", "waits"),
        ("ZZ-V2", "building", '["ZZ-V3"]', None, None),
        ("ZZ-V3", "passed", '[]', None, None),
        ("ZZ-V4", "blocked", '["ZZ-V3"]', "2025-12-09T00:00:00Z", "waits too")]
for tid, stage, deps, until, reason in rows:
    c.execute("INSERT INTO tasks(id, title, stage, stage_since, until_at, reason, deps, created_at, updated_at)"
              " VALUES(?,?,?,?,?,?,?,?,?)", (tid, tid.lower(), stage, T, until, reason, deps, T, T))
    c.execute("INSERT INTO aliases VALUES(?,?)", (tid.lower(), tid))
    c.execute("INSERT INTO events(task_id, at, actor, to_stage, field, new) VALUES(?,?,?,?,?,?)",
              (tid, T, "fixture", "planned", "created", tid))
    if stage != "planned":
        c.execute("INSERT INTO events(task_id, at, actor, from_stage, to_stage, field, old, new)"
                  " VALUES(?,?,?,?,?,?,?,?)", (tid, T, "fixture", "planned", stage, "stage", "planned", stage))
c.execute("INSERT INTO alerts(task_id, stage, level, key, first_at, last_at) VALUES('ZZ-V3','passed',1,'deadline|landing|x',?,?)", (T, T))
c.execute("INSERT INTO alerts(task_id, stage, level, key, first_at, last_at) VALUES('probe:git-landed','probe',1,'probe-failure',?,?)", (T, T))
c.execute("INSERT INTO held_imports VALUES('ZZ-VH', 'old.json', ?, ?, '{\"id\": \"ZZ-VH\"}')", (T, T))
c.commit()
PY
}

test_b1_review_fixes() {
    log_step "FIX-C1 GIVEN a --history row stored landed with verified=0"
    fresh_env b1fix
    local sha_off sha_on n
    sha_off=$(branch_commit fleet/zz-hv1 hv1.txt)
    sha_on=$(branch_commit fleet/zz-hv2 hv2.txt); land_merge fleet/zz-hv2
    echo '[{"id":"ZZ-HV1","title":"unverified","stage":"landed","refs":{"sha":"'"$sha_off"'"}},{"id":"ZZ-HV2","title":"verified","stage":"landed","refs":{"sha":"'"$sha_on"'"}}]' > "$T/h.json"
    at 0; ct import --json "$T/h.json" --history
    eq 0 "$RC" "FIX-C1 history import exits 0"
    ct add ZZ-HB1 --title b1 --stage building
    ct add ZZ-HB2 --title b2 --stage building
    ct block ZZ-HB1 --by ZZ-HV1 --reason r --until $((T0 + 5 * DAY))
    ct block ZZ-HB2 --by ZZ-HV2 --reason r --until $((T0 + 5 * DAY))
    at $HOUR; ct reconcile --act
    eq blocked "$(stage_of ZZ-HB1)" "FIX-C1 a verified=0 history landing does not satisfy a blocker"
    hasnt "$OUT" "dep landed: ZZ-HV1" "FIX-C1 a verified=0 landing is not a dep-landed breach either"
    eq building "$(stage_of ZZ-HB2)" "FIX-C1 control: a verified=1 history landing does unblock"

    log_step "FIX-W1 auto-unblock re-checks blockers inside the write"
    ct cond add gate
    ct cond set gate met
    ct add ZZ-W1 --title w1 --stage building
    ct block ZZ-W1 --by cond:gate --reason r --until $((T0 + 5 * DAY))
    at $((2 * HOUR))
    OUT=$(CFN_TASKS_TEST_HOOK_PRE_UNBLOCK="$CLI block ZZ-W1 --by ZZ-HB1" "$CLI" reconcile --act 2>&1) || true
    eq blocked "$(stage_of ZZ-W1)" "FIX-W1 blockers changed underneath: no unblock"
    eq '["ZZ-HB1"]' "$(sql "SELECT blocked_by FROM tasks WHERE id='ZZ-W1'")" "FIX-W1 the concurrent re-block is kept"
    has "$OUT" "SKIP ZZ-W1" "FIX-W1 reconcile reports the skipped unblock"

    log_step "FIX-W2 move landed --ref sha=: the proof runs on the new sha"
    ct add ZZ-R1 --title r1 --stage landing --sha "$sha_off"
    ct move ZZ-R1 landed --ref sha="$sha_on"
    eq 0 "$RC" "FIX-W2 move landed with the new sha accepted"
    eq landed "$(stage_of ZZ-R1)" "FIX-W2 task landed"
    has "$(sql "SELECT evidence FROM events WHERE task_id='ZZ-R1' AND to_stage='landed'")" "$sha_on" "FIX-W2 evidence names the new sha"

    log_step "FIX-W3 a refused upsert row writes nothing"
    ct add ZZ-AT1 --title orig
    n=$(sql "SELECT count(*) FROM events")
    echo '[{"id":"ZZ-AT1","title":"new","owner":"bad;x"}]' > "$T/at1.json"
    ct import --json "$T/at1.json"
    eq 1 "$RC" "FIX-W3 bad owner refuses the row"
    echo '[{"id":"ZZ-AT1","title":"new2","stage":"blocked"}]' > "$T/at2.json"
    ct import --json "$T/at2.json"
    eq 1 "$RC" "FIX-W3 incomplete stage change refuses the row"
    eq orig "$(sql "SELECT title FROM tasks WHERE id='ZZ-AT1'")" "FIX-W3 title untouched by refused rows"
    eq "$n" "$(sql "SELECT count(*) FROM events")" "FIX-W3 no events from refused rows"

    log_step "FIX-W4 two rows resolving to one existing task collide"
    ct add ZZ-AT2 --title two --alias ZZ-AT2-ALT
    echo '[{"id":"ZZ-AT2","title":"x"},{"id":"ZZ-AT2-ALT","title":"y"}]' > "$T/at3.json"
    ct import --json "$T/at3.json"
    eq 1 "$RC" "FIX-W4 exits 1"
    has "$OUT" "collisions=[ZZ-AT2, ZZ-AT2-ALT]" "FIX-W4 both rows reported"
    eq two "$(sql "SELECT title FROM tasks WHERE id='ZZ-AT2'")" "FIX-W4 no last-wins write"

    log_step "FIX-W6 held create needs an evidence time"
    echo '[{"id":"ZZ-HN1","title":"n"}]' > "$T/hn.json"
    ct import --json "$T/hn.json"
    ct held create ZZ-HN1
    eq 1 "$RC" "FIX-W6 held create without stage_since refused"
    has "$OUT" "missing=[stage_since" "FIX-W6 refusal names stage_since"
    ct held create ZZ-HN1 --since-now
    eq 0 "$RC" "FIX-W6 --since-now accepts it"
    has "$OUT" "WARN ZZ-HN1" "FIX-W6 --since-now warns"

    log_step "FIX-W7 held rows with one raw id keep both payloads"
    echo '[{"id":"ZZ-DUP","title":"a"},{"id":"ZZ-DUP","title":"b"}]' > "$T/dup.json"
    ct import --json "$T/dup.json"
    eq 2 "$(sql "SELECT count(*) FROM held_imports WHERE payload LIKE '%\"ZZ-DUP\"%'")" "FIX-W7 both held payloads kept"
    ct import --json "$T/dup.json"
    eq 2 "$(sql "SELECT count(*) FROM held_imports WHERE payload LIKE '%\"ZZ-DUP\"%'")" "FIX-W7 re-import adds no third row"

    log_step "FIX-SHA history and ref shas are validated before git sees them"
    mkdir -p "$T/shim"
    # shellcheck disable=SC2016  # the generated script's own text stays literal
    printf '#!/usr/bin/env bash\necho "$*" >> "%s"\nexec %s "$@"\n' "$T/git-calls.log" "$(command -v git)" > "$T/shim/git"
    chmod +x "$T/shim/git"
    echo '[{"id":"ZZ-BADSHA","title":"x","stage":"landed","refs":{"sha":"main"}}]' > "$T/badsha.json"
    OUT=$(PATH="$T/shim:$PATH" "$CLI" import --json "$T/badsha.json" --history 2>&1) && RC=0 || RC=$?
    eq 1 "$RC" "FIX-SHA non-hex history sha refused"
    local bad_calls; bad_calls=$(grep -c 'main\^' "$T/git-calls.log" 2>/dev/null || true)
    eq 0 "${bad_calls:-0}" "FIX-SHA bad sha never passed to git"
    ct add ZZ-BADSHA2 --title x --sha 'zzzz'
    eq 1 "$RC" "FIX-SHA add --sha with a non-hex value refused"

    log_step "FIX-W5 read-only commands never migrate an old ledger"
    make_v0_ledger "$T/v0ro.db"
    OUT=$(CFN_TASKS_DB="$T/v0ro.db" "$CLI" list 2>&1) && RC=0 || RC=$?
    eq 2 "$RC" "FIX-W5 list on a v0 ledger exits 2"
    has "$OUT" "run any write command" "FIX-W5 list says how to upgrade"
    OUT=$(CFN_TASKS_DB="$T/v0ro.db" "$CLI" show ZZ-OLD 2>&1) && RC=0 || RC=$?
    eq 2 "$RC" "FIX-W5 show on a v0 ledger exits 2"
    OUT=$(CFN_TASKS_DB="$T/v0ro.db" "$CLI" export --json 2>&1) && RC=0 || RC=$?
    eq 2 "$RC" "FIX-W5 export on a v0 ledger exits 2"
    OUT=$(CFN_TASKS_DB="$T/v0ro.db" "$CLI" reconcile 2>&1) && RC=0 || RC=$?
    eq 2 "$RC" "FIX-W5 dry reconcile on a v0 ledger exits 2"
    eq 0 "$(CFN_TASKS_DB="$T/v0ro.db" sql "PRAGMA user_version")" "FIX-W5 read-only commands left the schema at v0"
    OUT=$(CFN_TASKS_DB="$T/v0ro.db" "$CLI" status 2>&1) && RC=0 || RC=$?
    eq 0 "$RC" "FIX-W5 status still reads a v0 ledger"

    log_step "FIX-W8 a realistic v0 ledger migrated by two writers at once"
    make_v0_realistic "$T/v0r.db"
    local before_t before_e before_a pa pb ra=0 rb=0
    before_t=$(CFN_TASKS_DB="$T/v0r.db" sql "SELECT count(*) FROM tasks")
    before_e=$(CFN_TASKS_DB="$T/v0r.db" sql "SELECT count(*) FROM events")
    before_a=$(CFN_TASKS_DB="$T/v0r.db" sql "SELECT count(*) FROM alerts")
    rm -f "$T/go"
    ( while [ ! -f "$T/go" ]; do sleep 0.01; done; CFN_TASKS_DB="$T/v0r.db" "$CLI" note ZZ-V2 "writer a" >/dev/null 2>&1 ) & pa=$!
    ( while [ ! -f "$T/go" ]; do sleep 0.01; done; CFN_TASKS_DB="$T/v0r.db" "$CLI" note ZZ-V3 "writer b" >/dev/null 2>&1 ) & pb=$!
    touch "$T/go"
    wait "$pa" || ra=$?
    wait "$pb" || rb=$?
    eq "0 0" "$ra $rb" "FIX-W8 both migrating writers exit 0"
    eq "$before_t" "$(CFN_TASKS_DB="$T/v0r.db" sql "SELECT count(*) FROM tasks")" "FIX-W8 task count unchanged"
    eq $((before_e + 2)) "$(CFN_TASKS_DB="$T/v0r.db" sql "SELECT count(*) FROM events")" "FIX-W8 events kept, two notes added"
    eq "$before_a" "$(CFN_TASKS_DB="$T/v0r.db" sql "SELECT count(*) FROM alerts")" "FIX-W8 alert count unchanged"
    eq '["ZZ-V2", "ZZ-V3"]|["ZZ-V3"]' "$(CFN_TASKS_DB="$T/v0r.db" sql "SELECT group_concat(blocked_by,'|') FROM (SELECT blocked_by FROM tasks WHERE stage='blocked' ORDER BY id)")" "FIX-W8 blocked tasks keep their blockers"
    eq '[]|["ZZ-V3"]' "$(CFN_TASKS_DB="$T/v0r.db" sql "SELECT blocked_by || '|' || deps FROM tasks WHERE id='ZZ-V2'")" "FIX-W8 unblocked task: deps kept, no blockers"
    eq 3 "$(CFN_TASKS_DB="$T/v0r.db" sql "PRAGMA user_version")" "FIX-W8 schema at v3"
    OUT=$(CFN_TASKS_DB="$T/v0r.db" "$CLI" query v_waiting_on --tsv 2>&1) || true
    has "$OUT" "ZZ-V1	ZZ-V2" "FIX-W8 rebuilt v_waiting_on reads blocked_by"
}

# ---------------------------------------------------------------- plan-as-queue A: pass:<task> blockers
# proof_files: gate/tests JSON a proof gate record needs.
proof_files() {
    printf '{"command":"suite.sh","passed":3,"failed":0,"skipped":0,"log":"g.log","log_sha256":"abc"}\n' > "$T/tests-pass.json"
    printf '{"result":"pass","run_id":"r-1","tools_sha":"5e77f0cd70000000000000000000000000000000"}\n' > "$T/gate-pass.json"
}
prove() {  # prove <sha> <review|gate> <PASS|FAIL>
    if [ "$2" = gate ]; then
        ct proof add "$1" --kind gate --verdict "$3" --by suite.sh@test --tests-json "$T/tests-pass.json" --gate-json "$T/gate-pass.json"
    else
        ct proof add "$1" --kind review --verdict "$3" --by review:test
    fi
}

test_pq_pass_blocker() {
    log_step "PQ-A GIVEN a task blocked on pass:<task> and the task's attrs.candidate"
    fresh_env pqpass
    write_policy '{"main_ref":{"remote":""}}'
    proof_files
    at 0
    ct add ZZ-P1 --title builder --stage building
    ct add ZZ-P2 --title next --stage building
    ct block ZZ-P2 --by pass:ZZ-P1 --reason "waits for P1 pass" --until $((T0 + 5 * DAY))
    eq 0 "$RC" "PQ-A block --by pass:<task> accepted"
    eq '["pass:ZZ-P1"]' "$(sql "SELECT blocked_by FROM tasks WHERE id='ZZ-P2'")" "PQ-A pass blocker stored"
    ct add ZZ-P3 --title orphan --stage building
    ct block ZZ-P3 --by pass:ZZ-NOPE --reason r --until $((T0 + 5 * DAY))
    eq 0 "$RC" "PQ-A pass blocker on an unknown task is accepted at block time"
    at $MIN; ct reconcile --act
    eq blocked "$(stage_of ZZ-P2)" "PQ-A no candidate: not met"
    eq blocked "$(stage_of ZZ-P3)" "PQ-A unknown task: not met"
    hasnt "$OUT" "dep-landed" "PQ-A a pass blocker is not read as a task id for dep-landed"

    ct block ZZ-P3 --by pass: --reason r
    eq 1 "$RC" "PQ-A a bare pass: blocker is refused"
    has "$OUT" "missing=[name after pass:]" "PQ-A refusal names the empty pass: blocker"

    log_step "PQ-A set --attr candidate=<sha>"
    local sha sha2
    sha=$(branch_commit fleet/zz-p1 p1.txt)
    ct set ZZ-P1 --attr candidate=main
    eq 1 "$RC" "PQ-A a non-hex candidate is refused"
    has "$OUT" "attrs.candidate" "PQ-A refusal names attrs.candidate"
    ct set ZZ-P1 --attr "candidate=$sha"
    eq 0 "$RC" "PQ-A set --attr exits 0"
    eq "$sha" "$(sql "SELECT json_extract(attrs, '$.candidate') FROM tasks WHERE id='ZZ-P1'")" "PQ-A --attr writes attrs.candidate"
    at $((2 * MIN)); ct reconcile --act
    eq blocked "$(stage_of ZZ-P2)" "PQ-A candidate without proof: not met"
    prove "$sha" review PASS
    at $((3 * MIN)); ct reconcile --act
    eq blocked "$(stage_of ZZ-P2)" "PQ-A review PASS without a gate PASS: not met"
    prove "$sha" gate PASS
    at $((4 * MIN)); ct reconcile
    has "$OUT" "UNBLOCK ZZ-P2" "PQ-A dry run reports the pass unblock"
    has "$OUT" "pass:ZZ-P1" "PQ-A unblock line names the pass blocker"
    eq blocked "$(stage_of ZZ-P2)" "PQ-A dry run writes nothing"
    at $((5 * MIN)); ct reconcile --act
    eq building "$(stage_of ZZ-P2)" "PQ-A review PASS + gate PASS on the candidate unblocks"
    has "$(sql "SELECT evidence FROM events WHERE task_id='ZZ-P2' AND from_stage='blocked'")" "$sha" "PQ-A unblock evidence carries the candidate sha"

    log_step "PQ-A only the newest candidate counts"
    ct add ZZ-P4 --title next2 --stage building
    ct block ZZ-P4 --by pass:ZZ-P1 --reason r --until $((T0 + 5 * DAY))
    sha2=$(branch_commit fleet/zz-p1b p1b.txt)
    ct set ZZ-P1 --attr "candidate=$sha2"
    at $((6 * MIN)); ct reconcile --act
    eq blocked "$(stage_of ZZ-P4)" "PQ-A an older proved candidate does not count"
    prove "$sha2" gate PASS
    prove "$sha2" review FAIL
    at $((7 * MIN)); ct reconcile --act
    eq blocked "$(stage_of ZZ-P4)" "PQ-A review FAIL on the newest candidate: not met"
    ct proof add "$sha2" --kind review --verdict PASS --by review:test
    at $((8 * MIN)); ct reconcile --act
    eq building "$(stage_of ZZ-P4)" "PQ-A newest candidate proved: met"
}

# ---------------------------------------------------------------- plan-as-queue B: on_ready hook
hook_count() { if [ -f "$T/hook.log" ]; then wc -l < "$T/hook.log" | tr -d ' '; else echo 0; fi; }
hook_field() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps(eval("d"+sys.argv[2])) if sys.argv[2] else "")' "$T/hook-in.$1.json" "$2" 2>&1 || true; }

test_pq_on_ready() {
    log_step "PQ-B GIVEN an on_ready hook in policy"
    fresh_env pqready
    export HOOK_DIR="$T"
    cat > "$T/hook.sh" <<'SH'
#!/usr/bin/env bash
in=$(cat)
n=$(( $(cat "$HOOK_DIR/hook.count" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$HOOK_DIR/hook.count"
printf '%s\n' "$in" > "$HOOK_DIR/hook-in.$n.json"
python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])' <<<"$in" >> "$HOOK_DIR/hook.log"
if [ -f "$HOOK_DIR/hook-sleep" ]; then sleep "$(cat "$HOOK_DIR/hook-sleep")"; fi
exit "$(cat "$HOOK_DIR/hook-exit" 2>/dev/null || echo 0)"
SH
    chmod +x "$T/hook.sh"

    log_step "PQ-B policy validation names bad keys"
    write_policy '{"main_ref":{"remote":""},"on_ready":5}'
    ct reconcile
    eq 2 "$RC" "PQ-B on_ready must be a command string"
    has "$OUT" "unexpected=[on_ready]" "PQ-B refusal names on_ready"
    write_policy '{"main_ref":{"remote":""},"on_ready":"'"$T/hook.sh"'","on_ready_paused":"yes"}'
    ct reconcile
    eq 2 "$RC" "PQ-B on_ready_paused must be a bool"
    has "$OUT" "on_ready_paused" "PQ-B refusal names on_ready_paused"
    write_policy '{"main_ref":{"remote":""},"on_ready":"'"$T/hook.sh"'","on_ready_timeout_s":0}'
    ct reconcile
    eq 2 "$RC" "PQ-B on_ready_timeout_s must be a positive int"
    has "$OUT" "on_ready_timeout_s" "PQ-B refusal names on_ready_timeout_s"

    write_policy '{"main_ref":{"remote":""},"on_ready":"'"$T/hook.sh"'","stages":{"blocked":{"owner_role":"master"}}}'
    at 0
    ct cond add gate
    echo '[{"id":"ZZ-R1","title":"r1","group":"S1","attrs":{"engine":"glm","brief":"b1.md"}},
           {"id":"ZZ-R2","title":"r2","stage":"blocked","blocked_by":["cond:gate"],"reason":"waits","until":"'$((T0 + 5 * DAY))'"}]' > "$T/steps.json"
    ct import --json "$T/steps.json" --seed --since-now
    eq 0 "$RC" "PQ-B step rows imported"
    at $MIN; ct reconcile
    has "$OUT" "WOULD-READY ZZ-R1" "PQ-B dry run prints WOULD-READY for the imported planned row"
    hasnt "$OUT" "WOULD-READY ZZ-R2" "PQ-B a blocked row is not ready"
    eq 0 "$(hook_count)" "PQ-B dry run never runs the hook"

    log_step "PQ-B act runs the hook once per transition, task JSON on stdin"
    at $((2 * MIN)); ct reconcile --act
    has "$OUT" "READY ZZ-R1" "PQ-B act reports the fired hook"
    eq 1 "$(hook_count)" "PQ-B hook ran once"
    eq '"ZZ-R1"' "$(hook_field 1 '["id"]')" "PQ-B stdin carries the id"
    eq '"glm"' "$(hook_field 1 '["attrs"]["engine"]')" "PQ-B stdin carries attrs"
    eq '"S1"' "$(hook_field 1 '["group"]')" "PQ-B stdin carries the plan group"
    local seq1; seq1=$(sql "SELECT seq FROM events WHERE task_id='ZZ-R1' AND field='created'")
    eq "$seq1" "$(hook_field 1 '["event_seq"]')" "PQ-B stdin carries the event seq"
    at $((3 * MIN)); ct reconcile --act
    at $((4 * MIN)); ct reconcile --act
    eq 1 "$(hook_count)" "PQ-B reruns never fire the same seq twice"
    ct move ZZ-R1 ready
    at $((5 * MIN)); ct reconcile --act
    eq 1 "$(hook_count)" "PQ-B planned -> ready is not a new transition"

    log_step "PQ-B an unblock fires the hook with the unblock evidence"
    ct cond set gate met
    at $((6 * MIN)); ct reconcile --act
    eq ready "$(stage_of ZZ-R2)" "PQ-B blocked import row unblocked"
    eq 2 "$(hook_count)" "PQ-B the unblock fired the hook in the same tick"
    eq '"ZZ-R2"' "$(hook_field 2 '["id"]')" "PQ-B second fire is the unblocked task"
    has "$(hook_field 2 '["unblock_evidence"]')" "cond:gate" "PQ-B stdin carries the unblock evidence"

    log_step "PQ-B exit 75 retries next tick without an alert"
    echo 75 > "$T/hook-exit"
    ct add ZZ-R3 --title r3
    at $((7 * MIN)); ct reconcile --act
    eq 3 "$(hook_count)" "PQ-B exit 75 run recorded"
    has "$OUT" "READY-RETRY ZZ-R3" "PQ-B exit 75 says retry"
    hasnt "$OUT" "BREACH ZZ-R3" "PQ-B exit 75 raises no alert"
    at $((8 * MIN)); ct reconcile --act
    eq 4 "$(hook_count)" "PQ-B exit 75 retried on the next tick"
    echo 0 > "$T/hook-exit"
    at $((9 * MIN)); ct reconcile --act
    eq 5 "$(hook_count)" "PQ-B retry succeeds"
    at $((10 * MIN)); ct reconcile --act
    eq 5 "$(hook_count)" "PQ-B done after exit 0, never again"

    log_step "PQ-B other exits alert through the ladder and back off"
    echo 3 > "$T/hook-exit"
    ct add ZZ-R4 --title r4
    at $((11 * MIN)); ct reconcile --act
    eq 1 "$RC" "PQ-B a failed hook makes reconcile exit 1"
    eq 6 "$(hook_count)" "PQ-B failing hook ran"
    has "$OUT" "BREACH ZZ-R4 kind=on-ready-failed" "PQ-B failure is a ladder breach"
    has "$OUT" "exit=3" "PQ-B breach names the exit code"
    local m1; m1=$(mails)
    at $((12 * MIN)); ct reconcile --act
    eq 6 "$(hook_count)" "PQ-B no retry before the backoff"
    eq "$m1" "$(mails)" "PQ-B no repeat mail inside the backoff"
    at $((11 * MIN + 2 * HOUR)); ct reconcile --act
    eq 7 "$(hook_count)" "PQ-B retried after l2_after_minutes"
    echo 0 > "$T/hook-exit"
    at $((11 * MIN + 7 * HOUR)); ct reconcile --act
    eq 8 "$(hook_count)" "PQ-B retried again after the doubled backoff"
    eq 0 "$(sql "SELECT count(*) FROM alerts WHERE task_id='ZZ-R4' AND key LIKE 'on-ready-failed%'")" "PQ-B success clears the alert"
    has "$(sql "SELECT state FROM on_ready_runs WHERE task_id='ZZ-R4'")" "done" "PQ-B run recorded done"

    log_step "PQ-B a timed-out hook is a failure"
    write_policy '{"main_ref":{"remote":""},"on_ready":"'"$T/hook.sh"'","on_ready_timeout_s":1}'
    echo 3 > "$T/hook-sleep"
    ct add ZZ-R7 --title r7
    at $((8 * HOUR)); ct reconcile --act
    has "$OUT" "BREACH ZZ-R7 kind=on-ready-failed" "PQ-B timeout alerts"
    has "$OUT" "timeout" "PQ-B breach says timeout"
    rm -f "$T/hook-sleep"

    log_step "PQ-B a background child of the hook does not hold reconcile"
    printf '#!/usr/bin/env bash\ncat >/dev/null\n( sleep 5 ) &\necho started\nexit 0\n' > "$T/bg.sh"; chmod +x "$T/bg.sh"
    write_policy '{"main_ref":{"remote":""},"on_ready":"'"$T/bg.sh"'"}'
    ct add ZZ-R8 --title r8
    local t_start t_end; t_start=$(date +%s)
    at $((8 * HOUR + MIN)); ct reconcile --act
    t_end=$(date +%s)
    has "$OUT" "READY ZZ-R8 seq=" "PQ-B background hook recorded"
    eq fast "$([ $((t_end - t_start)) -lt 4 ] && echo fast || echo "slow $((t_end - t_start))s")" "PQ-B reconcile does not wait for the hook's background child"

    log_step "PQ-B a run left running by a crashed tick is a failure, not a re-fire"
    write_policy '{"main_ref":{"remote":""},"on_ready":"'"$T/hook.sh"'"}'
    ct add ZZ-R9 --title r9
    local seq9 c9; seq9=$(sql "SELECT seq FROM events WHERE task_id='ZZ-R9' AND field='created'")
    python3 -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute("INSERT INTO on_ready_runs(seq, task_id, state, attempts, first_at, last_at) VALUES(?, ?, ?, 1, ?, ?)", (int(sys.argv[2]), "ZZ-R9", "running", "2025-12-01T08:00:00Z", "2025-12-01T08:00:00Z")); c.commit()' "$CFN_TASKS_DB" "$seq9"
    c9=$(grep -c ZZ-R9 "$T/hook.log" || true)
    at $((8 * HOUR + 2 * MIN)); ct reconcile --act
    eq "$c9" "$(grep -c ZZ-R9 "$T/hook.log" || true)" "PQ-B interrupted run not re-fired at once"
    has "$OUT" "BREACH ZZ-R9 kind=on-ready-failed" "PQ-B interrupted run alerts"
    has "$OUT" "interrupted" "PQ-B breach says interrupted"

    log_step "PQ-B paused or stop file: nothing fires, a line says why"
    write_policy '{"main_ref":{"remote":""},"on_ready":"'"$T/hook.sh"'","on_ready_paused":true}'
    ct add ZZ-R5 --title r5
    local before; before=$(hook_count)
    at $((9 * HOUR)); ct reconcile --act
    eq "$before" "$(hook_count)" "PQ-B paused: hook not run"
    has "$OUT" "ON-READY paused" "PQ-B paused line"
    has "$OUT" "on_ready_paused" "PQ-B paused line names the key"
    write_policy '{"main_ref":{"remote":""},"on_ready":"'"$T/hook.sh"'"}'
    touch "$T/on_ready.stop"
    at $((10 * HOUR)); ct reconcile --act
    eq "$before" "$(hook_count)" "PQ-B stop file: hook not run"
    has "$OUT" "$T/on_ready.stop" "PQ-B stop line names the file"
    rm -f "$T/on_ready.stop"
    at $((11 * HOUR)); ct reconcile --act
    # ZZ-R7 and ZZ-R9 (failed near 8h, backoff 2h) are due again too, so three runs.
    eq $((before + 3)) "$(hook_count)" "PQ-B resumes after the stop file goes"
    has "$(cat "$T/hook.log")" "ZZ-R5" "PQ-B the held task fired on resume"

    log_step "PQ-B no on_ready key: no hook lines"
    write_policy '{"main_ref":{"remote":""}}'
    ct add ZZ-R6 --title r6
    at $((12 * HOUR)); ct reconcile
    hasnt "$OUT" "READY ZZ-R6" "PQ-B feature off without the key"
}

test_pq_pass_blocker
test_pq_on_ready
test_b1_review_fixes
test_b1_planning
test_b1_import
test_b1_block_conditions
test_b1_policy
test_review_fixes
test_trial_feedback
test_ledger_resolver
test_non_utf8_diff
test_owner_rename
test_team_queries
test_ac1_replay_audit_items
test_ac2_reply_never_moves
test_ac3_landed_requires_probe
test_ac4_ladder
test_ac5_probe_failure
test_ac6_patch_equivalent
test_ac7_zero_tasks
test_ac8_snooze_alias_import
test_ac9_grouped_alert
test_ac10_concurrent_writers
print_test_summary
