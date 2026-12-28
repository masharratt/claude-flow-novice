#!/usr/bin/env bash
# tests/test-run-with-memory-limit.sh
# BUG 2026-12-27: one failed user unit made systemd "degraded", the runner fell
# back to ulimit -v and jest aborted. A working systemd-run must be used.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# shellcheck source=../.claude/cfn-scripts/lib/safe-rm.sh
source "$ROOT/.claude/cfn-scripts/lib/safe-rm.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/memlimit.XXXXXX") || exit 1
trap 'cfn_safe_rm_tmp "$T"' EXIT
FAIL=0
check() { case "$2" in *"$3"*) echo "  ok   $1" ;; *) FAIL=1; echo "  FAIL $1: missing [$3] in [$2]" ;; esac; }
# fake systemd: degraded, scopes work (SDRUN_RC=0) or not (SDRUN_RC=1)
printf '#!/bin/sh\necho degraded; exit 1\n' > "$T/systemctl"
cat > "$T/systemd-run" <<'FAKE'
#!/usr/bin/env bash
[ "${SDRUN_RC:-0}" = 0 ] || exit 1
while [ $# -gt 0 ]; do case "$1" in -p) shift 2 ;; -*) shift ;; *) break ;; esac; done
exec "$@"
FAKE
chmod +x "$T/systemctl" "$T/systemd-run"
run() { PATH="$T:$PATH" SDRUN_RC="$1" bash "$ROOT/.claude/cfn-scripts/run-with-memory-limit.sh" 2G bash -c 'echo ran vlimit=$(ulimit -v)' 2>&1; }
out=$(run 0)
check "degraded systemd with working scopes is used" "$out" "Using: systemd-run"
check "command runs without a virtual memory cap" "$out" "ran vlimit=unlimited"
out=$(run 1)
check "no working scope falls back to ulimit" "$out" "Using: ulimit"
[ "$FAIL" = 0 ] && echo PASS
exit "$FAIL"
