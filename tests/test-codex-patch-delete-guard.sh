#!/usr/bin/env bash
# Tests for cfn-codex-patch-delete-guard.sh (Codex PreToolUse, apply_patch).
#
# Codex can delete files with apply_patch ("*** Delete File: x"), which skips
# cfn-careful-guard.sh (it only sees shell rm). Same rule as that guard: a file
# git can bring back may go; anything else is blocked with a pointer to rm,
# which the careful guard turns into a move to the trash.
#
# Run: bash tests/test-codex-patch-delete-guard.sh

set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="$REPO_ROOT/.claude/hooks/cfn-codex-patch-delete-guard.sh"

# shellcheck source=../.claude/cfn-scripts/lib/safe-rm.sh
source "$REPO_ROOT/.claude/cfn-scripts/lib/safe-rm.sh" || exit 1  # cfn_safe_rm_tmp
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cfn-patch-delete.XXXXXX")" || exit 1
trap 'cfn_safe_rm_tmp "$WORK_DIR"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "ok: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $1"; }

# One small repo shared by every case: clean.txt and sub/deep.txt tracked,
# dirty.txt tracked then changed, loose.txt never added.
G="$WORK_DIR/repo"
mkdir -p "$G/sub" || exit 1
git -C "$G" init -q && git -C "$G" config user.email t@example.com && git -C "$G" config user.name t
printf 'a\n' > "$G/clean.txt"; printf 'a\n' > "$G/dirty.txt"; printf 'a\n' > "$G/sub/deep.txt"
git -C "$G" add clean.txt dirty.txt sub/deep.txt && git -C "$G" commit -qm init
printf 'changed\n' > "$G/dirty.txt"
printf 'new\n' > "$G/loose.txt"
printf 'x\n' > "$WORK_DIR/outside.txt"

# patch_json <cwd> <patch> ; run <json> -> RC, OUT
patch_json() { python3 -c 'import json,sys; print(json.dumps({"tool_name":"apply_patch","cwd":sys.argv[1],"tool_input":{"command":sys.argv[2]}}))' "$1" "$2"; }
del() { printf '*** Begin Patch\n*** Delete File: %s\n*** End Patch' "$1"; }
run() { OUT=$(printf '%s' "$1" | bash "$HOOK" 2>&1); RC=$?; }
blocked() { run "$1"; [ "$RC" = 2 ] && ok "$2" || bad "$2 (want block, rc=$RC out=${OUT:0:200})"; }
allowed() { run "$1"; [ "$RC" = 0 ] && ok "$2" || bad "$2 (want allow, rc=$RC out=${OUT:0:200})"; }

[ -f "$HOOK" ] && ok "hook exists" || bad "hook missing"

allowed "$(patch_json "$G" "$(del clean.txt)")"             "delete of a clean tracked file allowed (git can restore it)"
allowed "$(patch_json "$G" "$(del sub/deep.txt)")"          "delete of a clean tracked file in a subfolder allowed"
blocked "$(patch_json "$G" "$(del loose.txt)")"             "delete of an untracked file blocked"
case "$OUT" in *"rm "*) case "$OUT" in *trash*) ok "block message points at rm and the trash" ;; *) bad "no trash hint: $OUT" ;; esac ;; *) bad "no rm hint: $OUT" ;; esac
blocked "$(patch_json "$G" "$(del dirty.txt)")"             "delete of a tracked file with unsaved changes blocked"
blocked "$(patch_json "$WORK_DIR" "$(del repo/loose.txt)")" "relative path resolved from the payload cwd"
blocked "$(patch_json "$G" "$(del "$G/loose.txt")")"        "absolute path checked too"
allowed "$(patch_json "$G" "$(del gone.txt)")"              "delete of a file that does not exist allowed (nothing to lose)"
blocked "$(patch_json "$G" "$(printf '*** Begin Patch\n*** Delete File: clean.txt\n*** Delete File: loose.txt\n*** End Patch')")" "one unsafe delete among several blocks the patch"
allowed "$(patch_json "$G" "$(printf '*** Begin Patch\n*** Add File: x.txt\n+hi\n*** End Patch')")" "patch without deletes allowed"
blocked "$(patch_json "$WORK_DIR" "$(del outside.txt)")"    "delete outside any repo blocked"

run '{"tool_name":"Bash","tool_input":{"command":"*** Delete File: loose.txt"}}'
[ "$RC" = 0 ] && ok "other tools ignored" || bad "other tools: rc=$RC"
OUT=$(printf 'not json' | bash "$HOOK" 2>&1); RC=$?
[ "$RC" = 0 ] && ok "malformed payload fails open" || bad "malformed: rc=$RC"

echo; echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
