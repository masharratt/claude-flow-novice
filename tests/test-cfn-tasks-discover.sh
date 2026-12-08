#!/usr/bin/env bash
# tests/test-cfn-tasks-discover.sh
# Batch B2a :: cfn-tasks discover (sources -> import path). Spec: cfn-tasks-discover-spec (2026-12-07).
# Isolation: temp git repos, temp ledger and policy, synthetic source files (ZZ-* ids, fake shas).
# Time is pinned with CFN_TASKS_NOW; source mtimes and commit dates are set explicitly.
set -euo pipefail
PROJECT_ROOT=$(git rev-parse --show-toplevel)
# shellcheck source=/dev/null
source "$PROJECT_ROOT/tests/test-utils.sh"

CLI="$PROJECT_ROOT/.claude/skills/cfn-tasks/cli/cfn-tasks"
EXAMPLE="$PROJECT_ROOT/.claude/skills/cfn-tasks/templates/policy.discover.example.json"
BASE_TMP=$(mktemp -d "${TMPDIR:-/tmp}/cfn-tasks-discover-XXXXXX") || exit 1
cleanup() { cfn_safe_rm_tmp "$BASE_TMP" >/dev/null 2>&1 || true; }
trap cleanup EXIT

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid
export GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid
export CFN_TASKS_WHOAMI_CMD=""

T0=1764547200                      # 2025-12-01T00:00:00Z, synthetic clock origin
SHA_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa1
SHA_B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb2

eq()  { assert_equals "$1" "$2" "$3" || true; }
has() { assert_contains "$1" "$2" "$3" || true; }
hasnt() { assert_not_contains "$1" "$2" "$3" || true; }
ct() { OUT=$("$CLI" "$@" 2>&1) && RC=0 || RC=$?; }
at() { export CFN_TASKS_NOW=$((T0 + $1)); }
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
sql() { python3 -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); print("\n".join("|".join(str(x) for x in r) for r in c.execute(sys.argv[2])))' "$CFN_TASKS_DB" "$1" 2>&1 || true; }
stage_of() { sql "SELECT stage FROM tasks WHERE id='$1'"; }
ref_of() { sql "SELECT json_extract(refs, '$.$2') FROM tasks WHERE id='$1'"; }

fresh_env() {
    T="$BASE_TMP/$1"; mkdir -p "$T"
    git init -q --bare -b main "$T/origin.git"
    git init -q -b main "$T/work"
    git -C "$T/work" remote add origin "$T/origin.git"
    echo base > "$T/work/base.txt"
    git -C "$T/work" add base.txt && git -C "$T/work" commit -qm base
    git -C "$T/work" push -q origin main
    export CFN_TASKS_DB="$T/ledger.db" CFN_TASKS_REPO="$T/work" CFN_TASKS_POLICY="$T/policy.json"
    export CFN_TASKS_HEARTBEAT="$T/reconcile.heartbeat" CFN_TASKS_MAIL_CMD="true"
    at 0
}
# policy <json of the discover list> [extra top-level json]
policy() {
    python3 - "$CFN_TASKS_POLICY" "$1" "${2:-{\}}" <<'PY'
import json, sys
base = {"main_ref": {"remote": "origin", "branch": "main", "fetch": True, "max_ref_age_minutes": 60},
        "mail": {"enabled": False}, "discover": json.loads(sys.argv[2])}
base.update(json.loads(sys.argv[3]))
json.dump(base, open(sys.argv[1], "w"))
PY
}
# review <dir> <file> <first line> <mtime offset>
review() { mkdir -p "$T/trials/$1"; printf '%s\nbody\n' "$3" > "$T/trials/$1/$2"; touch -d "@$((T0 + $4))" "$T/trials/$1/$2"; }
reviews_src() {
    cat <<JSON
{"name": "reviews", "kind": "file-glob", "glob": "$T/trials/*/REVIEW_*.md",
 "match": {"line": 1, "regex": "^(?P<verdict>PASS|FAIL) (?P<sha>[0-9a-f]{40})$"},
 "id": {"from": "filename", "regex": "REVIEW_(?P<id>.+?)_(OPUS|SONNET|FABLE|CODEX|GLM)?\\\\.md$"},
 "set": {"stage": {"PASS": "passed", "FAIL": "building"}, "refs.sha": "{sha}", "refs.review": "{path}"},
 "stage_since": "mtime"}
JSON
}

# ---------------------------------------------------------------- D1
test_d1_file_glob_dry_then_apply() {
    log_step "D1 GIVEN two review files (PASS, FAIL) and one without a verdict line"
    fresh_env d1
    review zz-a REVIEW_ZZ-A_OPUS.md "PASS $SHA_A" 100
    review zz-b REVIEW_ZZ-B_SONNET.md "FAIL $SHA_B" 200
    review zz-c REVIEW_ZZ-C_GLM.md "pending" 300
    policy "[$(reviews_src)]"
    at 1000
    ct discover
    eq 0 "$RC" "D1 dry discover exits 0"
    has "$OUT" "ADD ZZ-A" "D1 dry lists the PASS row as add"
    has "$OUT" "ADD ZZ-B" "D1 dry lists the FAIL row as add"
    hasnt "$OUT" "ZZ-C" "D1 file without a verdict line is not a row"
    has "$OUT" "sources=1 rows=2 add=2 update=0 held=0 unchanged=0 errors=0" "D1 dry summary line"
    local dry_db=absent; if [ -f "$T/ledger.db" ]; then dry_db=present; fi
    eq absent "$dry_db" "D1 dry wrote no ledger"

    ct discover --apply
    eq 0 "$RC" "D1 apply exits 0"
    eq passed "$(stage_of ZZ-A)" "D1 PASS -> passed"
    eq building "$(stage_of ZZ-B)" "D1 FAIL -> building"
    eq "$(iso $((T0 + 100)))" "$(sql "SELECT stage_since FROM tasks WHERE id='ZZ-A'")" "D1 stage_since from mtime"
    eq "$SHA_A" "$(ref_of ZZ-A sha)" "D1 refs.sha from the verdict line"
    eq "$T/trials/zz-a/REVIEW_ZZ-A_OPUS.md" "$(ref_of ZZ-A review)" "D1 refs.review = path"
    eq "discover:reviews" "$(sql "SELECT DISTINCT actor FROM events WHERE task_id='ZZ-A'")" "D1 every event by discover:reviews"
    local ev; ev=$(sql "SELECT evidence FROM events WHERE task_id='ZZ-A' AND field='discover'")
    has "$ev" "\"source\": \"reviews\"" "D1 evidence names the source"
    has "$ev" "REVIEW_ZZ-A_OPUS.md" "D1 evidence names the path"
    has "$ev" "\"line\": 1" "D1 evidence names the line"
    ct discover --apply
    eq 0 "$RC" "D1 second apply exits 0"
    has "$OUT" "rows=2 add=0 update=0 held=0 unchanged=2 errors=0" "D1 second apply is idempotent"
    ct discover --json
    has "$OUT" '"unchanged": 2' "D1 --json carries the summary"
}

