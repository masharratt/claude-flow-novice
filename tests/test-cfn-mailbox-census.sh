#!/usr/bin/env bash
# Tests for cfn-mailbox-census: the tracer counts redis-cli calls per caller and the
# lanes report flags self-owned lanes. A fake redis-cli (comm = redis-cli) stands in
# for Upstash; nothing touches the network.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CEN="$ROOT/.claude/skills/cfn-mailbox-census/census.sh"
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
# shellcheck source=../.claude/cfn-scripts/lib/safe-rm.sh
source "$ROOT/.claude/cfn-scripts/lib/safe-rm.sh" || exit 1
TD=$(mktemp -d "${TMPDIR:-/tmp}/census.XXXXXX") || exit 1
trap 'cfn_safe_rm_tmp "$TD"' EXIT
mkdir -p "$TD/bin" "$TD/caller"
head -c 300000 /dev/zero > "$TD/blob"
# Direct interpreter path: an env shebang would rename the process to python3.
cat > "$TD/bin/redis-cli" <<EOF
#!/usr/bin/python3
import sys, time
if 'XRANGE' in sys.argv: open('$TD/blob', 'rb').read()
time.sleep(0.25)
EOF
chmod +x "$TD/bin/redis-cli"
# Callers named like the real ones, so the census attributes them.
printf '#!/usr/bin/env bash\nredis-cli --user u XRANGE log:michael - + COUNT 10\n' > "$TD/caller/mailbox.sh"
printf '#!/usr/bin/env bash\nredis-cli --user u GET seen:x\n' > "$TD/caller/mailbox-watch.sh"
mkdir -p "$TD/bin2"; printf '#!/bin/sh\nsleep 0.25\n' > "$TD/bin2/redis-cli"; chmod +x "$TD/bin2/redis-cli"
export CFN_CENSUS_CLI_MATCH="$TD/bin"   # both fakes
calls() { "$TD/bin2/redis-cli" GET tiny:x; for _ in 1 2 3; do bash "$TD/caller/mailbox.sh" history 0 10; bash "$TD/caller/mailbox-watch.sh"; sleep 0.1; done; }

# 1. sample --json counts calls and attributes them to callers
( sleep 0.5; PATH="$TD/bin:$PATH" calls ) &
J=$(PATH="$TD/bin:$PATH" bash "$CEN" sample 4 --json 2>&1)
wait
n=$(echo "$J" | jq -r '.calls' 2>/dev/null)
[ "$n" = 7 ] && ok "counts 7 calls" || bad "calls=$n want 7: ${J:0:300}"
h=$(echo "$J" | jq -r '.callers[] | select(.who=="mailbox.sh history" and .cmd=="XRANGE") | .calls' 2>/dev/null)
[ "$h" = 3 ] && ok "history XRANGE attributed (3)" || bad "history attribution=$h: ${J:0:400}"
w=$(echo "$J" | jq -r '.callers[] | select(.who=="watcher") | .calls' 2>/dev/null)
[ "$w" = 3 ] && ok "watcher attributed (3)" || bad "watcher attribution=$w"
big=$(echo "$J" | jq -r '.callers[0].who' 2>/dev/null)
[ "$big" = "mailbox.sh history" ] && ok "callers sorted by download, history first" || bad "top caller=$big"
nk=$(echo "$J" | jq -r '.net_bytes' 2>/dev/null)
[ "${nk:-0}" -ge 800000 ] && [ "${nk:-0}" -le 1300000 ] && ok "net download ~3x300KB despite one tiny-startup call ($nk)" || bad "net_bytes=$nk want 800000..1300000"

# 2. human sample prints per-day estimates and cost
( sleep 0.5; PATH="$TD/bin:$PATH" calls ) &
H=$(PATH="$TD/bin:$PATH" bash "$CEN" sample 3 2>&1); wait
case "$H" in *"calls/day"*"\$"*"GB/day"*) ok "human report has calls/day, cost, GB/day" ;; *) bad "human report: ${H:0:400}" ;; esac

# 3. zero calls: exit 2 with a named reason, not a fake zero report
Z=$(PATH="$TD/bin:$PATH" bash "$CEN" sample 1 --json 2>&1); rc=$?
[ "$rc" = 2 ] && ok "no calls seen exits 2" || bad "no-call exit=$rc out=${Z:0:200}"

# 4. lanes: self-owned flagged, outcomes counted, old events ignored
EV="$TD/events.jsonl"; now=$(date +%s)
{
  printf '{"epoch":%s,"session":"old","owner":"michael/s/old","seq":1,"mail":"self"}\n' $((now-90000))
  printf '{"epoch":%s,"session":"lane-a","owner":"michael/s/lane-a","seq":1,"mail":"self"}\n' $((now-60))
  printf '{"epoch":%s,"session":"lane-b","owner":"michael/s/boss","seq":1,"mail":"sent"}\n' $((now-60))
  printf '{"epoch":%s,"session":"lane-b","owner":"michael/s/boss","seq":2,"mail":"dup"}\n' $((now-30))
} > "$EV"
L=$(CFN_CENSUS_EVENTS="$EV" bash "$CEN" lanes --hours 1 2>&1)
case "$L" in *"lane-a"*"SELF"*) ok "self-owned lane flagged" ;; *) bad "self flag: ${L:0:300}" ;; esac
case "$L" in *"lane-b"*"boss"*) ok "real owner shown" ;; *) bad "owner: ${L:0:300}" ;; esac
case "$L" in *old*) bad "event older than window shown" ;; *) ok "window respected" ;; esac
case "$L" in *"sent=1"*"self=1"*|*"self=1"*"sent=1"*) ok "mail outcomes counted" ;; *) bad "outcomes: ${L:0:300}" ;; esac
CFN_CENSUS_EVENTS="$TD/none.jsonl" bash "$CEN" lanes >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && ok "missing events file exits 2" || bad "missing events exit=$rc"

# 5. watch: one line per sample to the log
( sleep 0.3; PATH="$TD/bin:$PATH" calls; sleep 1; PATH="$TD/bin:$PATH" calls ) &
PATH="$TD/bin:$PATH" bash "$CEN" watch --every 3 --count 2 --secs 2 --log "$TD/w.log" >/dev/null 2>&1; wait
lines=$(grep -c "calls/min=" "$TD/w.log" 2>/dev/null)
[ "$lines" = 2 ] && ok "watch wrote 2 lines" || bad "watch lines=$lines: $(cat "$TD/w.log" 2>/dev/null | head -3)"

# 6. unknown subcommand
bash "$CEN" bogus >/dev/null 2>&1; [ $? = 64 ] && ok "unknown command exits 64" || bad "unknown command exit"
echo "results: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
