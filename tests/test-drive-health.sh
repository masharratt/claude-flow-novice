#!/usr/bin/env bash
# Tests for .claude/cfn-scripts/drive-health/drive-health.sh with a fake drive and a fake mailbox.
set -uo pipefail
S="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/.claude/cfn-scripts/drive-health/drive-health.sh"
# shellcheck source=../.claude/cfn-scripts/lib/safe-rm.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/.claude/cfn-scripts/lib/safe-rm.sh" || exit 1
W=$(mktemp -d) || exit 1; trap 'cfn_safe_rm_tmp "$W"' EXIT
export DRIVE_HEALTH_STATE="$W/state" MAILBOX="$W/mail" SMART_CMD="$W/smart" WARN_TO="fix/s/one fix/s/two"
printf '#!/usr/bin/env bash\n[ -e "%s/mail-down" ] && exit 1\necho "$*" >>"%s/sent"\n' "$W" "$W" >"$W/mail"
printf '#!/usr/bin/env bash\ncat "%s/reading"\n' "$W" >"$W/smart"; chmod +x "$W/mail" "$W/smart"
drive(){ echo "$1" >"$W/reading"; }
sent(){ if [ -e "$W/sent" ]; then wc -l <"$W/sent"; else echo 0; fi; }
pass=0; fail=0
is(){ if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got=[$2] want=[$3]"; fi; }
drive "SMART media_errors=3042480 spare=90 critical_warning=0 temp_c=39"; bash "$S"; is "at baseline: rc" $? 0; is "at baseline: no mail" "$(sent)" 0
drive "SMART media_errors=3042481 spare=90 critical_warning=0 temp_c=39"; bash "$S"; is "one more error: both get mail" "$(sent)" 2
is "mail names the rise" "$(grep -c 'rose to 3042481' "$W/sent")" 2
bash "$S"; is "same value: no repeat" "$(sent)" 2
drive "SMART media_errors=3042481 spare=89 critical_warning=0 temp_c=39"; bash "$S"; is "spare under 90" "$(sent)" 4
drive "SMART media_errors=3042481 spare=89 critical_warning=4 temp_c=39"; bash "$S"; is "critical flag" "$(sent)" 6
touch "$W/mail-down"; drive "SMART media_errors=3042490 spare=89 critical_warning=4 temp_c=39"; bash "$S" 2>/dev/null; is "mail down: rc" $? 1
rm "$W/mail-down"; bash "$S"; is "mail back: alert is sent again" "$(sent)" 8
drive "error: 0 drives match X"; bash "$S"; bash "$S"; is "two failed reads: quiet" "$(sent)" 8
bash "$S"; is "third failed read: alert" "$(sent)" 10
bash "$S"; is "still failing: no repeat" "$(sent)" 10
bash "$S" --baseline 2>/dev/null; is "no baseline from a failed read" $? 2
drive "SMART media_errors=3050000 spare=88 critical_warning=0 temp_c=39"; bash "$S" --baseline >/dev/null; bash "$S"; is "new baseline: quiet" "$(sent)" 10
bash "$S" --test >/dev/null; is "test mail to both" "$(grep -c TEST "$W/sent")" 2
echo "passed=$pass failed=$fail"; [ "$fail" = 0 ] && [ "$pass" = 15 ]