# ---------------------------------------------------------------- D2
# commit <branch> <base>: a commit on <branch> (created from <base> when new), echo its sha
commit() {
    if git -C "$T/work" rev-parse -q --verify "refs/heads/$1" >/dev/null; then git -C "$T/work" checkout -q "$1"
    else git -C "$T/work" checkout -q -b "$1" "$2"; fi
    echo "$1 $RANDOM" >> "$T/work/${1//\//_}.txt"; git -C "$T/work" add -A; git -C "$T/work" commit -qm "w $1"
    git -C "$T/work" rev-parse HEAD
    git -C "$T/work" checkout -q main
}
test_d2_stage_rules() {
    log_step "D2 GIVEN tasks found by reviews on real commits; stage moves forward only"
    fresh_env d2
    local a d b c e c2 fake=ddddddddddddddddddddddddddddddddddddddd4
    a=$(commit zz-a main); d=$(commit zz-a main)          # d is a descendant of a
    b=$(commit zz-b main); c=$(commit zz-b2 main); e=$(commit zz-e main)
    # same patch as c on another parent (on main itself the replay could be byte-identical, same sha)
    git -C "$T/work" checkout -q -b zz-c2 "$e"
    git -C "$T/work" cherry-pick "$c" >/dev/null; c2=$(git -C "$T/work" rev-parse HEAD)
    git -C "$T/work" checkout -q main
    review zz-a REVIEW_ZZ-A_OPUS.md "PASS $a" 100
    review zz-b REVIEW_ZZ-B_OPUS.md "FAIL $b" 100
    policy "[$(reviews_src)]"
    at 1000; ct discover --apply
    eq 0 "$RC" "D2 seed apply exits 0"

    log_step "D2 WHEN ZZ-B gets a PASS on a new sha (later file)"
    review zz-b REVIEW_ZZ-B_FABLE.md "PASS $c" 500
    at 2000; ct discover --apply
    eq passed "$(stage_of ZZ-B)" "D2 building -> passed on a PASS"
    eq "$c" "$(ref_of ZZ-B sha)" "D2 sha follows the newest review"
    has "$OUT" "UPDATE ZZ-B" "D2 update line"

    log_step "D2 WHEN ZZ-A's review turns FAIL on the SAME sha it passed on (a later run)"
    review zz-a REVIEW_ZZ-A_OPUS.md "FAIL $a" 600
    at 3000; ct discover --apply
    eq 1 "$RC" "D2 FAIL after PASS on the same sha exits 1"
    has "$OUT" "HELD ZZ-A" "D2 held line"
    eq passed "$(stage_of ZZ-A)" "D2 stage not regressed"
    eq 1 "$(sql "SELECT count(*) FROM held_imports WHERE import_id='ZZ-A' AND reason='stage conflict'")" "D2 held row with reason"

    log_step "D2 WHEN ZZ-A gets a FAIL on a DESCENDANT of its sha"
    review zz-a REVIEW_ZZ-A_OPUS.md "FAIL $d" 700
    at 4000; ct discover --apply
    eq building "$(stage_of ZZ-A)" "D2 FAIL on a descendant sha moves to building (rework)"
    eq "$d" "$(ref_of ZZ-A sha)" "D2 rework sha recorded"

    log_step "D2 WHEN an older review re-reads after the rework"
    review zz-a REVIEW_ZZ-A_OPUS.md "PASS $a" 800
    at 5000; ct discover --apply
    eq building "$(stage_of ZZ-A)" "D2 a stale PASS on an old sha does not move it"

    log_step "D2 WHEN ZZ-B gets a FAIL on an unrelated sha"
    review zz-b REVIEW_ZZ-B_SONNET.md "FAIL $e" 900
    at 5100; ct discover --apply
    eq 0 "$RC" "D2 unrelated-sha FAIL exits 0"
    eq passed "$(stage_of ZZ-B)" "D2 unrelated sha never moves a task back"
    eq "$c" "$(ref_of ZZ-B sha)" "D2 unrelated sha not recorded"
    has "$OUT" "not a descendant" "D2 unchanged line says why"

    log_step "D2 WHEN ZZ-B gets a FAIL on a sha the repo does not have"
    review zz-b REVIEW_ZZ-B_SONNET.md "FAIL $fake" 950
    at 5200; ct discover --apply
    eq 1 "$RC" "D2 undecidable ancestry exits 1"
    eq passed "$(stage_of ZZ-B)" "D2 undecidable ancestry never moves a task back"
    eq 1 "$(sql "SELECT count(*) FROM held_imports WHERE import_id='ZZ-B' AND reason='ancestry unknown'")" "D2 held: ancestry unknown"

    log_step "D2 WHEN ZZ-B gets a FAIL on a patch-equal (rebased) sha"
    review zz-b REVIEW_ZZ-B_SONNET.md "FAIL $c2" 990
    at 5300; ct discover --apply
    eq no "$([ "$c2" = "$c" ] && echo yes || echo no)" "D2 control: the rebased sha differs"
    eq building "$(stage_of ZZ-B)" "D2 FAIL on an equal-patch sha moves to building"

    log_step "D2 WHEN a source maps to landed"
    cfn_safe_rm_tmp "$T/trials"
    mkdir -p "$T/land"; printf 'lane\ttask\n1\tZZ-A\n' > "$T/land/l.tsv"
    policy '[{"name":"bad","kind":"tsv","path":"'"$T"'/land/l.tsv","id":{"column":"task"},"set":{"stage":"landed"},"stage_since":"mtime"}]'
    at 6000; ct discover --apply
    eq 1 "$RC" "D2 a landed mapping exits 1"
    has "$OUT" "errors=1" "D2 landed mapping is a row error"
    eq building "$(stage_of ZZ-A)" "D2 never moved to landed"

    log_step "D2 WHEN a source without a sha says planned for a building task"
    policy '[{"name":"back","kind":"tsv","path":"'"$T"'/land/l.tsv","id":{"column":"task"},"set":{"stage":"planned","refs.lane":"{lane}"},"stage_since":"mtime"}]'
    at 7000; ct discover --apply
    eq 0 "$RC" "D2 backward-without-sha exits 0"
    eq building "$(stage_of ZZ-A)" "D2 never moved backward"
    eq 1 "$(ref_of ZZ-A lane)" "D2 other fields still applied"
}

