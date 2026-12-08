#!/usr/bin/env bash
# tests/test-cfn-folders.sh
# Acceptance tests for cfn-folders (folder owner labels and safe cleaner).
# Isolation: all folders, state, config, kinds, careful audit and trash live
# inside a single mktemp directory under /tmp, cleaned up via cfn_safe_rm_tmp.
set -euo pipefail

PROJECT_ROOT=$(git rev-parse --show-toplevel)
# shellcheck source=/dev/null
source "$PROJECT_ROOT/tests/test-utils.sh"

CLI="$PROJECT_ROOT/.claude/skills/cfn-folders/cli/cfn-folders"
BASE_TMP=$(mktemp -d "${TMPDIR:-/tmp}/cfn-folders-test-XXXXXX") || exit 1
BG_PIDS=()
cleanup() {
    local p
    for p in "${BG_PIDS[@]+"${BG_PIDS[@]}"}"; do
        kill "$p" >/dev/null 2>&1 || true
        wait "$p" >/dev/null 2>&1 || true
    done
    cfn_safe_rm_tmp "$BASE_TMP" >/dev/null 2>&1 || true
}
trap cleanup EXIT

T0=1765130400  # 2025-12-07T18:00:00Z
HOUR=3600
DAY=86400

# Non-fatal assertion wrappers so every assertion runs in one pass.
eq()    { assert_equals "$1" "$2" "$3" || true; }
has()   { assert_contains "$1" "$2" "$3" || true; }
hasnt() { assert_not_contains "$1" "$2" "$3" || true; }

cf() { OUT=$("$CLI" "$@" 2>&1) && RC=0 || RC=$?; }
at() { export CFN_FOLDERS_NOW=$((T0 + $1)); }

fresh_env() {
    local name="$1"
    T="$BASE_TMP/$name"
    mkdir -p "$T/state" "$T/kinds.d" "$T/root" "$T/trash"
    export CFN_FOLDERS_STATE="$T/state"
    export CFN_FOLDERS_CONFIG="$T/folders.json"
    export CFN_FOLDERS_KINDS_DIR="$T/kinds.d"
    export CFN_FOLDERS_HOST="testhost"
    export CFN_FOLDERS_NOW="$T0"
    export CFN_CAREFUL_AUDIT_FILE="$T/careful-audit.jsonl"
    export CFN_TRASH_ROOT="$T/trash"
    unset CFN_CAREFUL_TEMP_ROOTS CFN_CAREFUL_ZONES_FILE CFN_CAREFUL_SCRATCH_ROOTS CFN_FOLDERS_TEST_HOOK_PRE_DELETE || true
    write_config "dry" "2025-12-21" "$T/root"
}

write_config() {
    local mode="$1" dry_until="$2" root="$3"
    python3 - "$CFN_FOLDERS_CONFIG" "$mode" "$dry_until" "$root" <<'PY'
import json, sys
cfg = {
    "mode": sys.argv[2],
    "dry_until": sys.argv[3],
    "scan_roots": [sys.argv[4]],
    "scan_depth": 3,
    "trash_verdict": "skip",
}
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(cfg, fh, indent=2)
PY
}

json_field() {
    python3 - "$1" "$2" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as fh:
    data = json.load(fh)
val = data
for part in sys.argv[2].split("."):
    if isinstance(val, list):
        val = val[int(part)]
    else:
        val = val.get(part) if isinstance(val, dict) else None
print("" if val is None else val)
PY
}

