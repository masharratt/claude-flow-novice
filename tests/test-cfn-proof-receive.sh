#!/usr/bin/env bash
# tests/test-cfn-proof-receive.sh
# Server pre-receive lock tests using temp bare repos only (never ssh).
set -euo pipefail
PROJECT_ROOT=$(git rev-parse --show-toplevel)
# shellcheck source=/dev/null
source "$PROJECT_ROOT/tests/test-utils.sh"

CLI="$PROJECT_ROOT/.claude/skills/cfn-tasks/cli/cfn-tasks"
LOCK="$PROJECT_ROOT/.claude/skills/cfn-tasks/server/cfn-proof-lock.sh"
INSTALL_REMOTE="$PROJECT_ROOT/.claude/skills/cfn-tasks/server/install-remote.sh"
BASE_TMP=$(mktemp -d "${TMPDIR:-/tmp}/cfn-proof-receive-XXXXXX") || exit 1
cleanup() { cfn_safe_rm_tmp "$BASE_TMP" >/dev/null 2>&1 || true; }
trap cleanup EXIT

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid
export GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid
export CFN_TASKS_WHOAMI_CMD=""

T0=1796601600                      # 2026-12-07T00:00:00Z

eq()    { assert_equals "$1" "$2" "$3" || true; }
ne()    { if [ "$1" = "$2" ]; then assert_equals "not $1" "$2" "$3" || true; else assert_equals "nonzero" "nonzero" "$3" || true; fi; }
has()   { assert_contains "$1" "$2" "$3" || true; }
hasnt() { assert_not_contains "$1" "$2" "$3" || true; }
ct()    { OUT=$("$CLI" "$@" 2>&1) && RC=0 || RC=$?; }
lk()    { OUT=$(bash "$LOCK" "$@" 2>&1) && RC=0 || RC=$?; }
gp()    { OUT=$(git -C "$1" "${@:2}" 2>&1) && RC=0 || RC=$?; }
at()    { export CFN_TASKS_NOW=$((T0 + $1)); }

fresh_bare() {
    T="$BASE_TMP/$1"; mkdir -p "$T"
    git init -q --bare -b main "$T/origin.git"
    git init -q -b main "$T/work"
    git -C "$T/work" remote add origin "$T/origin.git"
    echo "init $1" > "$T/work/init.txt"
    git -C "$T/work" add init.txt
    git -C "$T/work" commit -qm "init"
    git -C "$T/work" push -q -u origin main
    export CFN_TASKS_REPO="$T/work"
    export CFN_TASKS_POLICY="$T/policy.json"
    printf '{"main_ref":{"remote":"origin","branch":"main","fetch":true}}\n' > "$CFN_TASKS_POLICY"
    cat > "$T/tests-pass.json" <<'JSON'
{"command":"suite.sh","passed":42,"failed":0,"skipped":0,"log":"~/r.log","log_sha256":"aaa"}
JSON
    cat > "$T/gate-pass.json" <<'JSON'
{"result":"pass","run_id":"r-1","tools_sha":"5e77f0cd70000000000000000000000000000000"}
JSON
    at 0
}

make_commit() {
    local repo="$1" file="$2" msg="$3"
    mkdir -p "$(dirname "$repo/$file")"
    echo "$msg $RANDOM" >> "$repo/$file"
    git -C "$repo" add "$file"
    git -C "$repo" commit -qm "$msg"
    git -C "$repo" rev-parse HEAD
}

add_full_proof() {
    local sha="$1"
    at 100
    ct proof add "$sha" --kind review --verdict PASS --by review:fable --review-file r.md --round R1
    at 110
    ct proof add "$sha" --kind gate --verdict PASS --by suite.sh@vps \
        --tests-json "$T/tests-pass.json" --gate-json "$T/gate-pass.json"
}

