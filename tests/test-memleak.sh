#!/usr/bin/env bash
# tests/test-memleak.sh
# memleak / memleak-kill: ranking, threshold, questions, protection. Only touches processes it
# starts itself: MEMLEAK_ONLY_PIDS limits every kill run to them, and a tiny MEMLEAK_TOTAL_KB
# makes a sleep look like a big memory user.
set -euo pipefail
PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
M="$PROJECT_ROOT/.claude/cfn-scripts/memleak.sh"
[ -r /proc/self/status ] || { echo "SKIP: needs /proc"; exit 0; }
# shellcheck source=../.claude/cfn-scripts/lib/safe-rm.sh
source "$PROJECT_ROOT/.claude/cfn-scripts/lib/safe-rm.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/memleak.XXXXXX") || exit 1
PIDS=()
cleanup() { [ "${#PIDS[@]}" = 0 ] || kill -9 "${PIDS[@]}" 2>/dev/null || true; cfn_safe_rm_tmp "$T"; }
trap cleanup EXIT
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); echo "  ok   $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; echo "       $2"; }
has() { case "$2" in *"$3"*) pass "$1" ;; *) fail "$1" "missing [$3] in [$2]" ;; esac; }
alive() { local s; s=$(sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | cut -c1) || true; [ -n "$s" ] && [ "$s" != Z ]; }
is_up() { if alive "$2"; then pass "$1"; else fail "$1" "pid $2 is gone"; fi; }
is_down() { if alive "$2"; then fail "$1" "pid $2 still runs"; else pass "$1"; fi; }
start() { "$@" & P=$!; PIDS+=("$P"); sleep 0.2; }
SLEEP=$(readlink -f "$(command -v sleep)")
cp "$SLEEP" "$T/claude"; cp "$SLEEP" "$T/tmux"
mk() { MEMLEAK_GRACE=1 MEMLEAK_TOTAL_KB="${TOTAL:-1000}" MEMLEAK_ONLY_PIDS="$1" bash "$M" kill "${@:2}"; }

out=$(bash "$M" 5)
has "list prints the columns" "$out" "SWAP MB"
order=$(awk 'f {print $3} /MEM%/ {f = 1}' <<< "$out")
if [ "$(wc -l <<< "$order")" = 5 ] && [ "$order" = "$(sort -rn <<< "$order")" ]; then pass "five rows, largest first"; else fail "five rows, largest first" "$order"; fi

start sleep 300
out=$(echo n | mk "$P"); is_up "answer n leaves it running" "$P"
out=$(mk "$P" < /dev/null); is_up "no answer leaves it running" "$P"
out=$(TOTAL=999999999 mk "$P" -y); is_up "below the threshold is not touched" "$P"
has "says nothing matched, default is 10" "$out" "Nothing is using 10%"
out=$(echo y | mk "$P"); is_down "answer y stops it" "$P"

start "$T/claude" 300
out=$(mk "$P" -y < /dev/null); is_up "-y still asks about an agent session" "$P"
has "agent session is named" "$out" "agent session"

start "$T/tmux" 300
out=$(echo y | mk "$P" -y); is_up "protected process is never stopped" "$P"
has "protected process is named" "$out" "protected, skipped"

start bash -c 'exec -a stubborn "$0" -c "import signal,time; signal.signal(15, signal.SIG_IGN); time.sleep(300)"' "$(command -v python3)"
sleep 0.5
out=$(mk "$P" -y); is_down "one that ignores the polite stop is forced" "$P"
has "forced stop is reported" "$out" "forced"

if mk 1 abc > /dev/null 2>&1; then fail "bad percentage is refused" "exit 0"; else pass "bad percentage is refused"; fi
HOME="$T/home" bash "$M" install > /dev/null
has "installed memleak-kill runs the kill side" "$(MEMLEAK_ONLY_PIDS=$$ MEMLEAK_TOTAL_KB=999999999 "$T/home/.local/bin/memleak-kill" 7)" "Nothing is using 7%"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
