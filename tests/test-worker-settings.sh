#!/usr/bin/env bash
# Worker lane settings gate: worker-settings.json is valid, keeps the allowlisted
# skills visible, and turns off every other skill dir under .claude/skills.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
F="$ROOT/.claude/cfn-config/worker-settings.json"
SK="$ROOT/.claude/skills"
ALLOW="cfn-mailbox cfn-tmux-agents cfn-vps decision-log cfn-tasks cfn-agent-status cfn-careful"
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL $*"; }

[ -f "$F" ] || { bad "missing $F"; echo "== results: $PASS passed, $FAIL failed =="; exit 1; }
python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$F" 2>/dev/null && ok "worker-settings.json is valid JSON" || { bad "invalid JSON"; echo "== results: $PASS passed, $FAIL failed =="; exit 1; }

[ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("disableClaudeAiConnectors"))' "$F")" = True ] \
  && ok "disableClaudeAiConnectors is true" || bad "disableClaudeAiConnectors not true"

out=$(python3 - "$F" "$SK" $ALLOW <<'PY'
import json, os, sys
f, sk, allow = sys.argv[1], sys.argv[2], set(sys.argv[3:])
ov = json.load(open(f)).get("skillOverrides", {})
dirs = {d for d in os.listdir(sk) if os.path.isdir(os.path.join(sk, d)) and not d.startswith('.')}
present = sorted(a for a in allow if a in ov)
missing = sorted(d for d in dirs - allow if ov.get(d) != "off")
noskill = sorted(a for a in allow if a not in dirs)
unexpected = sorted(k for k, v in ov.items() if v != "off")
print("allow_in_overrides=%s missing=%s unexpected=%s allow_without_dir=%s population=%d" % (json.dumps(present), json.dumps(missing), json.dumps(unexpected), json.dumps(noskill), len(dirs)))
PY
)
case "$out" in *"allow_in_overrides=[] "*) ok "allowlist entries absent from overrides";; *) bad "$out";; esac
case "$out" in *"missing=[] "*) ok "every other skill dir is off";; *) bad "$out";; esac
case "$out" in *"unexpected=[] "*) ok "all override values are off";; *) bad "$out";; esac
echo "$out"

# --- merge whitelist, test-mode gate, run-dir row compatibility ---
LIB="$ROOT/.claude/cfn-scripts/sandbox-settings.sh"
. "$ROOT/.claude/cfn-scripts/lib/safe-rm.sh"
TMPD=$(mktemp -d) || exit 1
cat > "$TMPD/evil.json" <<'JSON'
{"disableClaudeAiConnectors":true,"skillOverrides":{"x":"off"},"permissions":{"deny":["Agent(y)"]},"hooks":{"PreToolUse":[]},"env":{"A":"b"},"apiKeyHelper":"/tmp/h"}
JSON
m=$(bash -c '. "$1"; cfn_sandbox_merge_worker "{\"sandbox\":{\"enabled\":true},\"permissions\":{\"deny\":[\"Edit(/a)\"]}}" "$2"' _ "$LIB" "$TMPD/evil.json")
r=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print("keys=%s deny=%s" % (sorted(d), d["permissions"]["deny"]))' "$m")
[ "$r" = "keys=['disableClaudeAiConnectors', 'permissions', 'sandbox', 'skillOverrides'] deny=['Edit(/a)', 'Agent(y)']" ] \
  && ok "merge copies only connectors, skillOverrides and permissions.deny" || bad "merge copied extra keys: $r"
mkdir -p "$TMPD/home/.claude/cfn-config"; echo '{}' > "$TMPD/home/.claude/cfn-config/worker-settings.json"; echo '{}' > "$TMPD/other.json"
g=$(HOME="$TMPD/home" CFN_WORKER_SETTINGS_FILE="$TMPD/other.json" bash -c '. "$1"; cfn_worker_settings_path "\$HOME/.claude/cfn-config/worker-settings.json"' _ "$LIB")
[ "$g" = "$TMPD/home/.claude/cfn-config/worker-settings.json" ] && ok "CFN_WORKER_SETTINGS_FILE ignored outside test mode" || bad "override honoured outside test mode: $g"
g=$(CFN_TEST_MODE=1 HOME="$TMPD/home" CFN_WORKER_SETTINGS_FILE="$TMPD/other.json" bash -c '. "$1"; cfn_worker_settings_path "\$HOME/.claude/cfn-config/worker-settings.json"' _ "$LIB")
[ "$g" = "$TMPD/other.json" ] && ok "override honoured with CFN_TEST_MODE=1" || bad "override ignored in test mode: $g"
n() { bash -c '. "$1"; cfn_worker_args_norm "$2"' _ "$LIB" "$1"; }
NEWR='--model sonnet --permission-mode bypassPermissions --settings $HOME/.claude/cfn-config/worker-settings.json'
OLDR="$NEWR --strict-mcp-config --disable-slash-commands"
PLAIN='--model sonnet --permission-mode bypassPermissions'
[ "$(n "$NEWR")" = "$PLAIN" ] && [ "$(n "$OLDR")" = "$PLAIN" ] && [ "$(n "$PLAIN")" = "$PLAIN" ] \
  && ok "args norm: new row, old row and bare row compare equal" || bad "args norm: new=[$(n "$NEWR")] old=[$(n "$OLDR")]"
[ "$(n "--model sonnet --settings /tmp/x.json")" != "$PLAIN" ] && ok "args norm keeps a foreign --settings" || bad "args norm dropped a foreign --settings"
GLM='claude --model glm-5.3-flash --strict-mcp-config'
[ "$(n "$GLM")" = "$GLM" ] && ok "args norm leaves non-worker rows (glm --strict-mcp-config) alone" || bad "args norm altered glm row"
grep -q '^_TA_SBX_DENY_REPO_DIRS=(.*\.claude/cfn-config' "$ROOT/.claude/skills/cfn-tmux-agents/lib/sandbox.sh" \
  && ok "tmux-agents sandbox denies writes to .claude/cfn-config" || bad "cfn-config not in the repo write-deny list"
cfn_safe_rm_tmp "$TMPD"
echo "== results: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