# ---------------------------------------------------------------- R1
test_r1_install_idempotent_and_chaining() {
    log_step "R1 GIVEN an existing pre-receive hook, install chains it, is idempotent, and local failure refuses"
    fresh_bare r1

    # Write a pre-existing hook that refuses when sentinel file exists and records stdin receipt
    cat > "$T/origin.git/hooks/pre-receive" <<EOF
#!/usr/bin/env bash
cat > "$T/local_hook_stdin.txt"
if [ -f "$T/local_fail" ]; then
    echo "local-hook-refused" >&2
    exit 1
fi
exit 0
EOF
    chmod +x "$T/origin.git/hooks/pre-receive"

    lk install "$T/origin.git"
    eq 0 "$RC" "R1 first install exits 0"
    has "$OUT" "installed mode=warn" "R1 first install prints installed mode=warn"
    local has_local=no; [ -x "$T/origin.git/hooks/pre-receive.local" ] && has_local=yes
    eq yes "$has_local" "R1 existing pre-receive moved to pre-receive.local"

    # Second install is idempotent and does not clobber pre-receive.local
    lk install "$T/origin.git"
    eq 0 "$RC" "R1 second install exits 0 (idempotent)"
    has "$OUT" "installed mode=warn" "R1 second install preserves mode=warn"

    # Trigger local hook failure -> push refused even in warn mode
    touch "$T/local_fail"
    make_commit "$T/work" a.txt "should fail in local hook" >/dev/null
    gp "$T/work" push origin main
    ne 0 "$RC" "R1 chained local hook failure refuses push"
    has "$OUT" "local-hook-refused" "R1 local hook error printed"
    local got_stdin=no; [ -s "$T/local_hook_stdin.txt" ] && got_stdin=yes
    eq yes "$got_stdin" "R1 chained local hook received stdin lines"

    # Remove failure sentinel -> push succeeds in warn mode and lock.log records it (proving lock hook also got stdin!)
    rm -f "$T/local_fail"
    gp "$T/work" push origin main
    eq 0 "$RC" "R1 push succeeds when local hook passes and mode=warn"
    local log_body; log_body=$(cat "$T/origin.git/cfn-proof/lock.log" 2>/dev/null || true)
    has "$log_body" "refs/heads/main" "R1 cfn-proof-receive also received stdin after local hook"

    # Non-bare repo exits 3
    lk install "$T/work"
    eq 3 "$RC" "R1 install on non-bare repo exits 3"
}

# ---------------------------------------------------------------- R2
test_r2_enforce_without_proof() {
    log_step "R2 GIVEN enforce mode, pushing main without proof is refused and names sha"
    fresh_bare r2
    lk install "$T/origin.git"
    lk mode "$T/origin.git" enforce
    eq 0 "$RC" "R2 mode enforce exits 0"

    local sha
    sha=$(make_commit "$T/work" a.txt "unproved")
    gp "$T/work" push origin main
    ne 0 "$RC" "R2 push main without proof refused"
    has "$OUT" "$sha" "R2 refusal text names the commit sha"
    has "$OUT" "cfn-tasks proof verify $sha" "R2 refusal includes verify hint"
}

# ---------------------------------------------------------------- R3
test_r3_proof_first_then_main() {
    log_step "R3 GIVEN proof pushed first then main, enforce accepts"
    fresh_bare r3
    lk install "$T/origin.git"
    lk mode "$T/origin.git" enforce

    local sha
    sha=$(make_commit "$T/work" a.txt "proved")
    add_full_proof "$sha"
    ct proof push origin
    eq 0 "$RC" "R3 proof push exits 0"

    gp "$T/work" push origin main
    eq 0 "$RC" "R3 main push accepted after proof pushed"

    lk check "$T/origin.git" "$sha"
    eq 0 "$RC" "R3 lock check on proved sha exits 0"
    has "$OUT" "PASS" "R3 lock check reports PASS"
}

# ---------------------------------------------------------------- R4
test_r4_atomic_notes_and_main() {
    log_step "R4 GIVEN --atomic push of notes and main together, quarantine read accepts"
    fresh_bare r4
    lk install "$T/origin.git"
    lk mode "$T/origin.git" enforce

    local sha
    sha=$(make_commit "$T/work" a.txt "atomic proved")
    add_full_proof "$sha"

    gp "$T/work" push --atomic origin refs/notes/cfn-proof main
    eq 0 "$RC" "R4 atomic push of notes+main accepted via quarantine"
}