# ---------------------------------------------------------------- D3
test_d3_tsv_aliases_alias_only() {
    log_step "D3 GIVEN lanes.tsv starts and an existing task with an alias"
    fresh_env d3
    printf 'lane\ttask\tevent\tstarted\nlane-1\tfleet/ZZ-T1\tstart\t%s\nlane-2\tZZ-T2\tstart\t%s\nlane-3\tZZ-T3\tstop\t%s\n' \
        "$(iso $((T0 + 50)))" "$((T0 + 60))" "$((T0 + 70))" > "$T/lanes.tsv"
    ct add ZZ-ONE --title one --alias zz-t1
    policy '[{"name":"lanes","kind":"tsv","path":"'"$T"'/lanes.tsv","where":{"event":"start"},"id":{"column":"task"},"set":{"stage":"building","refs.lane":"{lane}"},"stage_since":"started"}]'
    at 1000; ct discover --apply
    eq 0 "$RC" "D3 apply exits 0"
    has "$OUT" "UPDATE fleet/ZZ-T1" "D3 alias row updates the existing task"
    eq building "$(stage_of ZZ-ONE)" "D3 existing task moved planned -> building"
    eq lane-1 "$(ref_of ZZ-ONE lane)" "D3 refs.lane"
    eq building "$(stage_of ZZ-T2)" "D3 unknown id created"
    eq "$(iso $((T0 + 60)))" "$(sql "SELECT stage_since FROM tasks WHERE id='ZZ-T2'")" "D3 stage_since from an epoch column"
    eq "" "$(stage_of ZZ-T3)" "D3 where filter drops the stop row"
    eq 0 "$(sql "SELECT count(*) FROM tasks WHERE id='fleet/ZZ-T1'")" "D3 no duplicate task for the alias"

    log_step "D3 WHEN a source is alias_only"
    printf 'task\nZZ-ONE\nZZ-NEW\n' > "$T/only.tsv"
    policy '[{"name":"only","kind":"tsv","path":"'"$T"'/only.tsv","alias_only":true,"id":{"column":"task"},"set":{"refs.batch":"B9"},"stage_since":"mtime"}]'
    ct discover --apply
    eq 0 "$RC" "D3 alias_only exits 0"
    eq B9 "$(ref_of ZZ-ONE batch)" "D3 alias_only enriches a known task"
    eq "" "$(stage_of ZZ-NEW)" "D3 alias_only never creates"
    has "$OUT" "SKIP ZZ-NEW" "D3 skip line for the unknown id"

    log_step "D3 WHEN two rows resolve to one task (id + alias)"
    printf 'task\tlane\nZZ-ONE\tx1\nZZ-T1\tx2\n' > "$T/col.tsv"
    policy '[{"name":"col","kind":"tsv","path":"'"$T"'/col.tsv","id":{"column":"task"},"set":{"refs.lane":"{lane}"},"stage_since":"mtime"}]'
    ct discover --apply
    eq 1 "$RC" "D3 collision exits 1"
    has "$OUT" "held=2" "D3 both rows held"
    eq lane-1 "$(ref_of ZZ-ONE lane)" "D3 collision never last-wins"
    eq 1 "$(sql "SELECT count(*) FROM held_imports WHERE reason='collision' AND source='discover:col' AND import_id='ZZ-T1'")" "D3 held as collision"
}

