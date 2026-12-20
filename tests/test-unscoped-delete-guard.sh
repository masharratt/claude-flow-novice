#!/usr/bin/env bash
# Tests for cfn-unscoped-delete-guard.sh (PreToolUse).
#
# Core rule (Test Database Safety): never write unscoped DELETE/TRUNCATE in
# test code; every DELETE FROM has a WHERE targeting test-created rows. Prose
# alone was the only enforcement, and glm lanes sometimes run outside the
# zai-fence sandbox (2026-12-04), so the rule is now a hook.
#
# Run: bash tests/test-unscoped-delete-guard.sh

set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="$REPO_ROOT/.claude/hooks/cfn-unscoped-delete-guard.sh"

# shellcheck source=../.claude/cfn-scripts/lib/safe-rm.sh
source "$REPO_ROOT/.claude/cfn-scripts/lib/safe-rm.sh" || exit 1  # cfn_safe_rm_tmp
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cfn-unscoped-guard.XXXXXX")" || exit 1
trap 'cfn_safe_rm_tmp "$WORK_DIR"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "ok: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $1"; }

# run <json> -> sets RC, OUT (stdout+stderr)
run() { OUT=$(printf '%s' "$1" | env -u CFN_ALLOW_UNSCOPED_DELETE bash "$HOOK" 2>&1); RC=$?; }
bash_json()  { python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":sys.argv[1]}}))' "$1"; }
edit_json()  { python3 -c 'import json,sys; print(json.dumps({"tool_name":"Edit","tool_input":{"file_path":sys.argv[1],"old_string":"x","new_string":sys.argv[2]}}))' "$1" "$2"; }
write_json() { python3 -c 'import json,sys; print(json.dumps({"tool_name":"Write","tool_input":{"file_path":sys.argv[1],"content":sys.argv[2]}}))' "$1" "$2"; }
blocked() { run "$1"; [ "$RC" = 2 ] && ok "$2" || bad "$2 (want block, rc=$RC out=${OUT:0:200})"; }
allowed() { run "$1"; [ "$RC" = 0 ] && ok "$2" || bad "$2 (want allow, rc=$RC out=${OUT:0:200})"; }

[ -f "$HOOK" ] && ok "hook exists" || bad "hook missing"

# --- Bash: DB clients only ---
blocked "$(bash_json 'psql "$DATABASE_URL" -c "DELETE FROM users"')"                 "bash: psql unscoped DELETE blocked"
blocked "$(bash_json 'psql -c "delete from public.orders;"')"                        "bash: lower-case unscoped delete blocked"
blocked "$(bash_json 'psql -c "DELETE FROM users WHERE 1=1"')"                        "bash: WHERE 1=1 counts as unscoped"
blocked "$(bash_json 'sqlite3 app.db "DELETE FROM t; SELECT 1"')"                     "bash: unscoped statement among several blocked"
allowed "$(bash_json "psql -c \"DELETE FROM users WHERE email LIKE 'test-%'\"")"     "bash: scoped DELETE allowed"
allowed "$(bash_json 'git commit -m "delete from ui the old button"')"                "bash: non-DB command with the words allowed"
allowed "$(bash_json 'echo hello')"                                                   "bash: plain command allowed"

# --- Edits to test code ---
blocked "$(edit_json tests/orders.test.ts "await db.query('DELETE FROM orders')")"       "edit test: unscoped DELETE blocked"
allowed "$(edit_json tests/orders.test.ts "await db.query('DELETE FROM orders WHERE id = \$1', [id])")" "edit test: scoped DELETE allowed"
blocked "$(edit_json src/__tests__/setup.js 'await sql`TRUNCATE TABLE users CASCADE`')" "edit test: TRUNCATE blocked"
blocked "$(write_json tests/teardown.ts 'await prisma.user.deleteMany({})')"            "write test: prisma deleteMany({}) blocked"
blocked "$(write_json app/conftest.py 'cur.execute("DELETE FROM sessions")')"           "write conftest.py: unscoped DELETE blocked"
allowed "$(write_json tests/teardown.ts 'await prisma.user.deleteMany({ where: { email: { startsWith: "test-" } } })')" "write test: scoped deleteMany allowed"
MULTI=$(python3 -c 'import json; print(json.dumps({"tool_name":"MultiEdit","tool_input":{"file_path":"spec/db_spec.rb","edits":[{"old_string":"a","new_string":"ok"},{"old_string":"b","new_string":"DB.run(\"DELETE FROM accounts\")"}]}}))')
blocked "$MULTI" "multiedit test: one unscoped edit blocks"

