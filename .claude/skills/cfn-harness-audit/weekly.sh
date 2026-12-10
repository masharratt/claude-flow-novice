#!/usr/bin/env bash
# Weekly harness audit: audit.py (7 days) + drift.sh on this host, mailed to the CFN master.
#   weekly.sh                 run and mail
#   weekly.sh --set-recipient [ADDR]  store ADDR (default: the calling session's mailbox address) as the recipient
#                             (run once from the session that installs the schedule row)
# Recipient: CFN_AUDIT_TO, else the address stored by --set-recipient
# (CFN_AUDIT_CONFIG, default ~/.config/cfn-harness-audit/recipient), else the address
# 'mailbox.sh whoami' prints now. No recipient: the report is printed, not mailed.
# Other env: CFN_AUDIT_MAILBOX, CFN_AUDIT_REPO. A mail failure never fails the job.
SELF="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
MB="${CFN_AUDIT_MAILBOX:-$HOME/.claude/skills/cfn-mailbox/mailbox.sh}"
CFG="${CFN_AUDIT_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/cfn-harness-audit/recipient}"
whoami_addr() { [ -f "$MB" ] && bash "$MB" whoami 2>/dev/null | sed -n 's/^address=//p' | head -n 1; }
if [ "${1:-}" = --set-recipient ]; then
  a="${2:-$(whoami_addr)}"
  [ -n "$a" ] || { echo "weekly: mailbox whoami gave no address" >&2; exit 1; }
  mkdir -p "$(dirname "$CFG")" && printf '%s\n' "$a" > "$CFG" && echo "recipient: $a"
  exit 0
fi
TO="${CFN_AUDIT_TO:-}"
[ -n "$TO" ] || { [ -r "$CFG" ] && TO=$(head -n 1 "$CFG"); }
[ -n "$TO" ] || TO=$(whoami_addr)
since=$(date -d '7 days ago' +%F 2>/dev/null || date -v-7d +%F)
host=$(uname -n | cut -d. -f1)
report=$({
  echo "harness audit on $host"
  python3 -I "$SELF/audit.py" --since "$since" 2>&1 | head -c 6000
  echo; echo "drift:"
  bash "$SELF/drift.sh" ${CFN_AUDIT_REPO:+--repo "$CFN_AUDIT_REPO"} 2>&1
})
if [ -n "$TO" ] && [ -f "$MB" ]; then
  MAILBOX_SESSION="${MAILBOX_SESSION:-harness-audit}" bash "$MB" send "$TO" --kind fyi "$report"
else
  echo "$report"
fi
exit 0
