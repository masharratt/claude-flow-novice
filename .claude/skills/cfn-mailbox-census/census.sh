#!/usr/bin/env bash
# cfn-mailbox-census: who is calling the hosted mail Redis (Upstash), how often, and how
# much it downloads; plus which lanes mailed whom (cfn-agent-status events).
#   census.sh sample [SECS] [--json]                         one sample (default 60 s)
#   census.sh watch [--every S] [--count N] [--secs S] [--log F]   repeated samples, one line each
#   census.sh lanes [--hours H]                               lane owners and mail outcomes
# Exit: 0 ok, 2 nothing observed (no calls / no events file), 64 usage.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Upstash pay-as-you-go list price, USD per 100,000 commands (checked 2026-12-16).
# cfn: hardcoded price, read it from config if the plan changes.
PRICE_PER_100K="${CFN_CENSUS_PRICE_PER_100K:-0.20}"
EVENTS="${CFN_CENSUS_EVENTS:-$HOME/.cache/cfn-agent-status/events.jsonl}"

die() { echo "census: $2" >&2; exit "$1"; }

sample_json() {
  local secs="$1" j
  j=$(python3 "$HERE/lib/trace.py" "$secs") || die 1 "tracer failed"
  [ "$(jq -r .calls <<<"$j")" -gt 0 ] || { echo "$j"; die 2 "no redis-cli calls seen in ${secs}s (population 0)"; }
  echo "$j"
}

cmd_sample() {
  local secs=60 json=0
  while [ $# -gt 0 ]; do case "$1" in --json) json=1 ;; [0-9]*) secs="$1" ;; *) die 64 "sample: unknown arg $1" ;; esac; shift; done
  local j; j=$(sample_json "$secs") || exit $?
  if [ "$json" = 1 ]; then echo "$j"; return; fi
  jq -r --argjson price "$PRICE_PER_100K" '
    (.calls / .secs * 60) as $cpm | (.net_bytes / .secs * 60) as $bpm |
    "sampled \(.secs)s: \(.calls) calls, \(.net_bytes/1024|floor) KB net download",
    "per minute: \($cpm|floor) calls, \($bpm/1024|floor) KB",
    "estimate: \($cpm*1440|floor) calls/day (~$\($cpm*1440*30/100000*$price*100|floor/100)/month), \($bpm*1440/1073741824*100|floor/100) GB/day",
    "",
    "calls  net_KB  caller | command key",
    (.callers[:15][] | "\(.calls|tostring|.[0:6])\t\(.net/1024|floor)\t\(.who) | \(.cmd) \(.key)")
  ' <<<"$j"
  local top; top=$(jq -r '.callers[0] | select(.net > 524288) | .example' <<<"$j")
  [ -n "$top" ] && printf '\nlargest download comes from:\n  %s\n' "${top// < /$'\n'  < }"
  return 0
}

cmd_watch() {
  local every=600 count=6 secs=60 log=""
  while [ $# -gt 0 ]; do case "$1" in
    --every) every="$2"; shift ;; --count) count="$2"; shift ;; --secs) secs="$2"; shift ;; --log) log="$2"; shift ;;
    *) die 64 "watch: unknown arg $1" ;; esac; shift; done
  local i t0 j line
  for (( i=1; i<=count; i++ )); do
    t0=$(date +%s)
    j=$(python3 "$HERE/lib/trace.py" "$secs")
    line=$(jq -r --arg t "$(TZ=America/Los_Angeles date '+%-I:%M %p %Z')" '
      "\($t) | calls/min=\(.calls/.secs*60|floor) net_KB/min=\(.net_bytes/.secs*60/1024|floor) | top: " +
      ([.callers[:3][] | "\(.who) \(.cmd) \(.calls)x \(.net/1024|floor)KB"] | join(", "))' <<<"$j")
    echo "$line"; [ -n "$log" ] && echo "$line" >> "$log"
    [ "$i" -lt "$count" ] && sleep $(( every - ($(date +%s) - t0) > 0 ? every - ($(date +%s) - t0) : 0 ))
  done
  return 0
}

cmd_lanes() {
  local hours=8
  while [ $# -gt 0 ]; do case "$1" in --hours) hours="$2"; shift ;; *) die 64 "lanes: unknown arg $1" ;; esac; shift; done
  [ -r "$EVENTS" ] || die 2 "no events file: $EVENTS"
  local since=$(( $(date +%s) - ${hours%.*} * 3600 ))
  local n; n=$(jq -c --argjson s "$since" 'select((.epoch // 0) > $s)' "$EVENTS" | wc -l)
  [ "$n" -gt 0 ] || die 2 "no lane events in the last ${hours}h (population 0)"
  echo "lane events in the last ${hours}h: $n"
  echo -n "mail outcomes: "
  jq -r --argjson s "$since" 'select((.epoch // 0) > $s) | (.mail // "none")' "$EVENTS" | sort | uniq -c | awk '{printf "%s=%s ", $2, $1} END {print ""}'
  echo "lanes (owner; SELF = owns itself, its nudges reach nobody):"
  jq -r --argjson s "$since" 'select((.epoch // 0) > $s) | [.session, (.owner // "none")] | @tsv' "$EVENTS" | sort -u |
    awk -F'\t' '{o=$2; sub(/.*\//, "", o); printf "  %-32s %s%s\n", $1, $2, (o==$1 ? "  SELF" : "")}'
}

case "${1:-}" in
  sample) shift; cmd_sample "$@" ;;
  watch) shift; cmd_watch "$@" ;;
  lanes) shift; cmd_lanes "$@" ;;
  *) echo "usage: census.sh sample [SECS] [--json] | watch [--every S --count N --secs S --log F] | lanes [--hours H]" >&2; exit 64 ;;
esac