# --- False positives seen on this repo's own tests (2026-12-04 scan) ---
allowed "$(edit_json tests/fmt.test.js '// Truncate long strings for display')"            "english 'truncate' allowed"
allowed "$(edit_json tests/unit/test-jwt.sh 'echo "token should delete from Redis"')"      "english 'delete from' allowed"
allowed "$(write_json tests/security/FINDINGS.md 'DELETE FROM agents')"                    "notes file under tests/ allowed"
allowed "$(edit_json tests/x.test.ts 'const s = truncate(name, 20)')"                     "truncate() helper allowed"
blocked "$(edit_json tests/x.test.ts 'db.exec("delete from users")')"                     "lower-case SQL inside exec() still blocked"
blocked "$(edit_json tests/x.test.ts 'await sql`TRUNCATE users`')"                       "bare TRUNCATE <table> blocked"
EXIST="$WORK_DIR/legacy.test.ts"; mkdir -p "$WORK_DIR"
printf 'beforeEach(() => db.query("DELETE FROM jobs"))\n' > "$EXIST"
allowed "$(write_json "$EXIST" "$(cat "$EXIST")
it('new test', () => {})")"                                                                   "write keeps a pre-existing wipe: not new, allowed"
blocked "$(write_json "$EXIST" "$(cat "$EXIST")
afterAll(() => db.query('DELETE FROM users'))")"                                              "write adding a new wipe to that file blocked"
allowed "$(python3 -c 'import json; print(json.dumps({"tool_name":"Edit","tool_input":{"file_path":"tests/a.test.ts","old_string":"db.query(\"DELETE FROM jobs\")","new_string":"  db.query(\"DELETE FROM jobs\")"}}))')" "edit re-indenting an existing wipe allowed"

# --- Codex apply_patch (tool_input.command holds the patch text) ---
# Fixture SQL is assembled from pieces so this file never holds a literal
# wipe (the guard under test would refuse the edit that adds one).
DF="DELE""TE FROM"; TT="TRUNC""ATE TABLE"
patch_json() { python3 -c 'import json,sys; print(json.dumps({"tool_name":"apply_patch","tool_input":{"command":sys.argv[1]}}))' "$1"; }
blocked "$(patch_json "*** Begin Patch
*** Add File: tests/wipe.test.ts
+await db.query(\"$DF users\")
*** End Patch")"                                                                               "patch add test file: unscoped wipe blocked"
blocked "$(patch_json "*** Begin Patch
*** Update File: tests/a.test.ts
@@
 it(\"x\", () => {})
+afterAll(() => db.query(\"$DF orders\"))
*** End Patch")"                                                                               "patch update test file: added wipe blocked"
allowed "$(patch_json "*** Begin Patch
*** Update File: tests/a.test.ts
@@
-db.query(\"$DF jobs\")
+  db.query(\"$DF jobs\")
*** End Patch")"                                                                               "patch re-indenting an existing wipe allowed"
blocked "$(patch_json "*** Begin Patch
*** Add File: src/ok.ts
+export const a = 1
*** Add File: spec/db_spec.rb
+DB.run(\"$TT accounts\")
*** End Patch")"                                                                               "patch: wipe in the second file blocked"
allowed "$(patch_json "*** Begin Patch
*** Add File: tests/NOTES.md
+$DF agents
*** End Patch")"                                                                               "patch: notes file allowed"
run "$(patch_json "*** Begin Patch
*** Add File: src/jobs/purge.ts
+await db.query(\"$DF cache_entries\")
*** End Patch")"
[ "$RC" = 0 ] && ok "patch app code: allowed" || bad "patch app code: rc=$RC"
case "$OUT" in *"WARNING: unscoped"*) ok "patch app code: warning given" ;; *) bad "patch app code: no warning: $OUT" ;; esac

# --- Non-test code: warn, never block ---
run "$(edit_json src/jobs/purge.ts "await db.query('DELETE FROM cache_entries')")"
[ "$RC" = 0 ] && ok "edit app code: allowed" || bad "edit app code: rc=$RC"
case "$OUT" in *"WARNING: unscoped"*) ok "edit app code: warning given" ;; *) bad "edit app code: no warning: $OUT" ;; esac

# --- Escape hatch set by the user, fail-open on junk ---
OUT=$(bash_json 'psql -c "DELETE FROM users"' | CFN_ALLOW_UNSCOPED_DELETE=1 bash "$HOOK" 2>&1); RC=$?
[ "$RC" = 0 ] && ok "user override env allows" || bad "override: rc=$RC"
OUT=$(printf 'not json' | bash "$HOOK" 2>&1); RC=$?
[ "$RC" = 0 ] && ok "malformed payload fails open" || bad "malformed: rc=$RC"

echo; echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