# ---------------------------------------------------------------- R5
test_r5_warn_mode_logs_would_refuse() {
    log_step "R5 GIVEN warn mode, unproved push is accepted and WOULD REFUSE is printed and logged"
    fresh_bare r5
    lk install "$T/origin.git"

    local sha
    sha=$(make_commit "$T/work" a.txt "warn commit")
    gp "$T/work" push origin main
    eq 0 "$RC" "R5 warn mode accepts unproved push"
    has "$OUT" "WOULD REFUSE" "R5 warn mode prints WOULD REFUSE"

    local log_body
    log_body=$(cat "$T/origin.git/cfn-proof/lock.log" 2>/dev/null || true)
    has "$log_body" "$sha" "R5 lock.log records commit sha"
    has "$log_body" "warn" "R5 lock.log records warn mode"

    lk status "$T/origin.git"
    eq 0 "$RC" "R5 status exits 0"
    has "$OUT" "mode=warn" "R5 status reports mode=warn"
    has "$OUT" "$sha" "R5 status shows recent lock.log lines"
}

# ---------------------------------------------------------------- R6
test_r6_notes_add_only_and_no_delete() {
    log_step "R6 GIVEN notes ref updates, append is accepted, rewrite and delete are refused"
    fresh_bare r6
    lk install "$T/origin.git"
    lk mode "$T/origin.git" enforce

    local sha
    sha=$(make_commit "$T/work" a.txt "target")
    at 100
    ct proof add "$sha" --kind review --verdict PASS --by review:fable --push origin
    eq 0 "$RC" "R6 initial note push accepted"

    # Append a second line -> accepted
    at 110
    ct proof add "$sha" --kind gate --verdict PASS --by suite.sh@vps \
        --tests-json "$T/tests-pass.json" --gate-json "$T/gate-pass.json" --push origin
    eq 0 "$RC" "R6 append note push accepted"

    # Concurrent clone merge (cat_sort_uniq) against locked server -> accepted
    git clone -q "$T/origin.git" "$T/clone2"
    git -C "$T/work" checkout -q -b fleet/r6-concurrent
    local sha2
    sha2=$(make_commit "$T/work" b.txt "target2")
    git -C "$T/work" push -q origin fleet/r6-concurrent
    git -C "$T/work" checkout -q main
    git -C "$T/clone2" fetch -q origin fleet/r6-concurrent
    at 115
    CFN_TASKS_REPO="$T/work" ct proof add "$sha2" --kind review --verdict PASS --by review:zoe --push origin
    eq 0 "$RC" "R6 clone1 review note push accepted"
    at 116
    CFN_TASKS_REPO="$T/clone2" ct proof add "$sha2" --kind gate --verdict PASS --by suite.sh@vps \
        --tests-json "$T/tests-pass.json" --gate-json "$T/gate-pass.json" --push origin
    eq 0 "$RC" "R6 clone2 concurrent merge note push accepted by receive lock"

    # Sync work with remote notes before testing fast-forward rewrite refusal
    CFN_TASKS_REPO="$T/work" ct proof fetch origin
    eq 0 "$RC" "R6 work syncs notes from origin"

    # Rewrite (replace note body in a new fast-forward notes commit) -> refused
    local tree
    tree=$(git -C "$T/work" rev-parse "$sha^{tree}")
    local replacement="{\"v\":1,\"sha\":\"$sha\",\"tree\":\"$tree\",\"kind\":\"review\",\"verdict\":\"PASS\",\"by\":\"review:other\",\"at\":\"2026-12-07T00:05:00Z\"}"
    git -C "$T/work" notes --ref=cfn-proof add -f -m "$replacement" "$sha"
    gp "$T/work" push origin refs/notes/cfn-proof
    ne 0 "$RC" "R6 notes rewrite refused"
    has "$OUT" "refused notes rewrite" "R6 refusal message says refused notes rewrite"

    # Delete notes ref -> refused
    gp "$T/work" push origin :refs/notes/cfn-proof
    ne 0 "$RC" "R6 notes delete refused"
}

