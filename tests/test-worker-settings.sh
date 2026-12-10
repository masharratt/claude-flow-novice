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
dirs = {d for d in os.listdir(sk) if os.path.isdir(os.path.join(sk, d))}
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
echo "== results: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