# ---------------------------------------------------------------- D4
test_d4_git_branches() {
    log_step "D4 GIVEN fleet/* and land/* branches on a remote"
    fresh_env d4
    local b sha1 sha2
    for b in fleet/zz-g1 land/zz-g2 other/zz-g3; do
        git -C "$T/work" checkout -q -b "$b" main
        echo "$b" > "$T/work/${b//\//_}.txt"; git -C "$T/work" add -A
        GIT_COMMITTER_DATE="@$((T0 + 300)) +0000" git -C "$T/work" commit -qm "w $b"
        git -C "$T/work" push -q origin "$b"
        git -C "$T/work" checkout -q main
    done
    sha1=$(git -C "$T/work" rev-parse fleet/zz-g1); sha2=$(git -C "$T/work" rev-parse land/zz-g2)
    policy '[{"name":"branches","kind":"git-branches","remote":"origin","patterns":["fleet/*","land/*"],"id":{"regex":"^(?:fleet|land)/(?P<id>.+)$"},"set":{"stage":"building"}}]'
    at 1000; ct discover --apply
    eq 0 "$RC" "D4 apply exits 0"
    has "$OUT" "rows=2 add=2" "D4 two matching branches"
    eq building "$(stage_of zz-g1)" "D4 fleet branch task"
    eq "$sha1" "$(ref_of zz-g1 sha)" "D4 refs.sha = tip"
    eq fleet/zz-g1 "$(ref_of zz-g1 branch)" "D4 refs.branch"
    eq "$sha2" "$(ref_of zz-g2 sha)" "D4 land branch task"
    eq "$(iso $((T0 + 300)))" "$(sql "SELECT stage_since FROM tasks WHERE id='zz-g2'")" "D4 stage_since = tip commit date"
    eq "" "$(stage_of zz-g3)" "D4 other/* ignored"

    log_step "D4 WHEN land/* tips are rebased under passed and landing tasks"
    ct add ZZ-P --title p --stage passed --sha "$sha1"
    ct add ZZ-L --title l --stage landing --sha "$sha1"
    local p
    for b in land/zz-p land/zz-l; do
        git -C "$T/work" checkout -q -b "$b" main
        echo "$b" > "$T/work/${b//\//_}.txt"; git -C "$T/work" add -A; git -C "$T/work" commit -qm "rebased $b"
        git -C "$T/work" push -q origin "$b"; git -C "$T/work" checkout -q main
    done
    p=$(git -C "$T/work" rev-parse land/zz-p)
    ct discover --apply
    eq 0 "$RC" "D4 rebased tips exit 0"
    eq passed "$(stage_of ZZ-P)" "D4 branch row never moves passed back"
    eq landing "$(stage_of ZZ-L)" "D4 branch row never moves landing back"
    eq "$sha1" "$(ref_of ZZ-P sha)" "D4 branch row keeps the reviewed sha"
    eq "$p" "$(ref_of ZZ-P tip)" "D4 branch row records the tip"
    eq land/zz-p "$(ref_of ZZ-P branch)" "D4 branch row records the branch"
    eq 0 "$(sql "SELECT count(*) FROM held_imports")" "D4 branch rows never hold"

    log_step "D4 WHEN a dry run reads branches"
    policy '[{"name":"gone","kind":"git-branches","remote":"nosuch","patterns":["fleet/*"]}]'
    ct discover
    eq 0 "$RC" "D4 dry never fetches (no fetch error)"
    has "$OUT" "REFS source=gone no fetch (dry)" "D4 dry reports it used existing refs"
    has "$OUT" "ref_age=" "D4 dry reports ref age"

    log_step "D4 WHEN a fetch hangs past fetch_timeout_s"
    git -C "$T/work" config protocol.ext.allow always
    git -C "$T/work" remote add slow "ext::sh -c sleep% 20"
    policy '[{"name":"slow","kind":"git-branches","remote":"slow","patterns":["fleet/*"]}]' '{"fetch_timeout_s": 1}'
    local t0=$SECONDS
    ct discover --apply
    eq 1 "$RC" "D4 fetch timeout exits 1"
    has "$OUT" "timed out" "D4 fetch timeout named"
    eq yes "$([ $((SECONDS - t0)) -lt 10 ] && echo yes || echo no)" "D4 fetch bounded by fetch_timeout_s"

    log_step "D4 WHEN the remote is unreachable"
    policy '[{"name":"gone","kind":"git-branches","remote":"nosuch","patterns":["fleet/*"]}]'
    ct discover --apply
    eq 1 "$RC" "D4 source error exits 1 (not dead)"
    has "$OUT" "errors=1" "D4 error counted"
    has "$OUT" "ERROR - source=gone" "D4 error line names the source"
}

# ---------------------------------------------------------------- D5
test_d5_json_and_templates() {
    log_step "D5 GIVEN a Gantt-style data.json"
    fresh_env d5
    cat > "$T/data.json" <<JSON
{"data": {"tasks": [{"id": "ZZ-J1", "name": "gantt one", "start": "$(iso $((T0 + 10)))", "grp": "art"},
                    {"id": "ZZ-J2", "name": "gantt two", "start": "$(iso $((T0 + 20)))", "grp": "art"}]}}
JSON
    policy '[{"name":"gantt","kind":"json","path":"'"$T"'/data.json","select":"data.tasks","id":{"field":"id"},"set":{"title":"{name}","group":"{grp}","refs.gantt":"{id}"},"stage_since":"start"}]'
    at 1000; ct discover --apply
    eq 0 "$RC" "D5 apply exits 0"
    eq "gantt one" "$(sql "SELECT title FROM tasks WHERE id='ZZ-J1'")" "D5 title from template"
    eq art "$(sql "SELECT grp FROM tasks WHERE id='ZZ-J2'")" "D5 group field"
    eq planned "$(stage_of ZZ-J1)" "D5 no stage mapping -> planned"

    log_step "D5 WHEN a template names a missing group"
    policy '[{"name":"gantt","kind":"json","path":"'"$T"'/data.json","select":"data.tasks","id":{"field":"id"},"set":{"refs.x":"{nope}"},"stage_since":"start"}]'
    ct discover --apply
    eq 1 "$RC" "D5 missing template group exits 1"
    has "$OUT" "errors=2" "D5 each row errors"
    has "$OUT" "missing=[nope]" "D5 error names the missing group"
}

