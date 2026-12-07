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
