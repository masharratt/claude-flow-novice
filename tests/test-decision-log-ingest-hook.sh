#!/usr/bin/env bash
# tests/test-decision-log-ingest-hook.sh
# Request (mdtwii tools desk, 2026-12-22): every session start re-read all transcripts (6.6 GB).
# The SessionStart sweep must skip unchanged files, run at most once per 10 minutes, and still
# re-check everything once a day so a failed ingest is retried.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="$ROOT/.claude/hooks/cfn-decision-log-ingest.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

for c in jq sqlite3 flock setsid; do
    command -v "$c" >/dev/null 2>&1 || { echo "SKIP: $c not installed (the hook exits early without it)"; exit 0; }
done

# shellcheck source=../.claude/cfn-scripts/lib/safe-rm.sh
source "$ROOT/.claude/cfn-scripts/lib/safe-rm.sh"
T=$(mktemp -d) || exit 1
REAL_HOME=$HOME
# HOME goes back first: the safe-rm guard refuses to delete a parent of the current HOME.
trap 'HOME=$REAL_HOME; cfn_safe_rm_tmp "$T"' EXIT
export HOME="$T/home"
DB="$HOME/.claude/decision-log"
SKILL="$HOME/.claude/skills/decision-log"
PROJ="$HOME/.claude/projects/-home-x-projects-demo"
mkdir -p "$DB" "$SKILL" "$PROJ"
export CALLS="$T/calls"
: > "$CALLS"
sqlite3 "$DB/decisions.db" 'CREATE TABLE messages(x);'
printf '%s\n' '#!/usr/bin/env bash' 'echo "$(basename "$1") $2" >> "$CALLS"' > "$SKILL/ingest.sh"
printf '%s\n' '#!/usr/bin/env bash' 'sqlite3 "$HOME/.claude/decision-log/decisions.db" "CREATE TABLE messages(x);"' > "$SKILL/init.sh"
echo a > "$PROJ/a.jsonl"; echo b > "$PROJ/b.jsonl"

# run_hook: start the hook and wait until its detached sweep has let go of the lock.
run_hook() {
    : > "$CALLS"
    bash "$HOOK"
    sleep 0.3
    flock -w 10 "$DB/ingest.lock" true || bad "sweep did not finish in 10 s"
}
expect_calls() {
    local got; got=$(sort "$CALLS" | tr '\n' ',')
    if [ "$got" = "$2" ]; then ok "$1"; else bad "$1: want='$2' got='$got'"; fi
}
age() { touch -d "$1" "$DB/sweep.stamp"; }

run_hook; expect_calls "first sweep reads every file" "a.jsonl demo,b.jsonl demo,"
echo more >> "$PROJ/a.jsonl"
run_hook; expect_calls "second start within 10 minutes does nothing" ""
touch -d '3 hours ago' "$PROJ/b.jsonl"; age '11 minutes ago'
run_hook; expect_calls "after 10 minutes only the changed file is read" "a.jsonl demo,"
touch -d '3 hours ago' "$PROJ/a.jsonl"; age '11 minutes ago'
run_hook; expect_calls "nothing changed: no file is read" ""
age '11 minutes ago'; touch -d '25 hours ago' "$DB/sweep.full"
run_hook; expect_calls "once a day every file is checked again" "a.jsonl demo,b.jsonl demo,"
rm -f "$DB/decisions.db"
run_hook; expect_calls "a new database gets a full sweep at once" "a.jsonl demo,b.jsonl demo,"

echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