# ---------------------------------------------------------------- D6
test_d6_dead_source_filter_json() {
    log_step "D6 GIVEN a source that had rows"
    fresh_env d6
    review zz-d REVIEW_ZZ-D_OPUS.md "PASS $SHA_A" 100
    policy "[$(reviews_src), {\"name\":\"lanes\",\"kind\":\"tsv\",\"path\":\"$T/lanes.tsv\",\"id\":{\"column\":\"task\"},\"stage_since\":\"mtime\"}]"
    printf 'task\nZZ-L1\n' > "$T/lanes.tsv"
    at 1000; ct discover --apply
    eq 0 "$RC" "D6 first apply exits 0"
    ct discover --source lanes
    has "$OUT" "sources=1 rows=1" "D6 --source runs one source"
    hasnt "$OUT" "ZZ-D" "D6 --source skips the others"
    ct discover --source nosuch
    eq 2 "$RC" "D6 unknown --source exits 2"
    has "$OUT" "missing=[nosuch]" "D6 unknown source named"

    log_step "D6 WHEN the review glob reads zero rows"
    cfn_safe_rm_tmp "$T/trials"
    ct discover
    eq 2 "$RC" "D6 dead source exits 2 (dry)"
    has "$OUT" "DEAD source=reviews rows=0 previous=1" "D6 dead line"
    ct discover --apply
    eq 2 "$RC" "D6 dead source exits 2 (apply)"
    ct discover --apply
    eq 2 "$RC" "D6 still dead on the next run (previous count kept)"
    ct discover --apply
    eq 2 "$RC" "D6 dead reported a third time"
    ct discover --apply
    eq 0 "$RC" "D6 alarm clears after dead_report_runs (3) reports"
    hasnt "$OUT" "DEAD" "D6 no dead line once cleared"
    review zz-d REVIEW_ZZ-D_OPUS.md "PASS $SHA_A" 100
    ct discover --apply
    eq 0 "$RC" "D6 source back: exit 0"
    cfn_safe_rm_tmp "$T/trials"
    ct discover --apply
    eq 2 "$RC" "D6 a new drop to zero fires again"

    log_step "D6 WHEN an allow_empty source reads zero rows"
    policy "[{\"name\":\"lanes\",\"kind\":\"tsv\",\"allow_empty\":true,\"path\":\"$T/lanes.tsv\",\"id\":{\"column\":\"task\"},\"stage_since\":\"mtime\"}]"
    printf 'task\n' > "$T/lanes.tsv"
    ct discover --apply
    eq 0 "$RC" "D6 allow_empty source is never dead"
}

# ---------------------------------------------------------------- D7
test_d7_reconcile_hook_and_example() {
    log_step "D7 GIVEN discover_on_reconcile"
    fresh_env d7
    review zz-r REVIEW_ZZ-R_OPUS.md "FAIL $SHA_A" 100
    policy "[$(reviews_src)]" '{"discover_on_reconcile": true}'
    at 1000; ct add ZZ-SEED --title seed
    ct reconcile
    eq "" "$(stage_of ZZ-R)" "D7 dry reconcile does not discover-apply"
    ct reconcile --act
    eq building "$(stage_of ZZ-R)" "D7 reconcile --act runs discover --apply first"
    has "$OUT" "DISCOVER sources=1" "D7 reconcile prints the discover summary"
    cfn_safe_rm_tmp "$T/trials"
    ct reconcile --act
    eq 1 "$RC" "D7 a dead source makes reconcile exit 1, never 2"
    has "$OUT" "PROBE-FAIL discover:reviews dead" "D7 dead source reported as a probe failure"

    log_step "D7 the example policy lists the four MDTWII sources"
    local kinds
    kinds=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(" ".join(sorted(s["kind"] for s in d["discover"])))' "$EXAMPLE" 2>&1 || true)
    eq "file-glob file-glob git-branches tsv" "$kinds" "D7 example kinds"
    export CFN_TASKS_POLICY="$EXAMPLE"
    ct discover --source nosuch   # validates every source, reads none (no real paths touched)
    eq 2 "$RC" "D7 example policy loads and validates"
    has "$OUT" "missing=[nosuch]" "D7 example sources validated before the filter"
    hasnt "$OUT" "invalid" "D7 example sources are all valid"
}

# ---------------------------------------------------------------- D8
test_d8_reviews_and_branches_together() {
    log_step "D8 GIVEN a reviews source and a branches source over the same tasks"
    fresh_env d8
    local m1 m2 order
    m1=$(commit fleet/zz-m1 main); m2=$(commit fleet/zz-m2 main)
    git -C "$T/work" push -q origin fleet/zz-m1 fleet/zz-m2
    review zz-m1 REVIEW_ZZ-M1_OPUS.md "PASS $m1" 100
    review zz-m2 REVIEW_ZZ-M2_OPUS.md "FAIL $m2" 100
    local br='{"name":"branches","kind":"git-branches","remote":"origin","patterns":["fleet/*"],"id":{"regex":"^fleet/(?P<id>.+)$"},"set":{"stage":"building"}}'
    for order in "$br, $(reviews_src)" "$(reviews_src), $br"; do
        export CFN_TASKS_DB="$T/ledger-${#order}.db"
        policy "[$order]"
        at 1000; ct discover --apply
        eq 0 "$RC" "D8 first run exits 0"
        has "$OUT" "held=0" "D8 first run holds nothing"
        eq passed "$(stage_of zz-m1)$(stage_of ZZ-M1)" "D8 PASS on the tip -> passed"
        at 2000; ct discover --apply
        eq 0 "$RC" "D8 second run exits 0"
        has "$OUT" "add=0 update=0 held=0" "D8 second run is stable"
    done
}

