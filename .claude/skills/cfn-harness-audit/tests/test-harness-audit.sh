#!/usr/bin/env bash
# tests/test-harness-audit.sh: cfn-harness-audit (audit.py, drift.sh) on fixtures + a fake HOME.
set -uo pipefail
SKILL="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
AUDIT="$SKILL/audit.py"; DRIFT="$SKILL/drift.sh"; WEEKLY="$SKILL/weekly.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/harness-audit.XXXXXX") || exit 1
trap 'rm -rf -- "$TMP"' EXIT
PASS=0 FAIL=0
pass() { PASS=$((PASS + 1)); echo "  ok   $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; [ -n "${2:-}" ] && echo "       $2"; }
check_eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected [$3] got [$2]"; fi; }
check_has() { case "$2" in *"$3"*) pass "$1" ;; *) fail "$1" "missing [$3] in [$2]" ;; esac; }

echo "== audit.py"
R="$TMP/projects"; P="$R/-home-x-projects-fake"; mkdir -p "$P/s1/subagents" "$R/-home-x-projects-empty"
cat > "$P/s1.jsonl" <<'EOF'
{"type":"attachment","attachment":{"type":"hook_success","hookName":"SessionStart:startup","content":"HELLO-INJECTION-0123456789012345678901234567890123456789ABCDEFGHIJ"}}
{"type":"assistant","message":{"usage":{"input_tokens":10,"cache_creation_input_tokens":1000,"cache_read_input_tokens":500},"content":[{"type":"tool_use","name":"Skill","input":{"skill":"cfn-wiki"}},{"type":"tool_use","name":"Agent","input":{"subagent_type":"tester","model":"sonnet","prompt":"x"}},{"type":"tool_use","name":"Bash","input":{"command":"bash $HOME/.claude/skills/cfn-mailbox/mailbox.sh send"}},{"type":"tool_use","name":"REPL","input":{"code":"await tools.Skill({skill: 'cfn-tasks'}); tools.Agent({subagent_type:'explorer', model: 'opus'})"}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","is_error":true,"content":"ENOENT: no such file /tmp/abc123456/x"}]}}
{"type":"user","message":{"content":[{"type":"tool_result","content":"PreToolUse:Bash hook blocked by cfn-careful-guard.sh: nope"}]}}
EOF
echo '{"type":"assistant","message":{"usage":{"input_tokens":1,"cache_creation_input_tokens":3000,"cache_read_input_tokens":0},"content":[]}}' > "$P/s1/subagents/a1.jsonl"
out=$(CFN_AUDIT_ROOT="$R" python3 -I "$AUDIT" --since 2000-01-01 --group-env FORCE_GROUP --json 2>&1); rc=$?
check_eq "audit exit 0 on fixture" "$rc" "0"
chk() { jq -r "$1" <<<"$out" 2>/dev/null; }
check_eq "main first-turn context median" "$(chk '.projects[0].first_ctx.main.median')" "1510"
check_eq "sub first-turn context median" "$(chk '.projects[0].first_ctx.sub.median')" "3001"
check_eq "top hook injection by chars" "$(chk '.projects[0].hook_injections[0].hook')" "SessionStart:startup"
check_eq "Skill tool use counted" "$(chk '.projects[0].skills["cfn-wiki"]')" "1"
check_eq "REPL Skill call counted" "$(chk '.projects[0].skills["cfn-tasks"]')" "1"
check_eq "path call counted" "$(chk '.projects[0].path_skills["cfn-mailbox"]')" "1"
check_eq "agent spawn counted" "$(chk '.projects[0].agents.tester')" "1"
check_eq "REPL agent spawn counted" "$(chk '.projects[0].agents.explorer')" "1"
check_eq "model mix" "$(chk '.projects[0].agent_models | to_entries | map(.key) | sort | join(",")')" "opus,sonnet"
check_has "tool errors normalised" "$(chk '.projects[0].tool_errors[0].error')" "ENOENT"
check_eq "guard hit named" "$(chk '.projects[0].guard_hits["cfn-careful-guard.sh"]')" "1"
txt=$(CFN_AUDIT_ROOT="$R" python3 -I "$AUDIT" --since 2000-01-01 2>&1)
check_has "text report names the project" "$txt" "fake"
FORCE_GROUP=grp CFN_AUDIT_ROOT="$R" python3 -I "$AUDIT" --since 2000-01-01 --group-env FORCE_GROUP --json 2>&1 | jq -e '.projects|length==1 and .[0].project=="grp"' >/dev/null
check_eq "--group-env folds every project into one group" "$?" "0"
CFN_AUDIT_ROOT="$R" python3 -I "$AUDIT" --since 2999-01-01 >/dev/null 2>&1
check_eq "zero rows exits 2" "$?" "2"
CFN_AUDIT_ROOT="$TMP/nope" python3 -I "$AUDIT" --since 2000-01-01 >/dev/null 2>&1
check_eq "missing root exits 2" "$?" "2"

echo "== drift.sh"
H="$TMP/home"; REPO="$TMP/repo"; ORIGIN="$TMP/origin.git"; BIN="$TMP/bin"; mkdir -p "$H/.claude" "$BIN"
git init -q --bare "$ORIGIN"; git init -q "$REPO"
( cd "$REPO" && git config user.email t@t && git config user.name t && echo a > CLAUDE.md && mkdir -p hooks && printf '#!/usr/bin/env bash\nexit 0\n' > hooks/ok.sh \
  && printf '#!/usr/bin/env bash\n# cfn-selftest: not-a-hook retired\nexit 0\n' > hooks/dead.sh && printf '#!/usr/bin/env bash\nexit 0\n' > hooks/rtk-rewrite.sh \
  && git add -A && git commit -qm init && git branch -M main && git remote add origin "$ORIGIN" && git push -q origin main ) >/dev/null 2>&1
ln -s "$REPO/CLAUDE.md" "$H/.claude/CLAUDE.md"
mkdir -p "$H/.claude/hooks"; cp "$REPO"/hooks/*.sh "$H/.claude/hooks/"
settings() { jq -n --argjson cmds "$1" '{hooks:{PreToolUse:[{hooks:($cmds|map({type:"command",command:.}))}]}}' > "$H/.claude/settings.json"; }
drift() { HOME="$H" PATH="$BIN:$PATH" bash "$DRIFT" --repo "$REPO" 2>&1; }
settings '["bash $HOME/.claude/hooks/ok.sh"]'
out=$(drift); rc=$?
check_eq "clean host exits 0" "$rc" "0"
check_has "clean prints empty missing" "$out" "missing=[]"
check_has "clean prints empty unexpected" "$out" "unexpected=[]"
settings '["bash $HOME/.claude/hooks/ok.sh","bash $HOME/.claude/hooks/gone.sh","$HOME/.claude/hooks/dead.sh --x"]'
out=$(drift); rc=$?
check_eq "missing hook exits 1" "$rc" "1"
check_has "names the missing hook file" "$out" "hook-missing:$H/.claude/hooks/gone.sh"
check_has "names the retired hook" "$out" "hook-retired:$H/.claude/hooks/dead.sh"
settings '["bash $HOME/.claude/hooks/rtk-rewrite.sh"]'
PATH_NO_RTK=$(CFN_DRIFT_RTK_BIN=rtk-absent-xyz drift); check_has "rtk wired but not on PATH" "$PATH_NO_RTK" "rtk-not-on-path"
printf '#!/bin/sh\n' > "$BIN/rtk"; chmod +x "$BIN/rtk"
out=$(drift); check_has "rtk on PATH clears it" "$out" "missing=[]"
settings '["bash $HOME/.claude/hooks/ok.sh","bash $HOME/.claude/hooks/ok.sh"]'
check_has "duplicate wiring is unexpected" "$(drift)" "unexpected=[hook-duplicate:$H/.claude/hooks/ok.sh]"
settings '["bash $HOME/.claude/hooks/ok.sh"]'
( cd "$REPO" && echo b >> CLAUDE.md && git commit -qam two && git push -q origin main && git reset -q --hard HEAD~1 ) >/dev/null 2>&1
out=$(drift); check_has "checkout behind origin/main" "$out" "checkout-behind-origin:1"
( cd "$REPO" && git pull -q --ff-only origin main ) >/dev/null 2>&1
rm "$H/.claude/CLAUDE.md"; cp "$REPO/CLAUDE.md" "$H/.claude/CLAUDE.md"
check_has "CLAUDE.md as a plain file" "$(drift)" "claude-md-not-symlink"
ln -sf "$REPO/CLAUDE.md" "$H/.claude/CLAUDE.md" 2>/dev/null; rm -f "$H/.claude/CLAUDE.md"; ln -s "$REPO/CLAUDE.md" "$H/.claude/CLAUDE.md"
echo '{broken' > "$H/.claude/settings.json"
drift >/dev/null; check_eq "unreadable settings exits 2" "$?" "2"
rm "$H/.claude/settings.json"
drift >/dev/null; check_eq "absent settings exits 2" "$?" "2"

echo "== weekly.sh mails the report"
cat > "$BIN/mailbox.sh" <<EOF
#!/usr/bin/env bash
printf 'MAIL' >> "$TMP/mail.log"; for a in "\$@"; do printf ' [%s]' "\${a:0:40}" >> "$TMP/mail.log"; done; echo >> "$TMP/mail.log"
EOF
chmod +x "$BIN/mailbox.sh"
settings '["bash $HOME/.claude/hooks/ok.sh"]'
HOME="$H" CFN_AUDIT_ROOT="$R" CFN_AUDIT_MAILBOX="$BIN/mailbox.sh" CFN_AUDIT_TO=michael/s/test-master CFN_AUDIT_REPO="$REPO" bash "$WEEKLY" >/dev/null 2>&1
check_has "weekly sends to the master" "$(cat "$TMP/mail.log" 2>/dev/null)" "[michael/s/test-master]"

echo
echo "cfn-harness-audit: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
