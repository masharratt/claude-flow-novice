#!/usr/bin/env bash
# Tests for .claude/cfn-scripts/repo-backup/gg-repo-backup.sh against a local repo and a local
# rclone remote (no network, no Google Drive).
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
# shellcheck source=tests/test-utils.sh
source tests/test-utils.sh
SCRIPT="$PWD/.claude/cfn-scripts/repo-backup/gg-repo-backup.sh"
command -v rclone >/dev/null || { echo "FAIL: rclone not installed"; exit 1; }

source .claude/cfn-scripts/lib/safe-rm.sh || exit 1  # cfn_safe_rm_tmp
T="$(mktemp -d)" || exit 1; trap 'cfn_safe_rm_tmp "$T"' EXIT
git init -q --bare "$T/origin.git"
git clone -q "$T/origin.git" "$T/work" 2>/dev/null
( cd "$T/work" && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m one \
  && git push -q origin HEAD:main && git branch lane-a && git push -q origin lane-a ) 2>/dev/null
mkdir -p "$T/drive"
printf '[t]\ntype = local\n' > "$T/rclone.conf"
run() { env RCLONE_CONFIG="$T/rclone.conf" REPO_URL="$T/origin.git" REPO_NAME=demo \
  MIRROR_DIR="$T/mirror.git" REMOTE="t:$T/drive" BACKUP_LOG="$T/log" "$@" bash "$SCRIPT"; }

# first run clones, bundles every branch, uploads one dated file
run BACKUP_DAY=2026-12-01 && rc=0 || rc=$?
assert_equals "0" "$rc" "first run exits 0"
assert_equals "yes" "$([ -f "$T/drive/demo-2026-12-01.bundle" ] && echo yes || echo no)" "bundle uploaded with the date in its name"
heads="$(git bundle list-heads "$T/drive/demo-2026-12-01.bundle" | awk '{print $2}' | sort | tr '\n' ' ')"
assert_contains "$heads" "refs/heads/lane-a" "bundle holds the lane branch"
assert_contains "$heads" "refs/heads/main" "bundle holds main"
assert_contains "$(cat "$T/log")" "ok refs=" "success logged"

# the bundle restores to a working repo
git clone -q "$T/drive/demo-2026-12-01.bundle" "$T/restored" 2>/dev/null
assert_equals "one" "$(git -C "$T/restored" log -1 --format=%s origin/main 2>/dev/null)" "restore from the bundle has main's commit"

# second run fetches new work and prunes uploads older than the retention
( cd "$T/work" && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m two && git push -q origin HEAD:main ) 2>/dev/null
touch -d '40 days ago' "$T/drive/demo-2026-12-01.bundle"
: > "$T/drive/other-2026-01-01.bundle"; touch -d '40 days ago' "$T/drive/other-2026-01-01.bundle"
run BACKUP_DAY=2026-12-02 && rc=0 || rc=$?
assert_equals "0" "$rc" "second run exits 0"
assert_equals "two" "$(git -C "$T/mirror.git" log -1 --format=%s main)" "mirror picked up the new commit"
assert_equals "no" "$([ -f "$T/drive/demo-2026-12-01.bundle" ] && echo yes || echo no)" "40-day-old upload pruned"
assert_equals "yes" "$([ -f "$T/drive/other-2026-01-01.bundle" ] && echo yes || echo no)" "other repos' files never pruned"

# an unreachable repo fails loudly
env RCLONE_CONFIG="$T/rclone.conf" REPO_URL="$T/missing.git" REPO_NAME=bad MIRROR_DIR="$T/bad.git" \
  REMOTE="t:$T/drive" BACKUP_LOG="$T/log" bash "$SCRIPT" 2>/dev/null && rc=0 || rc=$?
assert_equals "1" "$rc" "missing repo exits 1"
assert_contains "$(cat "$T/log")" "FAIL step=clone" "failure names the step"

print_test_summary
