#!/usr/bin/env bash
# rtk-rewrite.sh (PreToolUse Bash): with rtk absent from PATH the hook exits 0 with no
# output (command unchanged); with rtk present it delegates and emits the rewrite.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="$HERE/.claude/hooks/rtk-rewrite.sh"
. "$HERE/.claude/cfn-scripts/lib/safe-rm.sh"
WORK="$(mktemp -d /tmp/rtk-rewrite-test.XXXXXX)" || exit 1
trap 'cfn_safe_rm_tmp "$WORK"' EXIT
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  ok: $1"; }
no(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
JQ="$(command -v jq)" || { echo "FATAL: jq missing"; exit 1; }
BASH_BIN="$(command -v bash)"
PAYLOAD='{"tool_name":"Bash","tool_input":{"command":"git status"}}'

# PATH with jq and coreutils but no rtk
mkdir -p "$WORK/norts"
for t in jq cat grep cut head tr sed; do
  p="$(command -v "$t")" && ln -s "$p" "$WORK/norts/$t"
done
OUT=$(printf '%s' "$PAYLOAD" | env PATH="$WORK/norts" "$BASH_BIN" "$HOOK" 2>&1); RC=$?
{ [ "$RC" = 0 ] && [ -z "$OUT" ]; } && ok "no rtk on PATH: exit 0, no output" || no "no-rtk (rc=$RC out=$OUT)"

# control: a stub rtk that rewrites must produce a rewrite, proving the check above can fail
mkdir -p "$WORK/withrtk"
cp "$WORK"/norts/* "$WORK/withrtk/"
printf '%s\n' "#!$BASH_BIN" \
  'case "$1" in' \
  '  --version) echo "rtk 0.30.0" ;;' \
  '  rewrite) printf "rtk %s" "$2"; exit 0 ;;' \
  'esac' > "$WORK/withrtk/rtk"
chmod +x "$WORK/withrtk/rtk"
OUT=$(printf '%s' "$PAYLOAD" | env PATH="$WORK/withrtk" "$BASH_BIN" "$HOOK" 2>&1); RC=$?
CMD=$(printf '%s' "$OUT" | "$JQ" -r '.hookSpecificOutput.updatedInput.command // empty' 2>/dev/null)
{ [ "$RC" = 0 ] && [ "$CMD" = "rtk git status" ]; } && ok "control: rtk present rewrites the command" || no "control (rc=$RC out=$OUT)"

# jq absent: still silent exit 0
mkdir -p "$WORK/nojq"
OUT=$(printf '%s' "$PAYLOAD" | env PATH="$WORK/nojq" "$BASH_BIN" "$HOOK" 2>&1); RC=$?
{ [ "$RC" = 0 ] && [ -z "$OUT" ]; } && ok "no jq: exit 0, no output" || no "no-jq (rc=$RC out=$OUT)"

echo "----"; echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
