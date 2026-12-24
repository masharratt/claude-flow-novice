#!/usr/bin/env bash
# drive-health.sh: mail when the suspect SSD (D:, Samsung) reports new damage. Read-only on the drive.
#   drive-health.sh             check once (drive-health.timer runs this)
#   drive-health.sh --test      send one clearly marked test alert through the same mail path
#   drive-health.sh --baseline  take the numbers of right now as the new normal (after a repair or a new drive)
#   drive-health.sh --status    print baseline and last reading
# Alerts: media errors above the baseline, spare below it, a critical warning flag, or 3 failed readings in a row.
# Each worse value is mailed once. A mail that did not go out is tried again at the next check.
set -uo pipefail
MODEL="${DRIVE_MODEL:-MZVL21T0}"
STATE="${DRIVE_HEALTH_STATE:-$HOME/.local/state/drive-health}"
MAILBOX="${MAILBOX:-$HOME/.claude/skills/cfn-mailbox/mailbox.sh}"
WARN_TO="${WARN_TO:-michael/s/mdtwii-storage-desk michael/s/mdtwii-master}"
PS="${PS_EXE:-/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe}"
BASE_MEDIA=3042480; BASE_SPARE=90   # first reading, 2026-12-22
FAILS_BEFORE_ALERT=3
here=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
mkdir -p "$STATE" || exit 2
exec 9>"$STATE/lock"; flock -n 9 || exit 0

is_num(){ [[ "${1:-}" =~ ^[0-9]+$ ]]; }
get(){ sed -n "s/.*\b$1=\([0-9][0-9]*\).*/\1/p" <<<"$2"; }
put(){ printf '%s\n' "$2" >"$STATE/$1.tmp" && mv "$STATE/$1.tmp" "$STATE/$1"; }
send_all(){ # fails unless every recipient got it
  local to rc=0
  for to in $WARN_TO; do
    MAILBOX_SESSION=drive-health timeout 60 "$MAILBOX" send "$to" --kind fyi "$1" || { echo "send to $to failed" >&2; rc=1; }
  done
  return "$rc"
}
read_drive(){ # sets reading media spare crit
  if [ -n "${SMART_CMD:-}" ]; then reading=$("$SMART_CMD" 2>&1); else
    reading=$(cd /mnt/c && timeout 90 "$PS" -NoProfile -ExecutionPolicy Bypass -File "$(wslpath -w "$here/read-smart.ps1")" -Model "$MODEL" 2>&1 </dev/null); fi
  reading=$(tr -d '\r' <<<"$reading" | grep -m1 '^SMART ' || tr -d '\r' <<<"$reading" | head -n 1 | cut -c1-200)
  [[ "$reading" == SMART\ * ]] || return 1
  media=$(get media_errors "$reading"); spare=$(get spare "$reading"); crit=$(get critical_warning "$reading")
  is_num "$media" && is_num "$spare" && is_num "$crit"
}

base=$(cat "$STATE/baseline" 2>/dev/null || true)
bm=$(get media_errors "$base"); bs=$(get spare "$base")
is_num "$bm" || bm=$BASE_MEDIA
is_num "$bs" || bs=$BASE_SPARE

case "${1:-}" in
  --status) echo "baseline media_errors=$bm spare=$bs"; tail -n 1 "$STATE/history.log" 2>/dev/null; exit 0 ;;
  --test) send_all "drive-health TEST, no action needed: this is how an alert for drive D: (Samsung) arrives. Baseline media_errors=$bm spare=$bs%."; exit $? ;;
  --baseline)
    read_drive || { echo "cannot read the drive, baseline unchanged: $reading" >&2; exit 2; }
    put baseline "media_errors=$media spare=$spare"; rm -f "$STATE/alerted"; echo "new baseline media_errors=$media spare=$spare"; exit 0 ;;
  "") ;;
  *) echo "unknown option: $1" >&2; exit 2 ;;
esac

now=$(date '+%F %T %Z')
if ! read_drive; then
  fails=$(cat "$STATE/fails" 2>/dev/null || echo 0); is_num "$fails" || fails=0
  fails=$((fails+1)); put fails "$fails"
  echo "$now read failed ($fails): $reading" >>"$STATE/history.log"
  if [ "$fails" -ge "$FAILS_BEFORE_ALERT" ] && [ ! -e "$STATE/blind" ]; then
    send_all "drive-health: could not read the health of drive D: (Samsung) $fails times in a row, so new damage would go unseen. The drive may have dropped out. Last answer: $reading" && put blind "$now"
  fi
  exit 1
fi
rm -f "$STATE/fails" "$STATE/blind"
echo "$now ${reading#SMART }" >>"$STATE/history.log"
if [ "$(wc -l <"$STATE/history.log")" -gt 5000 ]; then tail -n 2500 "$STATE/history.log" >"$STATE/history.tmp" && mv "$STATE/history.tmp" "$STATE/history.log"; fi

# Compare with the worst value already mailed, so each step down is mailed once.
last=$(cat "$STATE/alerted" 2>/dev/null || true)
lm=$(get media_errors "$last"); ls_=$(get spare "$last"); lc=$(get critical_warning "$last")
is_num "$lm" || lm=$bm
is_num "$ls_" || ls_=$bs
is_num "$lc" || lc=0
why=""
[ "$media" -gt "$lm" ] && why+=" Media errors rose to $media (baseline $bm, +$((media-bm)))."
[ "$spare" -lt "$ls_" ] && why+=" Spare fell to $spare% (baseline $bs%)."
[ "$crit" -ne 0 ] && [ "$crit" -ne "$lc" ] && why+=" The drive raised critical warning flag $crit."
[ -n "$why" ] || exit 0
send_all "drive-health ALERT, drive D: (Samsung) is getting worse at $now:$why Stop heavy writes to D: and /mnt/wsl/churn, and make sure nothing there is an only copy. Do not start another repair." || exit 1
[ "$media" -gt "$lm" ] && lm=$media
[ "$spare" -lt "$ls_" ] && ls_=$spare
put alerted "media_errors=$lm spare=$ls_ critical_warning=$crit"