clean_log_has() {
    local log="$CFN_FOLDERS_STATE/clean.jsonl"
    local path_sub="$1" decision="$2" reason_sub="$3"
    python3 - "$log" "$path_sub" "$decision" "$reason_sub" <<'PY'
import json, sys
log, psub, dec, rsub = sys.argv[1:5]
try:
    with open(log, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            row = json.loads(line)
            if psub in row.get("path", "") and row.get("decision") == dec and rsub in row.get("reason", ""):
                print("MATCH")
                sys.exit(0)
except FileNotFoundError:
    pass
print("NO-MATCH")
PY
}

# 1. create writes a valid record and an index line. Exit 0.
test_01_create_record_and_index() {
    log_step "T01 create writes valid record (schema, owner, class, expires) and index line"
    fresh_env t01
    local dir="$T/root/build-a"
    cf create "$dir" --owner "mdtwii:lane-1" --class build --note "warm target" --actor "lane-1"
    eq 0 "$RC" "T01 create exits 0"
    eq "$dir" "$OUT" "T01 create prints path"
    eq "yes" "$([ -f "$dir/.cfn-folder.json" ] && echo yes || echo no)" "T01 record file created"
    eq "cfn-folder/1" "$(json_field "$dir/.cfn-folder.json" schema)" "T01 schema is cfn-folder/1"
    eq "mdtwii:lane-1" "$(json_field "$dir/.cfn-folder.json" owner)" "T01 owner matches"
    eq "build" "$(json_field "$dir/.cfn-folder.json" class)" "T01 class is build"
    eq "testhost" "$(json_field "$dir/.cfn-folder.json" host)" "T01 host is testhost"
    eq "2025-12-07T18:00:00Z" "$(json_field "$dir/.cfn-folder.json" created)" "T01 created timestamp"
    eq "2025-12-14T18:00:00Z" "$(json_field "$dir/.cfn-folder.json" expires)" "T01 expires = created + 7d"
    eq "warm target" "$(json_field "$dir/.cfn-folder.json" note)" "T01 note stored"
    eq "lane-1" "$(json_field "$dir/.cfn-folder.json" creator.actor)" "T01 actor stored"
    local idx
    idx=$(cat "$CFN_FOLDERS_STATE/index.jsonl" 2>/dev/null || true)
    has "$idx" "$(readlink -f "$dir")" "T01 index.jsonl contains path"
    has "$idx" '"op": "create"' "T01 index.jsonl records op create"
}

# 2. --kind takes class and ttl from the kind. Unknown kind gives exit 2.
test_02_kind_and_unknown_kind() {
    log_step "T02 --kind derives class and ttl; unknown kind exits 2"
    fresh_env t02
    local dir="$T/root/tmp-a"
    cf create "$dir" --owner "cfn:bot" --kind tmp-build
    eq 0 "$RC" "T02 create --kind tmp-build exits 0"
    eq "build" "$(json_field "$dir/.cfn-folder.json" class)" "T02 class from kind"
    eq "tmp-build" "$(json_field "$dir/.cfn-folder.json" kind)" "T02 kind recorded"
    eq "2025-12-10T18:00:00Z" "$(json_field "$dir/.cfn-folder.json" expires)" "T02 expires = created + 3d"

    cf create "$T/root/bad-kind" --owner "cfn:bot" --kind no-such-kind
    eq 2 "$RC" "T02 unknown kind exits 2"
}

# 3. create on existing non-empty folder gives exit 3. label --adopt gives 0.
test_03_existing_nonempty_and_adopt() {
    log_step "T03 create on existing non-empty folder exits 3; label --adopt exits 0"
    fresh_env t03
    local dir="$T/root/existing"
    mkdir -p "$dir"
    echo "hello" > "$dir/data.txt"

    cf create "$dir" --owner "cfn:bot" --class scratch
    eq 3 "$RC" "T03 create on non-empty folder exits 3"

    cf label "$dir" --owner "cfn:bot" --class scratch
    eq 3 "$RC" "T03 label without --adopt on non-empty folder exits 3"

    cf label "$dir" --owner "cfn:bot" --class scratch --adopt
    eq 0 "$RC" "T03 label --adopt exits 0"
    eq "cfn:bot" "$(json_field "$dir/.cfn-folder.json" owner)" "T03 adopted record has owner"
}

# 4. label by a different owner gives 3. --force-owner gives 0 and adds history entry.
test_04_force_owner_history() {
    log_step "T04 label by different owner exits 3; --force-owner exits 0 and adds history"
    fresh_env t04
    local dir="$T/root/owned"
    cf create "$dir" --owner "owner-a" --class scratch
    eq 0 "$RC" "T04 initial create exits 0"

    cf label "$dir" --owner "owner-b" --class scratch
    eq 3 "$RC" "T04 different owner without --force-owner exits 3"
    eq "owner-a" "$(json_field "$dir/.cfn-folder.json" owner)" "T04 owner unchanged on refusal"

    cf label "$dir" --owner "owner-b" --class scratch --force-owner --actor "admin"
    eq 0 "$RC" "T04 --force-owner exits 0"
    eq "owner-b" "$(json_field "$dir/.cfn-folder.json" owner)" "T04 owner updated"
    local hist
    hist=$(cat "$dir/.cfn-folder.json")
    has "$hist" "force-owner" "T04 history records force-owner"
    has "$hist" "admin" "T04 history records actor"
}

# 5. permanent with --ttl gives 2. extend or release on permanent gives 3.
test_05_permanent_rules() {
    log_step "T05 permanent rejects --ttl (exit 2) and extend/release (exit 3)"
    fresh_env t05
    local dir="$T/root/perm-a"
    cf create "$dir" --owner "cfn:keep" --class permanent --ttl 5d
    eq 2 "$RC" "T05 permanent with --ttl exits 2"

    cf create "$dir" --owner "cfn:keep" --class permanent
    eq 0 "$RC" "T05 permanent create exits 0"
    eq "" "$(json_field "$dir/.cfn-folder.json" expires)" "T05 permanent expires is null"

    cf extend "$dir" --ttl 5d
    eq 3 "$RC" "T05 extend on permanent exits 3"

    cf release "$dir"
    eq 3 "$RC" "T05 release on permanent exits 3"
}

# 6. show on unlabeled folder gives 4. On broken JSON gives 5.
test_06_show_missing_and_bad() {
    log_step "T06 show unlabeled gives 4; broken JSON gives 5; valid gives 0"
    fresh_env t06
    local dir="$T/root/unlab"
    mkdir -p "$dir"
    cf show "$dir"
    eq 4 "$RC" "T06 show unlabeled exits 4"

    printf '{broken json' > "$dir/.cfn-folder.json"
    cf show "$dir"
    eq 5 "$RC" "T06 show broken JSON exits 5"

    local good="$T/root/good"
    cf create "$good" --owner "cfn:ok" --class trial
    cf show "$good" --json
    eq 0 "$RC" "T06 show valid --json exits 0"
    has "$OUT" '"owner": "cfn:ok"' "T06 show --json prints owner"
}

# 7. Dry clean on expired scratch logs would-delete, folder still exists, exit 0.
test_07_dry_clean_would_delete() {
    log_step "T07 dry clean on expired scratch logs would-delete and keeps folder"
    fresh_env t07
    local dir="$T/root/scratch-exp"
    cf create "$dir" --owner "cfn:bot" --class scratch
    echo "payload" > "$dir/file.bin"
    at $((3 * DAY))
    cf clean
    eq 0 "$RC" "T07 dry clean exits 0"
    eq "yes" "$([ -d "$dir" ] && echo yes || echo no)" "T07 folder still exists after dry clean"
    eq "MATCH" "$(clean_log_has "scratch-exp" "would-delete" "")" "T07 clean.jsonl has would-delete"
    has "$OUT" "CLEAN mode=dry" "T07 summary shows mode=dry"
    eq "yes" "$([ -f "$CFN_FOLDERS_STATE/heartbeat" ] && echo yes || echo no)" "T07 heartbeat written"
}

# 8. clean --act with config mode live deletes expired scratch, exit 0, clean.jsonl has delete.
test_08_live_clean_deletes() {
    log_step "T08 clean --act in live mode deletes expired scratch folder"
    fresh_env t08
    write_config "live" "2025-12-21" "$T/root"
    local dir="$T/root/scratch-live"
    cf create "$dir" --owner "cfn:bot" --class scratch
    echo "payload" > "$dir/file.bin"
    at $((3 * DAY))
    cf clean --act
    eq 0 "$RC" "T08 live clean --act exits 0"
    eq "no" "$([ -e "$dir" ] && echo yes || echo no)" "T08 expired folder deleted"
    eq "MATCH" "$(clean_log_has "scratch-live" "delete" "")" "T08 clean.jsonl has delete"
    has "$OUT" "delete=1" "T08 summary shows delete=1"
    local idx
    idx=$(cat "$CFN_FOLDERS_STATE/index.jsonl" 2>/dev/null || true)
    hasnt "$idx" "scratch-live" "T08 deleted path pruned from index.jsonl"
}

# 9. --act with config mode dry deletes nothing and prints MODE dry.
test_09_act_in_dry_config() {
    log_step "T09 clean --act while config mode is dry deletes nothing and prints MODE dry"
    fresh_env t09
    write_config "dry" "2025-12-21" "$T/root"
    local dir="$T/root/scratch-dry"
    cf create "$dir" --owner "cfn:bot" --class scratch
    at $((3 * DAY))
    cf clean --act
    eq 0 "$RC" "T09 clean --act in dry config exits 0"
    eq "yes" "$([ -d "$dir" ] && echo yes || echo no)" "T09 folder survives"
    has "$OUT" "MODE dry" "T09 prints MODE dry"
    eq "MATCH" "$(clean_log_has "scratch-dry" "would-delete" "")" "T09 clean.jsonl logs would-delete"
}

# 10. Not-yet-expired build folder is kept: not-expired.
test_10_not_expired_kept() {
    log_step "T10 not-yet-expired build folder is kept with reason not-expired"
    fresh_env t10
    write_config "live" "2025-12-21" "$T/root"
    local dir="$T/root/build-fresh"
    cf create "$dir" --owner "cfn:bot" --class build
    at $((2 * DAY))
    cf clean --act
    eq 0 "$RC" "T10 clean exits 0"
    eq "yes" "$([ -d "$dir" ] && echo yes || echo no)" "T10 build folder survives"
    eq "MATCH" "$(clean_log_has "build-fresh" "keep" "not-expired")" "T10 reason is not-expired"
}

# 11. Expired folder with no label is kept: unlabeled. Listed by unlabeled.
test_11_unlabeled_kept_and_listed() {
    log_step "T11 unlabeled folder is kept (unlabeled) and reported by unlabeled verb"
    fresh_env t11
    write_config "live" "2025-12-21" "$T/root"
    local dir="$T/root/orphan-old"
    mkdir -p "$dir"
    echo "data" > "$dir/x.txt"
    touch -d "2025-11-01T00:00:00Z" "$dir"
    at $((30 * DAY))
    cf clean --act
    eq 0 "$RC" "T11 clean exits 0"
    eq "yes" "$([ -d "$dir" ] && echo yes || echo no)" "T11 unlabeled folder survives"
    eq "MATCH" "$(clean_log_has "orphan-old" "keep" "unlabeled")" "T11 clean.jsonl records keep unlabeled"

    cf unlabeled
    eq 0 "$RC" "T11 unlabeled verb exits 0"
    has "$OUT" "orphan-old" "T11 unlabeled lists orphan-old"
}

# 12. Permanent folder is kept, and expired scratch containing permanent child is kept: holds-permanent.
test_12_permanent_and_holds_permanent() {
    log_step "T12 permanent kept and expired scratch holding permanent child kept (holds-permanent)"
    fresh_env t12
    write_config "live" "2025-12-21" "$T/root"
    local perm="$T/root/perm-only"
    local parent="$T/root/parent-scratch"
    local child="$parent/nested/perm-child"
    cf create "$perm" --owner "cfn:keep" --class permanent
    cf create "$parent" --owner "cfn:bot" --class scratch
    cf create "$child" --owner "cfn:keep" --class permanent
    at $((5 * DAY))
    cf clean --act
    eq 0 "$RC" "T12 clean exits 0"
    eq "yes" "$([ -d "$perm" ] && echo yes || echo no)" "T12 permanent folder survives"
    eq "yes" "$([ -d "$parent" ] && echo yes || echo no)" "T12 parent scratch survives"
    eq "yes" "$([ -d "$child" ] && echo yes || echo no)" "T12 permanent child survives"
    eq "MATCH" "$(clean_log_has "perm-only" "keep" "permanent")" "T12 perm-only kept as permanent"
    eq "MATCH" "$(clean_log_has "parent-scratch" "keep" "holds-permanent")" "T12 parent-scratch kept as holds-permanent"
}

# 13. A label copied into another folder is kept: moved.
test_13_moved_label_kept() {
    log_step "T13 label copied into another folder is kept with reason moved"
    fresh_env t13
    write_config "live" "2025-12-21" "$T/root"
    local orig="$T/orig-outside"
    local copy="$T/root/copied-folder"
    cf create "$orig" --owner "cfn:bot" --class scratch
    mkdir -p "$copy"
    cp "$orig/.cfn-folder.json" "$copy/.cfn-folder.json"
    at $((5 * DAY))
    cf clean --act --root "$T/root"
    eq 0 "$RC" "T13 clean exits 0"
    eq "yes" "$([ -d "$copy" ] && echo yes || echo no)" "T13 copied folder survives"
    eq "MATCH" "$(clean_log_has "copied-folder" "keep" "moved")" "T13 clean.jsonl records moved"
}

# 14. A record with host otherhost is kept: other-host.
test_14_other_host_kept() {
    log_step "T14 record with host otherhost is kept with reason other-host"
    fresh_env t14
    write_config "live" "2025-12-21" "$T/root"
    local dir="$T/root/remote-dir"
    CFN_FOLDERS_HOST=otherhost cf create "$dir" --owner "cfn:bot" --class scratch
    eq 0 "$RC" "T14 create on otherhost exits 0"
    at $((5 * DAY))
    cf clean --act
    eq 0 "$RC" "T14 clean exits 0"
    eq "yes" "$([ -d "$dir" ] && echo yes || echo no)" "T14 other-host folder survives"
    eq "MATCH" "$(clean_log_has "remote-dir" "keep" "other-host")" "T14 clean.jsonl records other-host"
}

# 15. A background sleep running with cwd inside the folder makes it kept: in-use.
test_15_in_use_kept() {
    log_step "T15 process with cwd inside folder causes keep in-use"
    fresh_env t15
    write_config "live" "2025-12-21" "$T/root"
    local dir="$T/root/busy-dir"
    cf create "$dir" --owner "cfn:bot" --class scratch
    local real_dir
    real_dir=$(readlink -f "$dir")
    ( cd "$dir" && exec sleep 30 ) &
    local pid=$!
    BG_PIDS+=("$pid")
    local tries=0
    while [ "$tries" -lt 40 ]; do
        if [ "$(readlink -f "/proc/$pid/cwd" 2>/dev/null || true)" = "$real_dir" ]; then
            break
        fi
        sleep 0.05
        tries=$((tries + 1))
    done
    at $((5 * DAY))
    cf clean --act
    kill "$pid" >/dev/null 2>&1 || true
    wait "$pid" >/dev/null 2>&1 || true
    eq 0 "$RC" "T15 clean exits 0"
    eq "yes" "$([ -d "$dir" ] && echo yes || echo no)" "T15 busy folder survives"
    eq "MATCH" "$(clean_log_has "busy-dir" "keep" "in-use")" "T15 clean.jsonl records in-use"
}

# 16. Careful check refuses (temp roots overridden): kept careful:..., nothing deleted.
test_16_careful_refuses() {
    log_step "T16 careful refusal keeps folder with careful:... and deletes nothing"
    fresh_env t16
    write_config "live" "2025-12-21" "$T/root"
    local dir="$T/root/protected-by-careful"
    cf create "$dir" --owner "cfn:bot" --class scratch
    echo "important" > "$dir/data.txt"
    mkdir -p "$T/other-tmp"
    cat > "$T/empty-zones.json" <<'JSON'
{"allow_zones":[],"trash_zones":[],"protected":[],"deny_exact":[]}
JSON
    at $((5 * DAY))
    CFN_CAREFUL_TEMP_ROOTS="$T/other-tmp" CFN_CAREFUL_ZONES_FILE="$T/empty-zones.json" CFN_CAREFUL_SCRATCH_ROOTS="" cf clean --act
    eq 0 "$RC" "T16 clean exits 0"
    eq "yes" "$([ -d "$dir" ] && echo yes || echo no)" "T16 folder survives careful refusal"
    eq "MATCH" "$(clean_log_has "protected-by-careful" "keep" "careful:")" "T16 clean.jsonl records careful:..."
}

# 17. An expired label in a folder containing .git/ is kept (careful or path-guard).
test_17_git_repo_kept() {
    log_step "T17 expired folder containing .git/ is kept by careful or path-guard"
    fresh_env t17
    write_config "live" "2025-12-21" "$T/root"
    local dir="$T/root/repo-dir"
    cf create "$dir" --owner "cfn:bot" --class scratch
    mkdir -p "$dir/.git"
    at $((5 * DAY))
    cf clean --act
    eq 0 "$RC" "T17 clean exits 0"
    eq "yes" "$([ -d "$dir" ] && echo yes || echo no)" "T17 git repo folder survives"
    local log_txt
    log_txt=$(cat "$CFN_FOLDERS_STATE/clean.jsonl" 2>/dev/null || true)
    if [[ "$log_txt" == *"path-guard:"* ]] || [[ "$log_txt" == *"careful:"* ]]; then
        eq "guarded" "guarded" "T17 reason is careful: or path-guard:"
    else
        eq "careful: or path-guard:" "$log_txt" "T17 reason is careful: or path-guard:"
    fi
}

# 18. A symlink to a labelled folder is kept: symlink, and the target survives.
test_18_symlink_kept() {
    log_step "T18 symlink to a labelled folder is kept (symlink) and target survives"
    fresh_env t18
    write_config "live" "2025-12-21" "$T/root"
    local target="$T/outside-target"
    local link="$T/root/link-dir"
    cf create "$target" --owner "cfn:bot" --class scratch
    echo "keepme" > "$target/f.txt"
    ln -s "$target" "$link"
    at $((5 * DAY))
    cf clean --act --root "$T/root"
    eq 0 "$RC" "T18 clean exits 0"
    eq "yes" "$([ -L "$link" ] && echo yes || echo no)" "T18 symlink survives"
    eq "yes" "$([ -d "$target" ] && echo yes || echo no)" "T18 target folder survives"
    eq "MATCH" "$(clean_log_has "link-dir" "keep" "symlink")" "T18 clean.jsonl records symlink"
}

# 19. A second clean while the lock is held gives exit 7.
test_19_lock_held_exit_7() {
    log_step "T19 second clean while lock is held exits 7"
    fresh_env t19
    local ready="$T/lock-ready"
    python3 - "$CFN_FOLDERS_STATE/clean.lock" "$ready" <<'PY' &
import fcntl, sys, time
with open(sys.argv[1], "a+") as fh:
    fcntl.flock(fh.fileno(), fcntl.LOCK_EX)
    with open(sys.argv[2], "w") as r:
        r.write("ready\n")
    time.sleep(15)
PY
    local holder=$!
    BG_PIDS+=("$holder")
    local tries=0
    while [ "$tries" -lt 40 ] && [ ! -f "$ready" ]; do
        sleep 0.05
        tries=$((tries + 1))
    done
    cf clean
    kill "$holder" >/dev/null 2>&1 || true
    wait "$holder" >/dev/null 2>&1 || true
    eq 7 "$RC" "T19 clean while locked exits 7"
}

# 20. dry_until in the past makes a dry run print WARN dry run ended.
test_20_dry_until_warning() {
    log_step "T20 dry_until in the past prints WARN dry run ended"
    fresh_env t20
    write_config "dry" "2025-12-01" "$T/root"
    at 0
    cf clean
    eq 0 "$RC" "T20 dry clean exits 0"
    has "$OUT" "WARN dry run ended 2025-12-01" "T20 prints WARN dry run ended"
}

# 21. Drop-in kinds file adds a kind. Kind with class: "forever" skipped with warning.
test_21_dropin_kinds_and_bad_class() {
    log_step "T21 drop-in kinds file adds kind; invalid class forever skipped with warning"
    fresh_env t21
    cat > "$CFN_FOLDERS_KINDS_DIR/10-custom.json" <<'JSON'
{
  "kinds": [
    {"kind": "custom-cache", "class": "build", "ttl": "5d", "about": "custom cache"},
    {"kind": "bad-kind", "class": "forever", "ttl": "99d", "about": "invalid class"}
  ]
}
JSON
    cf kinds
    eq 0 "$RC" "T21 kinds exits 0"
    has "$OUT" "custom-cache" "T21 custom-cache listed"
    has "$OUT" "WARN" "T21 warning printed for invalid class"
    hasnt "$OUT" "bad-kind	forever" "T21 bad-kind not registered"

    local dir="$T/root/c1"
    cf create "$dir" --owner "cfn:bot" --kind custom-cache
    eq 0 "$RC" "T21 create with drop-in kind exits 0"
    eq "2025-12-12T18:00:00Z" "$(json_field "$dir/.cfn-folder.json" expires)" "T21 drop-in ttl 5d applied"

    cf create "$T/root/c2" --owner "cfn:bot" --kind bad-kind
    eq 2 "$RC" "T21 skipped bad-kind rejected as unknown (exit 2)"
}

# 22. Label changed between check and delete (CFN_FOLDERS_TEST_HOOK_PRE_DELETE) is kept: changed.
test_22_pre_delete_race_changed() {
    log_step "T22 label changed between check and delete is kept with reason changed"
    fresh_env t22
    write_config "live" "2025-12-21" "$T/root"
    local dir="$T/root/race-dir"
    cf create "$dir" --owner "cfn:bot" --class scratch
    at $((5 * DAY))
    CFN_FOLDERS_TEST_HOOK_PRE_DELETE="\"$CLI\" extend \"$dir\" --ttl 3d --actor racer" cf clean --act
    eq 0 "$RC" "T22 clean exits 0"
    eq "yes" "$([ -d "$dir" ] && echo yes || echo no)" "T22 folder survives label change race"
    eq "MATCH" "$(clean_log_has "race-dir" "keep" "changed")" "T22 clean.jsonl records changed"
}

# Extra coverage: extend (never shortens), release, list filters, where, --limit
test_23_extend_release_list_where_limit() {
    log_step "T23 extend/release/list/where and clean --limit"
    fresh_env t23
    write_config "live" "2025-12-21" "$T/root"
    local d1="$T/root/item-1"
    local d2="$T/root/item-2"
    cf create "$d1" --owner "team:a" --class build
    cf create "$d2" --owner "team:b" --class scratch

    # extend cannot shorten
    cf extend "$d1" --ttl 1d
    eq 3 "$RC" "T23 extend refusing to shorten exits 3"

    # extend later works and adds history
    cf extend "$d1" --ttl 10d --actor "lead"
    eq 0 "$RC" "T23 extend later exits 0"
    eq "2025-12-17T18:00:00Z" "$(json_field "$d1/.cfn-folder.json" expires)" "T23 extended expires updated"

    # release sets expires to now
    at $((1 * HOUR))
    cf release "$d1" --actor "lead"
    eq 0 "$RC" "T23 release exits 0"
    eq "2025-12-07T19:00:00Z" "$(json_field "$d1/.cfn-folder.json" expires)" "T23 release sets expires to now"

    # list with filters
    cf list --expired --json
    eq 0 "$RC" "T23 list --expired exits 0"
    has "$OUT" "item-1" "T23 list --expired includes released item-1"
    hasnt "$OUT" "item-2" "T23 list --expired excludes unexpired item-2"

    cf list --owner "team:b" --class scratch
    eq 0 "$RC" "T23 list --owner --class exits 0"
    has "$OUT" "item-2" "T23 list filtered includes item-2"
    hasnt "$OUT" "item-1" "T23 list filtered excludes item-1"

    # where prints state, config, host
    cf where
    eq 0 "$RC" "T23 where exits 0"
    has "$OUT" "$CFN_FOLDERS_STATE" "T23 where prints state dir"
    has "$OUT" "$CFN_FOLDERS_CONFIG" "T23 where prints config path"
    has "$OUT" "testhost" "T23 where prints host"

    # clean --limit 1 deletes only 1 of 2 expired folders
    at $((5 * DAY))
    cf clean --act --limit 1
    eq 0 "$RC" "T23 clean --act --limit 1 exits 0"
    has "$OUT" "delete=1" "T23 limit 1 deletes exactly 1"
}

test_24_extra_edge_cases() {
    log_step "T24 empty dir create, name validation, history cap 20, duplicate/broken kinds, bad-label, min-age, exit 6, clean --json"
    fresh_env t24
    write_config "live" "2025-12-21" "$T/root"

    # create on existing empty unlabeled folder succeeds
    local empty="$T/root/empty-ok"
    mkdir -p "$empty"
    cf create "$empty" --owner "cfn:ok" --class scratch
    eq 0 "$RC" "T24 create on existing empty unlabeled dir exits 0"

    # invalid owner name with leading dash rejected (exit 2)
    cf create "$T/root/bad-owner" --owner "-bad" --class scratch
    eq 2 "$RC" "T24 leading dash owner exits 2"

    # history capped at 20 entries, oldest dropped first
    local i
    for i in $(seq 1 25); do
        at $((i * HOUR))
        cf extend "$empty" --ttl "$((3 + i))d" --actor "actor-$i"
    done
    local hinfo
    hinfo=$(python3 - "$empty/.cfn-folder.json" <<'PY'
import json, sys
h = json.load(open(sys.argv[1]))["history"]
print(f"{len(h)}:{h[0]['actor']}:{h[-1]['actor']}")
PY
)
    eq "20:actor-6:actor-25" "$hinfo" "T24 history capped at 20, oldest dropped"

    # duplicate kinds (first file wins + warning) and broken kinds file skipped with warning
    cat > "$CFN_FOLDERS_KINDS_DIR/01-first.json" <<'JSON'
{"kinds":[{"kind":"shared-kind","class":"build","ttl":"4d","about":"from first"}]}
JSON
    cat > "$CFN_FOLDERS_KINDS_DIR/02-second.json" <<'JSON'
{"kinds":[{"kind":"shared-kind","class":"scratch","ttl":"1d","about":"from second"}]}
JSON
    printf '{not valid json' > "$CFN_FOLDERS_KINDS_DIR/03-broken.json"
    cf kinds
    eq 0 "$RC" "T24 kinds with duplicate and broken file exits 0"
    has "$OUT" "from first" "T24 first kinds file wins"
    hasnt "$OUT" "from second" "T24 second duplicate kind ignored"
    has "$OUT" "WARN duplicate kind" "T24 duplicate kind warns"
    has "$OUT" "WARN skipping broken kinds file" "T24 broken kinds file warns"

    # bad-label kept during clean
    local bad="$T/root/corrupt-label"
    mkdir -p "$bad"
    printf '{bad' > "$bad/.cfn-folder.json"
    at $((40 * DAY))
    cf clean --act --root "$T/root"
    eq 0 "$RC" "T24 clean with bad-label exits 0"
    eq "yes" "$([ -d "$bad" ] && echo yes || echo no)" "T24 bad-label folder survives"
    eq "MATCH" "$(clean_log_has "corrupt-label" "keep" "bad-label")" "T24 clean.jsonl records bad-label"

    # unlabeled --min-age and --json
    local old_u="$T/root/unlab-old"
    local new_u="$T/root/unlab-new"
    mkdir -p "$old_u" "$new_u"
    touch -d "2025-11-01T00:00:00Z" "$old_u"
    touch -d "2026-01-16T00:00:00Z" "$new_u"
    OUT=$("$CLI" unlabeled --root "$T/root" --min-age 10d --json) && RC=0 || RC=$?
    eq 0 "$RC" "T24 unlabeled --min-age --json exits 0"
    has "$OUT" "unlab-old" "T24 unlabeled --min-age includes old folder"
    hasnt "$OUT" "unlab-new" "T24 unlabeled --min-age excludes young folder"

    # clean --json produces valid JSON on stdout
    local jout
    jout=$("$CLI" clean --json --root "$T/root" 2>/dev/null) && RC=0 || RC=$?
    eq 0 "$RC" "T24 clean --json exits 0"
    eq "ok" "$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print("ok" if "summary" in d and "decisions" in d else "bad")' "$jout")" "T24 clean --json stdout is valid JSON"

    # exit 6 when rm fails at delete time (skip if running as root)
    if [ "$(id -u)" -ne 0 ]; then
        local ro_parent="$T/ro-parent"
        local victim="$ro_parent/exp-dir"
        mkdir -p "$ro_parent"
        at 0
        cf create "$victim" --owner "cfn:bot" --class scratch
        echo "x" > "$victim/f.txt"
        at $((5 * DAY))
        CFN_FOLDERS_TEST_HOOK_PRE_DELETE="chmod 555 \"$ro_parent\" && chmod 555 \"$victim\"" cf clean --act --root "$ro_parent"
        chmod 755 "$ro_parent" "$victim" >/dev/null 2>&1 || true
        eq 6 "$RC" "T24 clean --act exits 6 when safe-bin/rm fails"
        eq "yes" "$([ -d "$victim" ] && echo yes || echo no)" "T24 folder still exists after failed rm"
    fi
}

test_01_create_record_and_index
test_02_kind_and_unknown_kind
test_03_existing_nonempty_and_adopt
test_04_force_owner_history
test_05_permanent_rules
test_06_show_missing_and_bad
test_07_dry_clean_would_delete
test_08_live_clean_deletes
test_09_act_in_dry_config
test_10_not_expired_kept
test_11_unlabeled_kept_and_listed
test_12_permanent_and_holds_permanent
test_13_moved_label_kept
test_14_other_host_kept
test_15_in_use_kept
test_16_careful_refuses
test_17_git_repo_kept
test_18_symlink_kept
test_19_lock_held_exit_7
test_20_dry_until_warning
test_21_dropin_kinds_and_bad_class
test_22_pre_delete_race_changed
test_23_extend_release_list_where_limit
test_24_extra_edge_cases

print_test_summary
