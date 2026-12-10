#!/usr/bin/env bash
# Regenerate worker-settings.json: claude worker lanes see only the allowlisted
# skills and no claude.ai connectors. Re-run after adding or removing a skill dir.
# Usage: gen-worker-settings.sh [--check]   (--check: exit 1 when the file is stale)
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILLS="$HERE/../skills"
OUT="$HERE/worker-settings.json"
ALLOW="cfn-mailbox cfn-tmux-agents cfn-vps decision-log cfn-tasks cfn-agent-status cfn-careful"
NEW=$(python3 - "$SKILLS" $ALLOW <<'PY'
import json, os, sys
sk, allow = sys.argv[1], set(sys.argv[2:])
dirs = sorted(d for d in os.listdir(sk) if os.path.isdir(os.path.join(sk, d)) and not d.startswith('.') and d not in allow)
# Workers are leaves: hide rarely used agent types from the Agent listing
# (measured 2026-12-10: -1.9K tokens on a haiku first turn).
deny = ["accessibility-advocate-persona", "agent-builder", "agent-creation-guide", "code-standards-reviewer", "data-engineer", "fly-io-specialist", "mobile-dev", "rust-developer", "tdd-london-unit-swarm", "video-ui-analyst", "windows-mcp-tester", "strategic-alignment-reviewer", "statusline-setup", "claude-code-guide", "interaction-tester", "docker-specialist"]
print(json.dumps({"disableClaudeAiConnectors": True, "skillOverrides": {d: "off" for d in dirs}, "permissions": {"deny": ["Agent(%s)" % t for t in deny]}}, indent=2))
PY
)
if [ "${1:-}" = "--check" ]; then
  [ "$NEW" = "$(cat "$OUT" 2>/dev/null)" ] && exit 0
  echo "stale: $OUT (run $0)" >&2; exit 1
fi
printf '%s\n' "$NEW" > "$OUT"
echo "wrote $OUT"