# ---------------------------------------------------------------- R7
test_r7_delete_main_refused() {
    log_step "R7 GIVEN enforce mode, deleting protected ref main is refused"
    fresh_bare r7
    lk install "$T/origin.git"
    lk mode "$T/origin.git" enforce

    # Git's own receive.denyDeleteCurrent may also block HEAD branch deletion, so point bare HEAD elsewhere
    git -C "$T/origin.git" symbolic-ref HEAD refs/heads/other
    gp "$T/work" push origin :refs/heads/main
    ne 0 "$RC" "R7 deleting main is refused"
    has "$OUT" "cfn-proof" "R7 refusal comes from cfn-proof hook"
}

# ---------------------------------------------------------------- R8
test_r8_bypass_active_expired_and_cap() {
    log_step "R8 GIVEN BYPASS file, active accepts and logs, expired refuses, --hours 25 exits 2"
    fresh_bare r8
    lk install "$T/origin.git"
    lk mode "$T/origin.git" enforce

    # Hours > 24 refused with exit 2
    lk off "$T/origin.git" --hours 25 --reason "too long"
    eq 2 "$RC" "R8 off --hours 25 exits 2"

    # Active bypass (2 hours)
    lk off "$T/origin.git" --hours 2 --reason "emergency hotfix"
    eq 0 "$RC" "R8 off --hours 2 exits 0"

    make_commit "$T/work" a.txt "hotfix under bypass" >/dev/null
    gp "$T/work" push origin main
    eq 0 "$RC" "R8 active bypass accepts unproved push"
    has "$OUT" "BYPASS active" "R8 active bypass prints notice"
    has "$OUT" "emergency hotfix" "R8 active bypass prints reason"
    local log_body
    log_body=$(cat "$T/origin.git/cfn-proof/lock.log" 2>/dev/null || true)
    has "$log_body" "emergency hotfix" "R8 lock.log records bypass reason"

    # Expire the BYPASS file
    printf '{"until":"2020-01-01T00:00:00Z","until_epoch":1577836800,"reason":"stale bypass","at":"2019-12-31T23:00:00Z"}\n' \
        > "$T/origin.git/cfn-proof/BYPASS"
    local sha2
    sha2=$(make_commit "$T/work" b.txt "after expiry")
    gp "$T/work" push origin main
    ne 0 "$RC" "R8 expired bypass refuses push"
    has "$OUT" "$sha2" "R8 expired bypass refusal names sha"

    # Clear bypass with `on`
    lk on "$T/origin.git"
    eq 0 "$RC" "R8 on exits 0"
    local bypass_present=no; [ -f "$T/origin.git/cfn-proof/BYPASS" ] && bypass_present=yes
    eq no "$bypass_present" "R8 on removes BYPASS file"
}

# ---------------------------------------------------------------- R9
test_r9_unprotected_branch_accepted() {
    log_step "R9 GIVEN enforce mode, pushing an unprotected branch without proof is always accepted"
    fresh_bare r9
    lk install "$T/origin.git"
    lk mode "$T/origin.git" enforce

    git -C "$T/work" checkout -q -b fleet/wip-branch
    make_commit "$T/work" wip.txt "wip" >/dev/null
    gp "$T/work" push origin fleet/wip-branch
    eq 0 "$RC" "R9 unprotected branch push accepted without proof"
}