# ---------------------------------------------------------------- D9
test_d9_conflicting_verdicts() {
    log_step "D9 GIVEN PASS and FAIL for one id on one sha in one run"
    fresh_env d9
    review zz-v REVIEW_ZZ-V_OPUS.md "PASS $SHA_A" 100
    review zz-v REVIEW_ZZ-V_SONNET.md "FAIL $SHA_A" 200
    policy "[$(reviews_src)]"
    at 1000; ct discover --apply
    eq 1 "$RC" "D9 conflicting verdicts exit 1"
    has "$OUT" "held=2" "D9 both verdicts held"
    eq "" "$(stage_of ZZ-V)" "D9 no task created from a conflict"
    eq 2 "$(sql "SELECT count(*) FROM held_imports WHERE reason='verdict conflict'")" "D9 held as verdict conflict"
}

# ---------------------------------------------------------------- D10
test_d10_validation() {
    log_step "D10 GIVEN invalid match.line, a late 'any' match and a bad ref value"
    fresh_env d10
    policy '[{"name":"x","kind":"file-glob","glob":"'"$T"'/h/*.md","match":{"line":"first","regex":"x"}}]'
    ct discover
    eq 2 "$RC" "D10 match.line must be an int or any"
    has "$OUT" "x.match.line" "D10 bad match.line named"
    mkdir -p "$T/h"
    { for _ in $(seq 1 250); do echo filler; done; echo READY; } > "$T/h/HANDOFF_ZZ-H1.md"
    { echo READY; } > "$T/h/HANDOFF_ZZ-H2.md"
    policy '[{"name":"h","kind":"file-glob","glob":"'"$T"'/h/HANDOFF_*.md","match":{"line":"any","regex":"^READY$"},"id":{"regex":"HANDOFF_(?P<id>.+)\\.md$"},"set":{"refs.note":"{path} x"}}]'
    ct discover
    hasnt "$OUT" "ZZ-H1" "D10 'any' stops after 200 lines"
    has "$OUT" "errors=1" "D10 a ref value with a space is a row error"
    has "$OUT" "invalid ref note" "D10 ref value validated by name rules"
}

# ---------------------------------------------------------------- D11
test_d11_latest_per_id_and_conflict_collision() {
    log_step "D11 GIVEN a non-sha TSV with two stages for one id at different times"
    fresh_env d11
    printf 'task\tstage\tat\nZZ-N1\tbuilding\t%s\nZZ-N1\treview\t%s\n' \
        "$((T0 + 100))" "$((T0 + 200))" > "$T/events.tsv"
    policy '[{"name":"ev","kind":"tsv","path":"'"$T"'/events.tsv","id":{"column":"task"},"set":{"stage":"{stage}"},"stage_since":"at"}]'
    at 1000; ct discover --apply
    eq 0 "$RC" "D11 non-sha multi-row exits 0 (newest stage_since wins)"
    eq review "$(stage_of ZZ-N1)" "D11 newest stage wins when rows carry no sha"
    has "$OUT" "held=0" "D11 non-sha rows are not held as verdict conflict"

    log_step "D11 GIVEN PASS and FAIL on the same sha with differing hex case"
    local sha_up=${SHA_A^^}
    review zz-case REVIEW_ZZ-CASE_OPUS.md "PASS $sha_up" 100
    review zz-case REVIEW_ZZ-CASE_SONNET.md "FAIL $SHA_A" 200
    local rev_ci='{"name":"reviews","kind":"file-glob","glob":"'"$T"'/trials/*/REVIEW_*.md","match":{"line":1,"regex":"^(?P<verdict>PASS|FAIL) (?P<sha>[0-9a-fA-F]{40})$"},"id":{"from":"filename","regex":"REVIEW_(?P<id>.+?)_(OPUS|SONNET)\\.md$"},"set":{"stage":{"PASS":"passed","FAIL":"building"},"refs.sha":"{sha}"},"stage_since":"mtime"}'
    policy "[$rev_ci]"
    at 2000; ct discover --apply
    eq 1 "$RC" "D11 case-different sha verdict conflict exits 1"
    has "$OUT" "held=2" "D11 both case-different rows held"
    eq "" "$(stage_of ZZ-CASE)" "D11 no task created on case-different verdict conflict"

    log_step "D11 GIVEN verdict conflict on task id plus an alias row for the same task in one source"
    cfn_safe_rm_tmp "$T/trials"
    ct add ZZ-ALIAS-HOST --title host --stage building --alias zz-alias-alt
    review zz-h REVIEW_ZZ-ALIAS-HOST_OPUS.md "PASS $SHA_A" 100
    review zz-h REVIEW_ZZ-ALIAS-HOST_SONNET.md "FAIL $SHA_A" 200
    review zz-h REVIEW_ZZ-ALIAS-ALT_OPUS.md "PASS $SHA_B" 300
    policy "[$rev_ci]"
    at 3000; ct discover --apply
    eq 1 "$RC" "D11 verdict conflict + alias row exits 1"
    eq building "$(stage_of ZZ-ALIAS-HOST)" "D11 alias row does not bypass verdict conflict on same task"
    has "$OUT" "held=3" "D11 conflict rows and colliding alias row all held"
}

