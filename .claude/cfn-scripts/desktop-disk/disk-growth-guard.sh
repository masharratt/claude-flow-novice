#!/usr/bin/env bash
# disk-growth-guard.sh: root-disk growth checks, run by desktop-health.sh each tick. Prints lines, never deletes.
#   root_used=<GiB>                         always (desktop-health copies it into health.log)
#   WARN root_high <text>                  / used > ROOT_WARN_GB (350, GiB); printed once per new ROOT_STEP_GB (10)
#                                          level (350, 360, ...), never twice for one level; dropping under a
#                                          level re-arms it; under ROOT_WARN_GB clears it (state: high-sent)
#   WARN root_growth <text>                / grew > GROWTH_WARN_GB (40) over GROWTH_DAYS (7); skipped while / is under
#                                          GROWTH_MIN_PCT (60) full; printed only when new, worse by GROWTH_STEP_GB (10)
#                                          than the last one printed, or GROWTH_REPEAT_S (86400) after it (state: growth-sent)
#   CARGO <path> <size_gb>G                dirs > CARGO_MIN_BYTES (2e9 bytes) that look like cargo targets
#                                          (CACHEDIR.TAG, or debug/.fingerprint), outside CHURN_EXCLUDE
#   REFUSED ...                            a scan root under /mnt (never crawl /mnt/c or other drives)
# The find over / takes ~3 min, so it runs detached (SCAN_SYNC=1 runs inline) at most every SCAN_EVERY_S (6h);
# each run prints the last finished result (empty until the first scan completes).
set -u
STATE="${STATE:-$HOME/.local/state/desktop-health}"
NOW="${NOW:-$(date +%s)}"
ROOT_WARN_GB="${ROOT_WARN_GB:-350}"
ROOT_STEP_GB="${ROOT_STEP_GB:-10}"
GROWTH_WARN_GB="${GROWTH_WARN_GB:-40}"
GROWTH_DAYS="${GROWTH_DAYS:-7}"
GROWTH_MIN_PCT="${GROWTH_MIN_PCT:-60}"
GROWTH_STEP_GB="${GROWTH_STEP_GB:-10}"
GROWTH_REPEAT_S="${GROWTH_REPEAT_S:-86400}"
HIST_EVERY_S="${HIST_EVERY_S:-3600}"
SCAN_ROOTS="${SCAN_ROOTS:-/}"
CARGO_MIN_BYTES="${CARGO_MIN_BYTES:-2000000000}"
CHURN_EXCLUDE="${CHURN_EXCLUDE:-/mnt/wsl/churn}"
# Code disk (MDTWII disk move 2026-11-29): builds and the npm cache. A symlink from / into it (~/.npm,
# /mnt/wsl/build/cargo-target) resolves there and is not a root-disk build.
CODE_EXCLUDE="${CODE_EXCLUDE:-/mnt/wsl/code}"
SCAN_EVERY_S="${SCAN_EVERY_S:-21600}"
GB=1073741824  # GiB: the unit df -h shows, so thresholds match what the user sees
mkdir -p "$STATE"

used=${ROOT_USED_BYTES:-$(df -B1 --output=used / 2>/dev/null | awk 'NR==2{print $1}')}
used=${used:-0}
total=${ROOT_TOTAL_BYTES:-$(df -B1 --output=size / 2>/dev/null | awk 'NR==2{print $1}')}
total=${total:-0}
echo "root_used=$(( used / GB ))"
# root_high: one line per new level. "high-sent" = the highest level already printed; a level is
# ROOT_WARN_GB plus whole ROOT_STEP_GB steps (noise round 3, 2026-11-23: 412 GB mailed 4x identical).
HIGH_SENT="$STATE/high-sent"
used_gb=$(( used / GB ))
if [ "$used_gb" -gt "$ROOT_WARN_GB" ]; then
    level=$(( ROOT_WARN_GB + (used_gb - ROOT_WARN_GB) / ROOT_STEP_GB * ROOT_STEP_GB ))
    read -r sent_level < "$HIGH_SENT" 2>/dev/null || sent_level=""
    if [ -z "$sent_level" ] || [ "$level" -gt "$sent_level" ]; then
        echo "WARN root_high / is ${used_gb} GB used (warn above ${ROOT_WARN_GB} GB; next warning at $(( level + ROOT_STEP_GB )) GB). Main disk growth also grows D: for good; see desktop-disks.md."
    fi
    echo "$level" > "$HIGH_SENT"  # also lowers it after a drop, so re-crossing a level warns again
else
    rm -f "$HIGH_SENT"
fi

