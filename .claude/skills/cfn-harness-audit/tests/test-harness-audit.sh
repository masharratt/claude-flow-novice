#!/usr/bin/env bash
# tests/test-harness-audit.sh: cfn-harness-audit (audit.py, drift.sh) on fixtures + a fake HOME.
set -uo pipefail
SKILL="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
AUDIT="$SKILL/audit.py"; DRIFT="$SKILL/drift.sh"; WEEKLY="$SKILL/weekly.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/harness-audit.XXXXXX") || exit 1
. "$SKILL/../../cfn-scripts/lib/safe-rm.sh"
trap 'cfn_safe_rm_tmp "$TMP"' EXIT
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
check_has "same command twice in one event+matcher is unexpected" "$(drift)" "unexpected=[hook-duplicate:PreToolUse:$H/.claude/hooks/ok.sh]"
jq -n '{hooks:{PreToolUse:[{matcher:"Bash",hooks:[{type:"command",command:"bash $HOME/.claude/hooks/ok.sh"}]},{matcher:"Edit",hooks:[{type:"command",command:"bash $HOME/.claude/hooks/ok.sh"}]}],PostToolUse:[{hooks:[{type:"command",command:"bash $HOME/.claude/hooks/ok.sh"}]}]}}' > "$H/.claude/settings.json"
check_has "same hook across events and matchers is not a duplicate" "$(drift)" "unexpected=[]"
jq -n '{hooks:{PreToolUse:[{matcher:"Bash",hooks:[{type:"command",command:"bash $HOME/.claude/hooks/ok.sh"},{type:"command",command:"bash $HOME/.claude/hooks/ok.sh"}]}]}}' > "$H/.claude/settings.json"
check_has "duplicate within a matcher names it" "$(drift)" "hook-duplicate:PreToolUse[Bash]:$H/.claude/hooks/ok.sh"
settings '["/usr/bin/env bash $HOME/.claude/hooks/gone.sh","/bin/bash -c \"$HOME/.claude/hooks/gone2.sh\"","bash $HOME/.claude/hooks/ok.sh"]'
out=$(drift)
check_has "env wrapper: the script path is checked" "$out" "hook-missing:$H/.claude/hooks/gone.sh"
check_has "bash wrapper: the script path is checked" "$out" "hook-missing:$H/.claude/hooks/gone2.sh"
check_has "wrapper itself is not reported" "$out" "missing=[hook-missing:$H/.claude/hooks/gone.sh,hook-missing:$H/.claude/hooks/gone2.sh]"
settings '["bash $HOME/.claude/hooks/rtk-rewrite.sh"]'
mkdir -p "$H/.local/bin" "$H/.cargo/bin"; printf '#!/bin/sh\n' > "$H/.local/bin/rtk-x"; chmod +x "$H/.local/bin/rtk-x"
check_has "rtk under ~/.local/bin counts" "$(CFN_DRIFT_RTK_BIN=rtk-x drift)" "missing=[]"
rm "$H/.local/bin/rtk-x"; printf '#!/bin/sh\n' > "$H/.cargo/bin/rtk-y"; chmod +x "$H/.cargo/bin/rtk-y"
check_has "rtk under ~/.cargo/bin counts" "$(CFN_DRIFT_RTK_BIN=rtk-y drift)" "missing=[]"
rm -f "$BIN/rtk"; settings '["bash $HOME/.claude/hooks/ok.sh"]'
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
settings '["bash $HOME/.claude/hooks/ok.sh"]'