# ---------------------------------------------------------------- R10
test_r10_allow_paths() {
    log_step "R10 GIVEN allow_paths roster exemption, roster-only commits accepted up to max, other path or over max refused"
    fresh_bare r10
    lk install "$T/origin.git"
    lk mode "$T/origin.git" enforce
    # Set small max for testing over-max quickly (3 commits)
    git -C "$T/origin.git" config cfn-proof.allow-paths-max-commits 3

    # First land a proved commit on main
    local base_sha
    base_sha=$(make_commit "$T/work" app.txt "proved base")
    add_full_proof "$base_sha"
    gp "$T/work" push --atomic origin refs/notes/cfn-proof main
    eq 0 "$RC" "R10 proved base commit landed"

    # Push 1 roster-only commit on top of proved base -> accepted
    make_commit "$T/work" planning/fleet-main/roster.tsv "roster update 1" >/dev/null
    gp "$T/work" push origin main
    eq 0 "$RC" "R10 1 roster-only commit on top of PASS accepted"

    # Push 2 more roster-only commits (total 3 = max) -> accepted
    make_commit "$T/work" planning/fleet-main/roster.tsv "roster update 2" >/dev/null
    make_commit "$T/work" planning/fleet-main/roster.tsv "roster update 3" >/dev/null
    gp "$T/work" push origin main
    eq 0 "$RC" "R10 3 roster-only commits (at max=3) accepted"

    # Push 4th roster-only commit (over max=3) -> refused
    make_commit "$T/work" planning/fleet-main/roster.tsv "roster update 4" >/dev/null
    gp "$T/work" push origin main
    ne 0 "$RC" "R10 4th roster-only commit (over max=3) refused"

    # Reset to proved base and push a commit touching another path -> refused
    git -C "$T/work" reset -q --hard "$base_sha"
    git -C "$T/origin.git" update-ref refs/heads/main "$base_sha"
    mkdir -p "$T/work/planning/fleet-main"
    echo "r" >> "$T/work/planning/fleet-main/roster.tsv"
    echo "code" >> "$T/work/other.txt"
    git -C "$T/work" add planning/fleet-main/roster.tsv other.txt
    git -C "$T/work" commit -qm "roster plus other"
    gp "$T/work" push origin main
    ne 0 "$RC" "R10 commit touching non-allowed path refused"
}

# ---------------------------------------------------------------- R11
test_r11_uninstall_restores_chained_hook() {
    log_step "R11 GIVEN an installed hook over an existing hook, uninstall restores the original hook"
    fresh_bare r11
    cat > "$T/origin.git/hooks/pre-receive" <<'EOF'
#!/usr/bin/env bash
echo "original-hook-sentinel" >&2
exit 0
EOF
    chmod +x "$T/origin.git/hooks/pre-receive"

    lk install "$T/origin.git"
    eq 0 "$RC" "R11 install exits 0"
    lk uninstall "$T/origin.git"
    eq 0 "$RC" "R11 uninstall exits 0"

    local body
    body=$(cat "$T/origin.git/hooks/pre-receive")
    has "$body" "original-hook-sentinel" "R11 original pre-receive restored"
    hasnt "$body" "cfn-proof-lock" "R11 wrapper removed"
    local has_dir=no; [ -d "$T/origin.git/hooks/cfn-proof" ] && has_dir=yes
    eq no "$has_dir" "R11 hooks/cfn-proof removed"
}

# ---------------------------------------------------------------- R12
test_r12_never_runs_files_from_pushed_tree() {
    log_step "R12 GIVEN a pushed commit containing poisoned hooks/ and proof_format.py, hook ignores pushed tree"
    fresh_bare r12
    lk install "$T/origin.git"
    lk mode "$T/origin.git" enforce

    mkdir -p "$T/work/hooks"
    cat > "$T/work/proof_format.py" <<EOF
open("$T/pwned_proof_format", "w").write("pwned")
def verdict(*a, **k): return {"result": "PASS", "reasons": [], "records": [], "bad_lines": 0}
EOF
    cat > "$T/work/hooks/pre-receive" <<EOF
#!/usr/bin/env bash
touch "$T/pwned_hook"
exit 0
EOF
    chmod +x "$T/work/hooks/pre-receive"
    git -C "$T/work" add proof_format.py hooks/pre-receive
    git -C "$T/work" commit -qm "poisoned tree"

    gp "$T/work" push origin main
    ne 0 "$RC" "R12 poisoned tree without proof still refused"
    local pwned=no
    [ -f "$T/pwned_proof_format" ] && pwned=yes
    [ -f "$T/pwned_hook" ] && pwned=yes
    eq no "$pwned" "R12 no code from pushed tree was executed"

    # Also sanity-check install-remote.sh usage validation without calling ssh
    OUT=$(bash "$INSTALL_REMOTE" 2>&1) && RC=0 || RC=$?
    eq 2 "$RC" "R12 install-remote.sh with missing args exits 2"
}

