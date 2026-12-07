#!/usr/bin/env bash
# tests/test-cfn-proof.sh
# Landing proof records (git notes refs/notes/cfn-proof) and cfn-tasks integration.
# Isolation: temp bare origin.git + work clones, temp ledger and policy, pinned CFN_TASKS_NOW.
set -euo pipefail
PROJECT_ROOT=$(git rev-parse --show-toplevel)
# shellcheck source=/dev/null
source "$PROJECT_ROOT/tests/test-utils.sh"

CLI="$PROJECT_ROOT/.claude/skills/cfn-tasks/cli/cfn-tasks"
BASE_TMP=$(mktemp -d "${TMPDIR:-/tmp}/cfn-proof-XXXXXX") || exit 1
cleanup() { cfn_safe_rm_tmp "$BASE_TMP" >/dev/null 2>&1 || true; }
trap cleanup EXIT

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid
export GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid
export CFN_TASKS_WHOAMI_CMD=""

T0=1796601600                      # 2026-12-07T00:00:00Z, synthetic clock origin

eq()    { assert_equals "$1" "$2" "$3" || true; }
has()   { assert_contains "$1" "$2" "$3" || true; }
hasnt() { assert_not_contains "$1" "$2" "$3" || true; }
ct()    { OUT=$("$CLI" "$@" 2>&1) && RC=0 || RC=$?; }
at()    { export CFN_TASKS_NOW=$((T0 + $1)); }
sql()   { python3 -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); print("\n".join("|".join(str(x) for x in r) for r in c.execute(sys.argv[2])))' "$CFN_TASKS_DB" "$1" 2>&1 || true; }

fresh_env() {
    T="$BASE_TMP/$1"; mkdir -p "$T"
    git init -q --bare -b main "$T/origin.git"
    git clone -q "$T/origin.git" "$T/work" 2>/dev/null || {
        git init -q -b main "$T/work"
        git -C "$T/work" remote add origin "$T/origin.git"
    }
    git -C "$T/work" checkout -q -B main
    echo "base $1" > "$T/work/base.txt"
    git -C "$T/work" add base.txt
    git -C "$T/work" commit -qm "base commit"
    git -C "$T/work" push -q -u origin main
    export CFN_TASKS_DB="$T/ledger.db"
    export CFN_TASKS_REPO="$T/work"
    export CFN_TASKS_POLICY="$T/policy.json"
    export CFN_TASKS_HEARTBEAT="$T/reconcile.heartbeat"
    export CFN_TASKS_MAIL_CMD="true"
    cat > "$T/tests-pass.json" <<'JSON'
{"command":"tools/vps/suite.sh --full","passed":100,"failed":0,"skipped":2,"log":"~/gate-logs/r-1.log","log_sha256":"abc123"}
JSON
    cat > "$T/tests-fail.json" <<'JSON'
{"command":"tools/vps/suite.sh --full","passed":99,"failed":1,"skipped":0,"log":"~/gate-logs/r-2.log","log_sha256":"def456"}
JSON
    cat > "$T/gate-pass.json" <<'JSON'
{"result":"pass","run_id":"r-1","tools_sha":"5e77f0cd70000000000000000000000000000000"}
JSON
    cat > "$T/gate-fail.json" <<'JSON'
{"result":"fail","run_id":"r-2","tools_sha":"5e77f0cd70000000000000000000000000000000"}
JSON
    write_policy '{}'
    at 0
}

write_policy() {
    python3 - "$CFN_TASKS_POLICY" "$1" <<'PY'
import json, sys
base = {"main_ref": {"remote": "origin", "branch": "main", "fetch": True, "max_ref_age_minutes": 60},
        "mail": {"enabled": False}}
base.update(json.loads(sys.argv[2]))
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(base, fh)
PY
}

make_commit() {
    local repo="$1" file="$2" msg="$3"
    echo "$msg $RANDOM" >> "$repo/$file"
    git -C "$repo" add "$file"
    git -C "$repo" commit -qm "$msg"
    git -C "$repo" rev-parse HEAD
}