# ---------------------------------------------------------------- D12
test_d12_short_full_sha_and_ancestor() {
    log_step "D12 GIVEN passed tasks with short or case-different shas and real commits"
    fresh_env d12
    local a d a7
    a=$(commit zz-s1 main)
    d=$(commit zz-s1 main)
    a7=${a:0:7}
    local rev_any_sha='{"name":"reviews","kind":"file-glob","glob":"'"$T"'/trials/*/REVIEW_*.md","match":{"line":1,"regex":"^(?P<verdict>PASS|FAIL) (?P<sha>[0-9a-fA-F]{7,40})$"},"id":{"from":"filename","regex":"REVIEW_(?P<id>.+?)_(OPUS|SONNET)\\.md$"},"set":{"stage":{"PASS":"passed","FAIL":"building"},"refs.sha":"{sha}"},"stage_since":"mtime"}'

    ct add ZZ-S1 --title s1 --stage passed --sha "$a7"
    review zz-s1 REVIEW_ZZ-S1_OPUS.md "FAIL $a" 100
    policy "[$rev_any_sha]"
    at 1000; ct discover --apply
    eq 1 "$RC" "D12 FAIL full sha vs stored short sha of same commit exits 1"
    eq passed "$(stage_of ZZ-S1)" "D12 short vs full sha of same commit never regresses"
    eq 1 "$(sql "SELECT count(*) FROM held_imports WHERE import_id='ZZ-S1' AND reason='stage conflict'")" "D12 short vs full sha held as stage conflict"

    cfn_safe_rm_tmp "$T/trials"
    ct add ZZ-S2 --title s2 --stage passed --sha "$a"
    review zz-s2 REVIEW_ZZ-S2_OPUS.md "FAIL $a7" 150
    at 1500; ct discover --apply
    eq 1 "$RC" "D12 FAIL short sha vs stored full sha of same commit exits 1"
    eq passed "$(stage_of ZZ-S2)" "D12 full vs short sha of same commit never regresses"
    eq 1 "$(sql "SELECT count(*) FROM held_imports WHERE import_id='ZZ-S2' AND reason='stage conflict'")" "D12 full vs short sha held as stage conflict"

    log_step "D12 WHEN a reworked task sees a stale PASS using the full sha of its prior short sha"
    cfn_safe_rm_tmp "$T/trials"
    ct add ZZ-S3 --title s3 --stage passed --sha "$a7"
    review zz-s3 REVIEW_ZZ-S3_OPUS.md "FAIL $d" 200
    at 2000; ct discover --apply
    eq building "$(stage_of ZZ-S3)" "D12 rework to descendant d moves to building"
    review zz-s3 REVIEW_ZZ-S3_OPUS.md "PASS $a" 300
    at 2500; ct discover --apply
    eq 0 "$RC" "D12 stale full sha exits 0"
    eq building "$(stage_of ZZ-S3)" "D12 stale full sha matching prior short sha does not promote"
    eq "$d" "$(ref_of ZZ-S3 sha)" "D12 current sha d preserved"

    log_step "D12 WHEN fake sha differs only in hex case"
    cfn_safe_rm_tmp "$T/trials"
    ct add ZZ-S4 --title s4 --stage passed --sha "${SHA_A^^}"
    review zz-s4 REVIEW_ZZ-S4_OPUS.md "FAIL $SHA_A" 350
    at 3000; ct discover --apply
    eq 1 "$RC" "D12 case-different fake sha conflict exits 1"
    eq passed "$(stage_of ZZ-S4)" "D12 case-different fake sha never regresses"
    eq 1 "$(sql "SELECT count(*) FROM held_imports WHERE import_id='ZZ-S4' AND reason='stage conflict'")" "D12 held as stage conflict"

    log_step "D12 WHEN FAIL names a strictly older ancestor with an equal patch (not in ref_history)"
    cfn_safe_rm_tmp "$T/trials"
    git -C "$T/work" checkout -q -b zz-anc main
    printf 'line1\n' > "$T/work/anc.txt"; git -C "$T/work" add anc.txt && git -C "$T/work" commit -qm "add anc"
    local anc_old anc_new
    anc_old=$(git -C "$T/work" rev-parse HEAD)
    git -C "$T/work" revert --no-edit "$anc_old" >/dev/null
    printf 'line1\n' > "$T/work/anc.txt"; git -C "$T/work" add anc.txt && git -C "$T/work" commit -qm "re-add anc"
    anc_new=$(git -C "$T/work" rev-parse HEAD)
    git -C "$T/work" checkout -q main
    ct add ZZ-S5 --title s5 --stage passed --sha "$anc_new"
    review zz-s5 REVIEW_ZZ-S5_OPUS.md "FAIL $anc_old" 400
    at 3500; ct discover --apply
    eq 0 "$RC" "D12 older equal-patch ancestor exits 0"
    eq passed "$(stage_of ZZ-S5)" "D12 older equal-patch ancestor never regresses"
    eq "$anc_new" "$(ref_of ZZ-S5 sha)" "D12 newer sha kept over older ancestor"
}