echo "== drift.sh: repo resolution, fetch failure"
REAL_ROOT=$(cd -P "$SKILL/../../.." && pwd -P)
mkdir -p "$H/.claude/skills"; ln -s "$SKILL" "$H/.claude/skills/cfn-harness-audit"
check_eq "symlinked skill path resolves to the real repo root" "$(HOME="$H" bash "$H/.claude/skills/cfn-harness-audit/drift.sh" --print-repo 2>&1)" "$REAL_ROOT"
mkdir -p "$H/Projects"; ln -s "$REPO" "$H/Projects/claude-flow-novice-src"
check_eq "bash -s (no BASH_SOURCE): falls back to ~/Projects/claude-flow-novice-src" "$(HOME="$H" bash -s -- --print-repo < "$DRIFT" 2>&1)" "$H/Projects/claude-flow-novice-src"
out=$(HOME="$H" PATH="$BIN:$PATH" bash -s < "$DRIFT" 2>&1); check_has "bash -s run checks the fallback repo" "$out" "missing=[]"
unlink "$H/Projects/claude-flow-novice-src"; mkdir -p "$H/projects"; ln -s "$REPO" "$H/projects/claude-flow-novice"
check_eq "bash -s: second fallback ~/projects/claude-flow-novice" "$(HOME="$H" bash -s -- --print-repo < "$DRIFT" 2>&1)" "$H/projects/claude-flow-novice"
unlink "$H/projects/claude-flow-novice"
out=$(HOME="$H" bash -s -- --print-repo < "$DRIFT" 2>&1); rc=$?
check_has "bash -s with no repo anywhere says so, never /" "$out" "no-repo"
BAD="$TMP/badrepo"; git init -q "$BAD"; git -C "$BAD" remote add origin "$TMP/does-not-exist.git"
out=$(HOME="$H" PATH="$BIN:$PATH" bash "$DRIFT" --repo "$BAD" 2>&1); check_has "failing fetch is reported" "$out" "fetch-failed"

echo "== weekly.sh mails the report"
cat > "$BIN/mailbox.sh" <<EOF
#!/usr/bin/env bash
printf 'MAIL' >> "$TMP/mail.log"; for a in "\$@"; do printf ' [%s]' "\${a:0:40}" >> "$TMP/mail.log"; done; echo >> "$TMP/mail.log"
EOF
chmod +x "$BIN/mailbox.sh"
settings '["bash $HOME/.claude/hooks/ok.sh"]'
HOME="$H" CFN_AUDIT_ROOT="$R" CFN_AUDIT_MAILBOX="$BIN/mailbox.sh" CFN_AUDIT_TO=michael/s/test-master CFN_AUDIT_REPO="$REPO" bash "$WEEKLY" >/dev/null 2>&1
check_has "weekly sends to the master" "$(cat "$TMP/mail.log" 2>/dev/null)" "[michael/s/test-master]"
cat > "$BIN/mailbox.sh" <<EOF
#!/usr/bin/env bash
if [ "\$1" = whoami ]; then printf 'owner=michael\nsession=installer\naddress=michael/s/installer\n'; exit 0; fi
printf 'MAIL' >> "$TMP/mail.log"; for a in "\$@"; do printf ' [%s]' "\${a:0:40}" >> "$TMP/mail.log"; done; echo >> "$TMP/mail.log"
EOF
CFG="$TMP/cfg"; : > "$TMP/mail.log"
HOME="$H" CFN_AUDIT_CONFIG="$CFG" CFN_AUDIT_ROOT="$R" CFN_AUDIT_MAILBOX="$BIN/mailbox.sh" CFN_AUDIT_REPO="$REPO" bash "$WEEKLY" --set-recipient >/dev/null 2>&1
check_eq "--set-recipient stores the whoami address" "$(cat "$CFG" 2>/dev/null)" "michael/s/installer"
HOME="$H" CFN_AUDIT_CONFIG="$CFG" CFN_AUDIT_ROOT="$R" CFN_AUDIT_MAILBOX="$BIN/mailbox.sh" CFN_AUDIT_REPO="$REPO" bash "$WEEKLY" >/dev/null 2>&1
check_has "weekly defaults to the installer's address" "$(cat "$TMP/mail.log")" "[michael/s/installer]"
: > "$TMP/mail.log"
HOME="$H" CFN_AUDIT_TO=michael/s/override CFN_AUDIT_CONFIG="$CFG" CFN_AUDIT_ROOT="$R" CFN_AUDIT_MAILBOX="$BIN/mailbox.sh" CFN_AUDIT_REPO="$REPO" bash "$WEEKLY" >/dev/null 2>&1
check_has "CFN_AUDIT_TO wins over the stored address" "$(cat "$TMP/mail.log")" "[michael/s/override]"
HOME="$H" CFN_AUDIT_CONFIG="$CFG" CFN_AUDIT_ROOT="$R" CFN_AUDIT_MAILBOX="$BIN/mailbox.sh" CFN_AUDIT_REPO="$REPO" bash "$WEEKLY" --set-recipient michael/s/given >/dev/null 2>&1
check_eq "--set-recipient ADDR stores the given address" "$(cat "$CFG" 2>/dev/null)" "michael/s/given"

echo
echo "cfn-harness-audit: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