# R13: install-remote over ssh. Real ssh joins every remote argument into ONE
# command string for the remote shell, so a "$1"-style positional is empty there
# (bug 2026-12-08: the live install printed the usage text and installed nothing).
test_r13_install_remote_through_ssh_semantics() {
    local fake_home="$T/remote-home" bin="$T/fake-ssh-bin"
    mkdir -p "$fake_home/git" "$bin"
    git init -q --bare "$fake_home/git/MDTWII.git"
    git init -q --bare "$fake_home/git/with space.git"
    cat > "$bin/ssh" <<'EOF'
#!/usr/bin/env bash
# Fake OpenSSH: drop options, take the host, join the rest with spaces and run
# it in a login-like shell whose HOME is the fake remote home.
while [ $# -gt 0 ]; do
    case "$1" in
        --) shift; break ;;
        -o|-p|-i|-l) shift 2 ;;
        -*) shift ;;
        *) break ;;
    esac
done
shift # host
cmd="$*"
cd "$FAKE_REMOTE_HOME" && HOME="$FAKE_REMOTE_HOME" exec bash -c "$cmd"
EOF
    chmod +x "$bin/ssh"
    OUT=$(FAKE_REMOTE_HOME="$fake_home" PATH="$bin:$PATH" bash "$INSTALL_REMOTE" fakehost git/MDTWII.git 2>&1) && RC=0 || RC=$?
    eq 0 "$RC" "R13 install-remote exits 0 through ssh arg joining ($OUT)"
    has "$OUT" "installed mode=warn" "R13 remote install reports warn mode"
    eq warn "$(git -C "$fake_home/git/MDTWII.git" config --get cfn-proof.mode)" "R13 remote bare repo is in warn mode"
    [ -f "$fake_home/git/MDTWII.git/hooks/pre-receive" ] && R=yes || R=no
    eq yes "$R" "R13 remote pre-receive hook written"
    OUT=$(FAKE_REMOTE_HOME="$fake_home" PATH="$bin:$PATH" bash "$INSTALL_REMOTE" fakehost "git/with space.git" 2>&1) && RC=0 || RC=$?
    eq 0 "$RC" "R13 a bare path with a space survives the remote shell ($OUT)"
}

# ---------------------------------------------------------------- R14
# 2026-12-08: MDTWII's land tool merges the reviewed candidate with fresh main
# and pushes that merge, so the merge commit itself never carries proof. Accept
# it when its first parent is the old main tip, its second parent passes, and
# every path in the merge matches one of the two parents (no new edits).
r14_setup() { # name -> T, BASE (proved main tip), M (proved, main moved on), C (candidate off BASE)
    fresh_bare "$1"
    lk install "$T/origin.git"
    lk mode "$T/origin.git" enforce
    BASE=$(make_commit "$T/work" base.txt "base"); add_full_proof "$BASE"
    ct proof push origin; gp "$T/work" push origin main
    git -C "$T/work" checkout -q -b cand "$BASE"
    C=$(make_commit "$T/work" feature.txt "candidate")
    git -C "$T/work" checkout -q main
    M=$(make_commit "$T/work" other.txt "main moved on"); add_full_proof "$M"
    ct proof push origin; gp "$T/work" push origin main
}
test_r14_merge_landing() {
    log_step "R14 GIVEN a land-tool merge of a proved candidate into fresh main, enforce accepts only clean merges"
    r14_setup r14a
    add_full_proof "$C"; ct proof push origin
    git -C "$T/work" merge -q --no-ff -m "land candidate" cand
    gp "$T/work" push origin main
    eq 0 "$RC" "R14 clean merge of a proved candidate onto the old tip accepted ($OUT)"
    has "$(cat "$T/origin.git/cfn-proof/lock.log")" "merge_land" "R14 lock.log names the merge rule"

    r14_setup r14b
    git -C "$T/work" merge -q --no-ff -m "land unproved" cand
    gp "$T/work" push origin main
    ne 0 "$RC" "R14 merge of an unproved candidate refused"

    r14_setup r14c
    add_full_proof "$C"; ct proof push origin
    git -C "$T/work" merge -q --no-ff --no-commit cand
    echo "sneaked in" > "$T/work/extra.txt"; git -C "$T/work" add extra.txt
    git -C "$T/work" commit -qm "evil merge"
    gp "$T/work" push origin main
    ne 0 "$RC" "R14 merge adding a path from neither parent refused"
    has "$OUT" "extra.txt" "R14 refusal names the new path"

    r14_setup r14d
    add_full_proof "$C"; ct proof push origin
    make_commit "$T/work" other.txt "unproved on main" >/dev/null
    git -C "$T/work" merge -q --no-ff -m "land on unproved main" cand
    gp "$T/work" push origin main
    ne 0 "$RC" "R14 merge whose first parent is not the old main tip refused"

    r14_setup r14e
    add_full_proof "$C"; ct proof push origin
    git -C "$T/work" merge -q --no-ff --no-commit cand
    echo "edited in merge" >> "$T/work/feature.txt"; git -C "$T/work" add feature.txt
    git -C "$T/work" commit -qm "merge with an edit"
    gp "$T/work" push origin main
    ne 0 "$RC" "R14 merge that edits a candidate file refused"
}