# ---------------------------------------------------------------- D13
test_d13_odd_inputs_and_config_validation() {
    log_step "D13 GIVEN landed row alongside building row on the same sha"
    fresh_env d13
    review zz-t REVIEW_ZZ-T_OPUS.md "LAND $SHA_A" 200
    review zz-t REVIEW_ZZ-T_SONNET.md "FAIL $SHA_A" 100
    policy '[{"name":"rev","kind":"file-glob","glob":"'"$T"'/trials/*/REVIEW_*.md","match":{"line":1,"regex":"^(?P<verdict>LAND|FAIL) (?P<sha>[0-9a-f]{40})$"},"id":{"from":"filename","regex":"REVIEW_(?P<id>.+?)_(OPUS|SONNET)\\.md$"},"set":{"stage":{"LAND":"landed","FAIL":"building"},"refs.sha":"{sha}"},"stage_since":"mtime"}]'
    at 1000; ct discover --apply
    eq 1 "$RC" "D13 landed + building exits 1"
    has "$OUT" "errors=1" "D13 landed row rejected as row error"
    eq 0 "$(sql "SELECT count(*) FROM held_imports WHERE import_id LIKE 'ZZ-T%'")" "D13 landed row never held into held_imports"
    eq building "$(stage_of ZZ-T)" "D13 valid building row still applied"

    log_step "D13 GIVEN unknown stage hitting a blocked task"
    ct add ZZ-BLK --title blk
    ct block ZZ-BLK --by ZZ-T --reason "wait" --until "$((T0 + 9000))"
    printf 'task\tstage\nZZ-BLK\tbogus\n' > "$T/bogus.tsv"
    policy '[{"name":"b","kind":"tsv","path":"'"$T"'/bogus.tsv","id":{"column":"task"},"set":{"stage":"{stage}"},"stage_since":"mtime"}]'
    at 1500; ct discover --apply
    eq 1 "$RC" "D13 unknown stage on blocked task exits 1"
    has "$OUT" "errors=1" "D13 unknown stage on blocked task is a row error"
    eq blocked "$(stage_of ZZ-BLK)" "D13 blocked task stays blocked"

    log_step "D13 GIVEN oversized TSV (csv.Error), NUL byte TSV, and missing/empty JSON sources"
    python3 -c 'import sys; open(sys.argv[1], "w").write("task\tnote\nZZ-BIG\t" + "x"*200000 + "\n")' "$T/big.tsv"
    policy '[{"name":"big","kind":"tsv","path":"'"$T"'/big.tsv","id":{"column":"task"},"set":{"notes":"{note}"},"stage_since":"mtime"}]'
    ct discover
    eq 1 "$RC" "D13 oversized TSV (csv.Error) exits 1 cleanly"
    has "$OUT" "ERROR - source=big" "D13 csv.Error reported as SourceError"
    hasnt "$OUT" "Traceback" "D13 no traceback on csv.Error"

    printf 'task\tlane\nZZ-NUL\tbad\0val\n' > "$T/nul.tsv"
    policy '[{"name":"nul","kind":"tsv","path":"'"$T"'/nul.tsv","id":{"column":"task"},"set":{"refs.lane":"{lane}"},"stage_since":"mtime"}]'
    ct discover
    eq 1 "$RC" "D13 NUL byte in TSV exits 1 cleanly"
    has "$OUT" "errors=1" "D13 NUL byte in TSV counted as error"
    hasnt "$OUT" "Traceback" "D13 no traceback on NUL TSV"

    : > "$T/empty.json"
    policy '[{"name":"miss","kind":"tsv","path":"'"$T"'/missing.tsv","id":{"column":"task"}},{"name":"emptyj","kind":"json","path":"'"$T"'/empty.json","id":{"field":"id"}}]'
    ct discover
    eq 1 "$RC" "D13 missing TSV and empty JSON exit 1"
    has "$OUT" "errors=2" "D13 both unreadable sources counted"
    hasnt "$OUT" "Traceback" "D13 no traceback on missing/empty files"

    log_step "D13 GIVEN git-branches with symref HEAD, non-commit ref, and non-utf8 branch"
    local blob
    blob=$(printf 'raw' | git -C "$T/work" hash-object -w --stdin)
    git -C "$T/work" update-ref refs/remotes/origin/fleet/zz-blob "$blob"
    git -C "$T/work" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
    local good_sha
    good_sha=$(git -C "$T/work" rev-parse main)
    git -C "$T/work" update-ref "refs/remotes/origin/fleet/zz-bad$(printf '\377')" "$good_sha"
    policy '[{"name":"br","kind":"git-branches","remote":"origin","fetch":false,"patterns":["*","fleet/*"]}]'
    at 2000; ct discover --apply
    eq 1 "$RC" "D13 odd git refs exit 1 (row errors, no crash)"
    hasnt "$OUT" "Traceback" "D13 no traceback on non-commit or non-utf8 git refs"
    eq "" "$(stage_of HEAD)" "D13 symbolic ref origin/HEAD is skipped"
    eq building "$(stage_of main)" "D13 valid branch still created"

    log_step "D13 GIVEN malformed discover source configs and unknown --source on missing ledger"
    local cfg
    for cfg in \
        '[{"name":"p","kind":"git-branches","patterns":"fleet/*"}]' \
        '[{"name":"s","kind":"tsv","path":"'"$T"'/nul.tsv","set":["stage"]}]' \
        '[{"name":"st","kind":"tsv","path":"'"$T"'/nul.tsv","set":{"stage":123}}]' \
        '[{"name":"rf","kind":"tsv","path":"'"$T"'/nul.tsv","set":{"refs.k":5}}]' \
        '[{"name":"fr","kind":"file-glob","glob":"'"$T"'/*.md","id":{"from":"bogus"}}]' \
        '[{"name":"rx","kind":"file-glob","glob":"'"$T"'/*.md","id":{"regex":123}}]' \
        '[{"name":"rm","kind":"git-branches","remote":"-bad","patterns":["fleet/*"]}]'; do
        policy "$cfg"
        ct discover
        eq 2 "$RC" "D13 malformed config exits 2: $cfg"
        has "$OUT" "policy invalid" "D13 malformed config reports policy invalid: $cfg"
        hasnt "$OUT" "Traceback" "D13 no traceback on malformed config: $cfg"
    done

    export CFN_TASKS_DB="$T/never-created.db"
    policy '[{"name":"ok","kind":"tsv","path":"'"$T"'/bogus.tsv","id":{"column":"task"}}]'
    ct discover --apply --source nosuch
    eq 2 "$RC" "D13 apply with unknown --source exits 2"
    local db_state=absent; if [ -f "$T/never-created.db" ]; then db_state=present; fi
    eq absent "$db_state" "D13 apply with unknown --source does not create an empty ledger"
}

test_d1_file_glob_dry_then_apply
test_d2_stage_rules
test_d3_tsv_aliases_alias_only
test_d4_git_branches
test_d5_json_and_templates
test_d6_dead_source_filter_json
test_d7_reconcile_hook_and_example
test_d8_reviews_and_branches_together
test_d9_conflicting_verdicts
test_d10_validation
test_d11_latest_per_id_and_conflict_collision
test_d12_short_full_sha_and_ancestor
test_d13_odd_inputs_and_config_validation
print_test_summary
