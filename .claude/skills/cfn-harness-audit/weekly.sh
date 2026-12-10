#!/usr/bin/env bash
# Weekly harness audit: audit.py (7 days) + drift.sh on this host, mailed to the CFN master.
# Env: CFN_AUDIT_TO (default michael/s/claude-flow-novice-master), CFN_AUDIT_MAILBOX, CFN_AUDIT_REPO.
# Mail failure never fails the job (a missing mailbox only costs the report).
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
TO="${CFN_AUDIT_TO:-michael/s/claude-flow-novice-master}"
MB="${CFN_AUDIT_MAILBOX:-$HOME/.claude/skills/cfn-mailbox/mailbox.sh}"
since=$(date -d '7 days ago' +%F 2>/dev/null || date -v-7d +%F)
host=$(uname -n | cut -d. -f1)
report=$({
  echo "harness audit on $host"
  python3 -I "$SELF/audit.py" --since "$since" 2>&1 | head -c 6000
  echo; echo "drift:"
  bash "$SELF/drift.sh" ${CFN_AUDIT_REPO:+--repo "$CFN_AUDIT_REPO"} 2>&1
})
[ -f "$MB" ] && MAILBOX_SESSION="${MAILBOX_SESSION:-harness-audit}" bash "$MB" send "$TO" --kind fyi "$report"
exit 0