# ---------------------------------------------------------------- P1
test_p1_add_show_roundtrip() {
    log_step "P1 GIVEN a commit, proof add + proof show round-trips with tree filled in"
    fresh_env p1
    local sha tree
    sha=$(make_commit "$T/work" a.txt "feat a")
    tree=$(git -C "$T/work" rev-parse "$sha^{tree}")
    at 100
    ct --actor rev-session-1 proof add "$sha" --kind review --verdict PASS --by review:fable \
        --review-file trials/x/REVIEW_A.md --round R1 --note "looks clean"
    eq 0 "$RC" "P1 proof add review exits 0"

    ct proof show "$sha"
    eq 0 "$RC" "P1 proof show exits 0"
    has "$OUT" "$sha" "P1 show includes commit sha"
    has "$OUT" "$tree" "P1 show includes tree sha"
    has "$OUT" "review:fable" "P1 show includes reviewer id"
    has "$OUT" "bad_lines=0" "P1 show reports bad_lines=0"

    ct proof show "$sha" --json
    eq 0 "$RC" "P1 proof show --json exits 0"
    local parsed
    parsed=$(python3 -c '
import json, sys
d = json.loads(sys.argv[1])
r = d["records"][0]
print(r["v"], r["sha"], r["tree"], r["kind"], r["verdict"], r["by"], r["actor"], r["review"]["file"], r["review"]["round"], r["note"], d["bad_lines"])
' "$OUT")
    eq "1 $sha $tree review PASS review:fable rev-session-1 trials/x/REVIEW_A.md R1 looks clean 0" "$parsed" "P1 JSON round-trip fields match"
}

# ---------------------------------------------------------------- P2
test_p2_bad_inputs() {
    log_step "P2 GIVEN bad sha, unknown commit, or bad kind, proof add exits 2"
    fresh_env p2
    local sha
    sha=$(make_commit "$T/work" a.txt "feat a")

    ct proof add "not-a-sha" --kind review --verdict PASS --by review:fable
    eq 2 "$RC" "P2 bad sha exits 2"

    ct proof add "${sha:0:12}" --kind review --verdict PASS --by review:fable
    eq 2 "$RC" "P2 short sha exits 2 (requires full sha)"

    ct proof add "1111111111111111111111111111111111111111" --kind review --verdict PASS --by review:fable
    eq 2 "$RC" "P2 unknown commit exits 2"

    ct proof add "$sha" --kind bogus --verdict PASS --by review:fable
    eq 2 "$RC" "P2 bad kind exits 2"

    ct proof add "$sha" --kind gate --verdict PASS --by suite.sh@vps
    eq 2 "$RC" "P2 gate without tests/gate json exits 2"

    ct proof show "$sha"
    eq 1 "$RC" "P2 show with no note exits 1"
}

# ---------------------------------------------------------------- P3
test_p3_verify_noproof() {
    log_step "P3 GIVEN a commit with no proof note, verify returns NOPROOF and exits 1"
    fresh_env p3
    local sha
    sha=$(make_commit "$T/work" a.txt "feat a")
    ct proof verify "$sha"
    eq 1 "$RC" "P3 verify with no note exits 1"
    has "$OUT" "PROOF NOPROOF $sha" "P3 output names NOPROOF and sha"
}

# ---------------------------------------------------------------- P4
test_p4_gate_pass_and_review_pass() {
    log_step "P4 GIVEN gate PASS and review PASS on a commit, verify exits 0"
    fresh_env p4
    local sha
    sha=$(make_commit "$T/work" a.txt "feat a")
    at 100
    ct proof add "$sha" --kind review --verdict PASS --by review:fable --review-file r.md --round R1
    eq 0 "$RC" "P4 add review exits 0"
    at 110
    ct proof add "$sha" --kind gate --verdict PASS --by suite.sh@vps \
        --tests-json "$T/tests-pass.json" --gate-json "$T/gate-pass.json"
    eq 0 "$RC" "P4 add gate exits 0"

    ct proof verify "$sha"
    eq 0 "$RC" "P4 verify exits 0"
    has "$OUT" "PROOF PASS $sha" "P4 output says PROOF PASS"
}

# ---------------------------------------------------------------- P5
test_p5_newer_review_fail_same_by() {
    log_step "P5 GIVEN gate PASS + review PASS then newer review FAIL by same by, verify returns FAIL"
    fresh_env p5
    local sha
    sha=$(make_commit "$T/work" a.txt "feat a")
    at 100
    ct proof add "$sha" --kind review --verdict PASS --by review:fable
    eq 0 "$RC" "P5 first review PASS added"
    at 110
    ct proof add "$sha" --kind gate --verdict PASS --by suite.sh@vps \
        --tests-json "$T/tests-pass.json" --gate-json "$T/gate-pass.json"
    eq 0 "$RC" "P5 gate PASS added"
    at 120
    ct proof add "$sha" --kind review --verdict FAIL --by review:fable
    eq 0 "$RC" "P5 newer review FAIL added"

    ct proof verify "$sha"
    eq 1 "$RC" "P5 verify exits 1"
    has "$OUT" "PROOF FAIL $sha" "P5 output says PROOF FAIL"
}

# ---------------------------------------------------------------- P6
test_p6_gate_pass_with_failed_tests() {
    log_step "P6 GIVEN gate PASS with tests.failed > 0, verify returns FAIL"
    fresh_env p6
    local sha
    sha=$(make_commit "$T/work" a.txt "feat a")
    at 100
    ct proof add "$sha" --kind review --verdict PASS --by review:fable
    at 110
    ct proof add "$sha" --kind gate --verdict PASS --by suite.sh@vps \
        --tests-json "$T/tests-fail.json" --gate-json "$T/gate-pass.json"
    eq 0 "$RC" "P6 gate record added"

    ct proof verify "$sha"
    eq 1 "$RC" "P6 verify exits 1 when tests.failed > 0"
    has "$OUT" "PROOF FAIL $sha" "P6 output says PROOF FAIL"
}

# ---------------------------------------------------------------- P7
test_p7_min_reviews_2() {
    log_step "P7 GIVEN policy min_reviews=2, one reviewer gives FAIL and two gives PASS"
    fresh_env p7
    write_policy '{"proof":{"min_reviews":2}}'
    local sha
    sha=$(make_commit "$T/work" a.txt "feat a")
    at 100
    ct proof add "$sha" --kind review --verdict PASS --by review:fable
    at 110
    ct proof add "$sha" --kind gate --verdict PASS --by suite.sh@vps \
        --tests-json "$T/tests-pass.json" --gate-json "$T/gate-pass.json"
    ct proof verify "$sha"
    eq 1 "$RC" "P7 one reviewer with min_reviews=2 exits 1"
    has "$OUT" "PROOF FAIL $sha" "P7 reports FAIL"

    # Same reviewer adding a second PASS still counts as 1 distinct reviewer
    at 115
    ct proof add "$sha" --kind review --verdict PASS --by review:fable
    ct proof verify "$sha"
    eq 1 "$RC" "P7 duplicate reviewer by does not satisfy min_reviews=2"

    at 120
    ct proof add "$sha" --kind review --verdict PASS --by review:opus
    ct proof verify "$sha"
    eq 0 "$RC" "P7 two distinct reviewers satisfy min_reviews=2"
    has "$OUT" "PROOF PASS $sha" "P7 reports PASS"
}

# ---------------------------------------------------------------- P8
test_p8_covers_ancestor_and_non_ancestor() {
    log_step "P8 GIVEN covers review on branch sha + gate on merge -> PASS; non-ancestor covers ignored"
    fresh_env p8
    # Create an unrelated branch (not ancestor of merge)
    git -C "$T/work" checkout -q -b unrelated
    local unrelated_sha
    unrelated_sha=$(make_commit "$T/work" unrelated.txt "unrelated work")
    at 90
    ct proof add "$unrelated_sha" --kind review --verdict PASS --by review:unrelated

    # Create feature branch and advance main, then merge
    git -C "$T/work" checkout -q main
    git -C "$T/work" checkout -q -b feat
    local branch_sha
    branch_sha=$(make_commit "$T/work" feat.txt "feature work")
    git -C "$T/work" checkout -q main
    make_commit "$T/work" main2.txt "advance main" >/dev/null
    git -C "$T/work" merge -q --no-ff feat -m "merge feat"
    local merge_sha
    merge_sha=$(git -C "$T/work" rev-parse HEAD)

    # First: gate on merge covers ONLY unrelated_sha -> must NOT grant review
    at 100
    ct proof add "$merge_sha" --kind gate --verdict PASS --by suite.sh@vps \
        --covers "$unrelated_sha" \
        --tests-json "$T/tests-pass.json" --gate-json "$T/gate-pass.json"
    eq 0 "$RC" "P8 add gate with non-ancestor covers exits 0"
    ct proof verify "$merge_sha"
    eq 1 "$RC" "P8 non-ancestor covers is ignored -> verify exits 1"
    has "$OUT" "PROOF FAIL $merge_sha" "P8 reports FAIL without ancestor review"

    # Now review branch_sha and add newer gate covering branch_sha -> PASS
    at 110
    ct proof add "$branch_sha" --kind review --verdict PASS --by review:fable
    at 120
    ct proof add "$merge_sha" --kind gate --verdict PASS --by suite.sh@vps \
        --covers "$branch_sha" \
        --tests-json "$T/tests-pass.json" --gate-json "$T/gate-pass.json"
    ct proof verify "$merge_sha"
    eq 0 "$RC" "P8 ancestor covers grants review -> verify exits 0"
    has "$OUT" "PROOF PASS $merge_sha" "P8 reports PASS"
}

# ---------------------------------------------------------------- P9
test_p9_merge_rescue() {
    log_step "P9 GIVEN equal-tree merge rescue PASS and unequal-tree merge NOPROOF"
    fresh_env p9
    git -C "$T/work" checkout -q -b feat
    local feat_sha
    feat_sha=$(make_commit "$T/work" feat.txt "feat on up-to-date branch")
    at 100
    ct proof add "$feat_sha" --kind review --verdict PASS --by review:fable
    at 110
    ct proof add "$feat_sha" --kind gate --verdict PASS --by suite.sh@vps \
        --tests-json "$T/tests-pass.json" --gate-json "$T/gate-pass.json"

    # Merge feat into main with --no-ff while main has NOT diverged -> tree(merge) == tree(feat)
    git -C "$T/work" checkout -q main
    git -C "$T/work" merge -q --no-ff feat -m "Merge commit feat"
    local equal_merge
    equal_merge=$(git -C "$T/work" rev-parse HEAD)
    ct proof verify "$equal_merge"
    eq 0 "$RC" "P9 equal-tree merge rescue exits 0"
    has "$OUT" "PROOF PASS $equal_merge" "P9 equal-tree merge reports PASS"

    # Now diverge main and create another branch, prove branch, merge -> tree(merge) != tree(branch)
    git -C "$T/work" checkout -q -b feat2
    local feat2_sha
    feat2_sha=$(make_commit "$T/work" feat2.txt "feat2")
    at 120
    ct proof add "$feat2_sha" --kind review --verdict PASS --by review:fable
    at 130
    ct proof add "$feat2_sha" --kind gate --verdict PASS --by suite.sh@vps \
        --tests-json "$T/tests-pass.json" --gate-json "$T/gate-pass.json"

    git -C "$T/work" checkout -q main
    make_commit "$T/work" main_diverge.txt "diverge main" >/dev/null
    git -C "$T/work" merge -q --no-ff feat2 -m "Merge diverged feat2"
    local unequal_merge
    unequal_merge=$(git -C "$T/work" rev-parse HEAD)
    ct proof verify "$unequal_merge"
    eq 1 "$RC" "P9 unequal-tree merge exits 1"
    has "$OUT" "PROOF NOPROOF $unequal_merge" "P9 unequal-tree merge reports NOPROOF"
}

# ---------------------------------------------------------------- P10
test_p10_forged_lines_bad_lines() {
    log_step "P10 GIVEN hand-forged note lines with wrong sha or wrong tree, bad_lines reported and no grant"
    fresh_env p10
    local sha other_sha tree fake_tree
    other_sha=$(make_commit "$T/work" other.txt "other")
    sha=$(make_commit "$T/work" a.txt "target")
    tree=$(git -C "$T/work" rev-parse "$sha^{tree}")
    fake_tree="4b825dc642cb6eb9a060e54bf8d69288fbee4904"

    # Hand-forge a note with wrong sha
    local bad_sha_line="{\"v\":1,\"sha\":\"$other_sha\",\"tree\":\"$tree\",\"kind\":\"review\",\"verdict\":\"PASS\",\"by\":\"review:fable\",\"at\":\"2026-12-07T00:01:00Z\"}"
    git -C "$T/work" notes --ref=cfn-proof add -f -m "$bad_sha_line" "$sha"

    ct proof verify "$sha" --json
    eq 1 "$RC" "P10 wrong sha line does not grant"
    has "$OUT" '"bad_lines": 1' "P10 wrong sha reports bad_lines=1"

    # Hand-forge a note with wrong tree
    local bad_tree_line="{\"v\":1,\"sha\":\"$sha\",\"tree\":\"$fake_tree\",\"kind\":\"gate\",\"verdict\":\"PASS\",\"by\":\"suite.sh@vps\",\"at\":\"2026-12-07T00:02:00Z\",\"tests\":{\"command\":\"t\",\"passed\":1,\"failed\":0},\"gate\":{\"result\":\"pass\",\"run_id\":\"r\",\"tools_sha\":\"$sha\"}}"
    git -C "$T/work" notes --ref=cfn-proof add -f -m "$bad_tree_line" "$sha"

    ct proof verify "$sha" --json
    eq 1 "$RC" "P10 wrong tree line does not grant"
    has "$OUT" '"bad_lines": 1' "P10 wrong tree reports bad_lines=1"

    ct proof show "$sha"
    eq 0 "$RC" "P10 show on note with forged line exits 0"
    has "$OUT" "bad_lines=1" "P10 show reports bad_lines=1"
}

# ---------------------------------------------------------------- P11
test_p11_concurrent_clones_push_retry() {
    log_step "P11 GIVEN two clones adding notes concurrently, push retries and merges so both lines reach remote"
    fresh_env p11
    local sha
    sha=$(make_commit "$T/work" a.txt "shared commit")
    git -C "$T/work" push -q origin main

    git clone -q "$T/origin.git" "$T/clone2"

    # Clone 1 adds review and pushes
    at 100
    CFN_TASKS_REPO="$T/work" ct proof add "$sha" --kind review --verdict PASS --by review:fable --push origin
    eq 0 "$RC" "P11 clone1 add --push exits 0"

    # Clone 2 (without fetching first) adds gate and pushes -> must retry, fetch+merge, push
    at 110
    CFN_TASKS_REPO="$T/clone2" ct proof add "$sha" --kind gate --verdict PASS --by suite.sh@vps \
        --tests-json "$T/tests-pass.json" --gate-json "$T/gate-pass.json" --push origin
    eq 0 "$RC" "P11 clone2 concurrent add --push retries and exits 0"

    # Clone 1 fetches and verifies -> sees both review and gate -> PASS
    CFN_TASKS_REPO="$T/work" ct proof fetch origin
    eq 0 "$RC" "P11 clone1 proof fetch exits 0"
    CFN_TASKS_REPO="$T/work" ct proof verify "$sha"
    eq 0 "$RC" "P11 clone1 verifies PASS with both merged records"
    has "$OUT" "PROOF PASS $sha" "P11 merged note gives PROOF PASS"
}

# ---------------------------------------------------------------- P12
test_p12_import_review_and_list() {
    log_step "P12 GIVEN PASS/FAIL review files and a non-verdict file, import-review and list work"
    fresh_env p12
    local sha
    sha=$(make_commit "$T/work" a.txt "reviewed commit")
    printf 'PASS %s\nLooks great.\n' "$sha" > "$T/REVIEW_TASK_R2_FABLE.md"
    printf 'Not a verdict header\n' > "$T/NOTES.md"

    at 200
    ct proof import-review "$T/REVIEW_TASK_R2_FABLE.md" --repo "$T/work" --by review:fable
    eq 0 "$RC" "P12 import-review on PASS file exits 0"

    ct proof show "$sha" --json
    eq 0 "$RC" "P12 show after import-review exits 0"
    has "$OUT" "REVIEW_TASK_R2_FABLE.md" "P12 imported record carries review.file"
    has "$OUT" '"verdict": "PASS"' "P12 imported record carries PASS"

    ct proof import-review "$T/NOTES.md" --repo "$T/work" --by review:fable
    eq 1 "$RC" "P12 import-review on non-verdict file exits 1"

    # Also add gate so list shows PASS
    at 210
    ct proof add "$sha" --kind gate --verdict PASS --by suite.sh@vps \
        --tests-json "$T/tests-pass.json" --gate-json "$T/gate-pass.json"

    ct proof list
    eq 0 "$RC" "P12 proof list exits 0"
    has "$OUT" "$sha PASS" "P12 proof list prints sha and verdict"

    ct proof list --json
    eq 0 "$RC" "P12 proof list --json exits 0"
    has "$OUT" "\"sha\": \"$sha\"" "P12 list --json includes sha"

    ct proof list --since "2099-01-01T00:00:00Z"
    eq 0 "$RC" "P12 proof list --since future exits 0"
    hasnt "$OUT" "$sha" "P12 future --since filters out older records"
}

# ---------------------------------------------------------------- P13
test_p13_landprobe_and_move_landed_integration() {
    log_step "P13 GIVEN landed commits with and without proof, landprobe facts, git-landed-proof, and require_for_landed work"
    fresh_env p13
    local sha_noproof sha_pass
    sha_noproof=$(make_commit "$T/work" f1.txt "no proof commit")
    sha_pass=$(make_commit "$T/work" f2.txt "proved commit")
    git -C "$T/work" push -q origin main

    at 100
    ct proof add "$sha_pass" --kind review --verdict PASS --by review:fable
    at 110
    ct proof add "$sha_pass" --kind gate --verdict PASS --by suite.sh@vps \
        --tests-json "$T/tests-pass.json" --gate-json "$T/gate-pass.json"

    # 1. git-landed probe carries proof facts when landed=true
    local payload
    payload=$(printf '[{"id":"T-NOP","refs":{"sha":"%s"}},{"id":"T-OK","refs":{"sha":"%s"}}]' "$sha_noproof" "$sha_pass")
    OUT=$(printf '%s' "$payload" | "$CLI" probe git-landed 2>&1) && RC=0 || RC=$?
    eq 0 "$RC" "P13 probe git-landed exits 0"
    local check_gl
    check_gl=$(python3 -c '
import json, sys
d = json.loads(sys.argv[1])
print(d["T-NOP"]["landed"], d["T-NOP"]["proof"]["result"], d["T-OK"]["landed"], d["T-OK"]["proof"]["result"])
' "$OUT")
    eq "True NOPROOF True PASS" "$check_gl" "P13 git-landed carries proof verdict on landed tasks"

    # 2. git-landed-proof probe requires both landed AND proof PASS
    OUT=$(printf '%s' "$payload" | "$CLI" probe git-landed-proof 2>&1) && RC=0 || RC=$?
    eq 0 "$RC" "P13 probe git-landed-proof exits 0"
    local check_glp
    check_glp=$(python3 -c '
import json, sys
d = json.loads(sys.argv[1])
print(d["T-NOP"]["landed"], "|".join(d["T-NOP"].get("missing", [])), d["T-OK"]["landed"])
' "$OUT")
    eq "False PASS proof for $sha_noproof True" "$check_glp" "P13 git-landed-proof refuses unproved commit with missing message"

    # 3. Built-in git-landed-proof cannot be overridden in policy
    write_policy '{"probes":{"git-landed-proof":"/bin/true"}}'
    ct where
    eq 2 "$RC" "P13 overriding git-landed-proof refused at policy load"
    has "$OUT" "probes.git-landed-proof" "P13 error names probes.git-landed-proof"

    # 4. ops.move landed with require_for_landed=true refuses unproved, accepts proved, records proof in evidence
    write_policy '{"proof":{"require_for_landed":true}}'
    at 200
    ct add T-NOP --title "no proof" --stage passed --sha "$sha_noproof"
    eq 0 "$RC" "P13 add T-NOP exits 0"
    ct add T-OK --title "has proof" --stage passed --sha "$sha_pass"
    eq 0 "$RC" "P13 add T-OK exits 0"

    ct move T-NOP landed
    eq 1 "$RC" "P13 move landed refused when require_for_landed=true and no proof"
    has "$OUT" "PASS proof for $sha_noproof" "P13 refusal names missing PASS proof"

    ct move T-OK landed
    eq 0 "$RC" "P13 move landed succeeds when proof is PASS"
    local ev
    ev=$(sql "SELECT evidence FROM events WHERE task_id='T-OK' AND to_stage='landed'")
    has "$ev" '"proof"' "P13 landed event evidence includes proof"
    has "$ev" '"PASS"' "P13 landed event evidence records PASS"
}

test_p1_add_show_roundtrip
test_p2_bad_inputs
test_p3_verify_noproof
test_p4_gate_pass_and_review_pass
test_p5_newer_review_fail_same_by
test_p6_gate_pass_with_failed_tests
test_p7_min_reviews_2
test_p8_covers_ancestor_and_non_ancestor
test_p9_merge_rescue
test_p10_forged_lines_bad_lines
test_p11_concurrent_clones_push_retry
test_p12_import_review_and_list
test_p13_landprobe_and_move_landed_integration
print_test_summary