# growth over GROWTH_DAYS against the oldest history row inside the window
H="$STATE/root-used.tsv"; touch "$H"
base=$(awk -v cut=$(( NOW - GROWTH_DAYS * 86400 )) '$1>=cut{print; exit}' "$H")
if [ -n "$base" ]; then
    b_t=${base%% *}; b_u=${base##* }
    g=$(( (used - b_u) / GB ))
    # Silent unless new, worse by a step, or a day old (same stamp idea as d_guard.sh's due()): "growth-sent" = "<time> <GiB>".
    SENT="$STATE/growth-sent"
    if [ "$g" -gt "$GROWTH_WARN_GB" ] && { [ "$total" -le 0 ] || [ $(( used * 100 / total )) -ge "$GROWTH_MIN_PCT" ]; }; then
        read -r s_t s_g < "$SENT" 2>/dev/null || { s_t=""; s_g=""; }
        if [ -z "$s_t" ] || [ "$g" -ge $(( ${s_g:-0} + GROWTH_STEP_GB )) ] || [ $(( NOW - s_t )) -ge "$GROWTH_REPEAT_S" ]; then
            echo "$NOW $g" > "$SENT"
            echo "WARN root_growth / grew ${g} GB in $(( (NOW - b_t) / 86400 )) days (warn above ${GROWTH_WARN_GB} GB per ${GROWTH_DAYS} days)."
        fi
    else
        rm -f "$SENT"  # growth cleared (or / is under the floor): the next one is new again
    fi
fi
last=$(tail -n 1 "$H" | awk '{print $1+0}')
if [ $(( NOW - ${last:-0} )) -ge "$HIST_EVERY_S" ]; then
    echo "$NOW $used" >> "$H"
    awk -v cut=$(( NOW - 10 * 86400 )) '$1>=cut' "$H" > "$H.tmp" && mv "$H.tmp" "$H"
fi

# cargo-target finder
CACHE="$STATE/cargo-scan.cache"
refused=0
for r in $SCAN_ROOTS; do
    case "$r" in /mnt|/mnt/*) echo "REFUSED scan root $r (never crawl /mnt drives) missing=[] unexpected=[$r]"; refused=1 ;; esac
done
[ "$refused" = 1 ] && exit 0
do_scan() {
    local tmp="$CACHE.tmp"; echo "$NOW" > "$tmp"
    {
        for r in $SCAN_ROOTS; do
            find "$r" -xdev \( -path /mnt -o -path /proc -o -path /sys -o -path /dev -o -path /run -o -path /snap -o -path "$CHURN_EXCLUDE" -o -path "$CODE_EXCLUDE" \) -prune -o \
                \( -name CACHEDIR.TAG -type f -printf '%h\n' \) -o \
                \( -name .fingerprint -type d -path '*/debug/.fingerprint' -printf '%h/..\n' \) 2>/dev/null
        done
    } | while IFS= read -r d; do
        d=$(cd -P "$d" 2>/dev/null && pwd -P) || continue
        case "$d" in "$CHURN_EXCLUDE"|"$CHURN_EXCLUDE"/*|"$CODE_EXCLUDE"|"$CODE_EXCLUDE"/*) continue ;; esac
        echo "$d"
    done | sort -u | while IFS= read -r d; do
        sz=$(du -sxb "$d" 2>/dev/null | awk '{print $1}')
        [ "${sz:-0}" -gt "$CARGO_MIN_BYTES" ] && echo "CARGO $d $(( sz / GB ))G"
    done >> "$tmp"
    mv "$tmp" "$CACHE"
}
if [ "${SCAN_WORKER:-0}" = 1 ]; then  # detached worker: scan only, under a lock, no output
    exec 8>"$STATE/.scan-lock"; flock -n 8 || exit 0; do_scan; exit 0
fi
cache_t=$(head -n 1 "$CACHE" 2>/dev/null | awk '{print $1+0}')
if [ -z "$cache_t" ] || [ $(( NOW - cache_t )) -ge "$SCAN_EVERY_S" ]; then
    if [ "${SCAN_SYNC:-0}" = 1 ]; then do_scan   # tests
    else SCAN_WORKER=1 setsid nohup "$0" >/dev/null 2>&1 < /dev/null &  # the find over / takes minutes; never block the health tick
    fi
fi
# Drop cached lines whose dir was deleted since the scan (the scan runs every SCAN_EVERY_S).
if [ -f "$CACHE" ]; then
    tail -n +2 "$CACHE" | while IFS= read -r line; do
        case "$line" in "CARGO "*) p=${line#CARGO }; p=${p% *}; [ -d "$p" ] || continue ;; esac
        printf '%s\n' "$line"
    done
fi
exit 0