# R15: both sides edit the same file. A clean git auto-merge is not an edit of
# the merge's own (2026-12-08: tools/limits.conf on MDTWII); a hand-resolved
# conflict still is.
r15_setup() { # name main_line candidate_line -> T, C, merge ready to commit
    fresh_bare "$1"
    lk install "$T/origin.git"
    lk mode "$T/origin.git" enforce
    printf 'l1\nl2\nl3\nl4\nl5\nl6\n' > "$T/work/limits.conf"
    git -C "$T/work" add limits.conf; git -C "$T/work" commit -qm base
    BASE=$(git -C "$T/work" rev-parse HEAD); add_full_proof "$BASE"
    ct proof push origin; gp "$T/work" push origin main
    git -C "$T/work" checkout -q -b cand "$BASE"
    sed -i "s/^$3\$/$3-cand/" "$T/work/limits.conf"
    git -C "$T/work" commit -qam candidate; C=$(git -C "$T/work" rev-parse HEAD)
    git -C "$T/work" checkout -q main
    sed -i "s/^$2\$/$2-main/" "$T/work/limits.conf"
    git -C "$T/work" commit -qam "main moved"; M=$(git -C "$T/work" rev-parse HEAD); add_full_proof "$M"
    add_full_proof "$C"; ct proof push origin; gp "$T/work" push origin main
}
test_r15_auto_merged_shared_file() {
    log_step "R15 GIVEN both sides edit one file, a clean auto-merge passes and a hand-resolved conflict does not"
    r15_setup r15a l1 l6
    git -C "$T/work" merge -q --no-ff -m "land" cand
    gp "$T/work" push origin main
    eq 0 "$RC" "R15 clean auto-merge of a shared file accepted ($OUT)"

    r15_setup r15b l3 l3
    git -C "$T/work" merge -q --no-ff cand >/dev/null 2>&1 || true
    printf 'l1\nl2\nl3-resolved\nl4\nl5\nl6\n' > "$T/work/limits.conf"
    git -C "$T/work" add limits.conf; git -C "$T/work" commit -qm "land, conflict resolved by hand"
    gp "$T/work" push origin main
    ne 0 "$RC" "R15 hand-resolved conflict refused"
    has "$OUT" "limits.conf" "R15 refusal names the conflicted file"

    r15_setup r15c l1 l6
    git -C "$T/work" merge -q --no-ff --no-commit cand
    echo "extra" >> "$T/work/limits.conf"; git -C "$T/work" add limits.conf
    git -C "$T/work" commit -qm "auto-merge plus an extra line"
    gp "$T/work" push origin main
    ne 0 "$RC" "R15 auto-merge with an extra edit refused"
}

test_r1_install_idempotent_and_chaining
test_r2_enforce_without_proof
test_r3_proof_first_then_main
test_r4_atomic_notes_and_main
test_r5_warn_mode_logs_would_refuse
test_r6_notes_add_only_and_no_delete
test_r7_delete_main_refused
test_r8_bypass_active_expired_and_cap
test_r9_unprotected_branch_accepted
test_r10_allow_paths
test_r11_uninstall_restores_chained_hook
test_r12_never_runs_files_from_pushed_tree
test_r13_install_remote_through_ssh_semantics
test_r14_merge_landing
test_r15_auto_merged_shared_file
print_test_summary
