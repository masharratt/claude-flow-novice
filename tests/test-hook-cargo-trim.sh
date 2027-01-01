#!/usr/bin/env bash
# Post-edit cargo check, trimmed (2026-12-31). In MDTWII, 8,432 checks in about
# two days: a third were cut off at the hook's 20 s limit, and a cut-off also
# lost the possible-secret warning for the same file. 1,719 "compile errors"
# were a project that cargo could not load.
#   - cargo stops before the hook's own limit, so the other findings arrive
#   - after 2 cut-offs in a row the crate is left alone for 10 minutes
#   - a setup problem is named as one, once per pause; a sched-guard refusal is silent
#
# Run: bash tests/test-hook-cargo-trim.sh
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOK="${CARGO_TRIM_HOOK:-$REPO_ROOT/.claude/hooks/cfn-post-edit-check-hook.sh}"
# shellcheck source=/dev/null
. "$REPO_ROOT/.claude/cfn-scripts/lib/safe-rm.sh" || exit 1
WORK=$(mktemp -d /tmp/hook-cargo-trim-XXXXXX) || exit 1
trap 'cfn_safe_rm_tmp "$WORK"' EXIT

PASS=0
FAIL=0
ok()  { printf '  PASS %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  FAIL %s\n' "$1"; FAIL=$((FAIL + 1)); }

# Fake cargo: counts its runs, then acts as the file "mode" says.
cat > "$WORK/fake-cargo" <<'EOF'
#!/usr/bin/env bash
echo run >> "$FAKE_DIR/runs"
case "$(cat "$FAKE_DIR/mode")" in
  slow)  sleep 30 & echo $! > "$FAKE_DIR/child"; wait ;;
  ok)    exit 0 ;;
  error) echo "src/lib.rs:1:1: error[E0425]: cannot find value" >&2; exit 101 ;;
  setup) echo "error: failed to load manifest for workspace member \`/x/crates/.claude\`" >&2; exit 101 ;;
  guard) echo "sched-guard: cargo check refused on the desktop: no scheduler lease" >&2; exit 1 ;;
  odd)   echo "error: failed to run custom build command for x" >&2; exit 101 ;;
esac
EOF
chmod +x "$WORK/fake-cargo"
export FAKE_DIR="$WORK" CFN_HOOK_CARGO_BIN="$WORK/fake-cargo" CFN_POST_EDIT_STATE_DIR="$WORK/state"

crate() { # name -> makes a crate with a clean source file
  mkdir -p "$WORK/$1/src"
  printf '[package]\nname = "t"\nversion = "0.1.0"\n' > "$WORK/$1/Cargo.toml"
  printf 'pub fn a() {}\n' > "$WORK/$1/src/lib.rs"
}
fire() { # crate mode [hook limit in s] -> OUT, RUNS (cargo runs of this call)
  : > "$WORK/runs"; echo "$2" > "$WORK/mode"
  OUT=$(printf '{"tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$WORK/$1/src/lib.rs" \
    | CFN_POST_EDIT_TIMEOUT="${3:-20}" bash "$HOOK" 2>/dev/null)
  RUNS=$(wc -l < "$WORK/runs")
}
age_pause() { # makes every pause and "already told" mark look 11 or 31 minutes older
  python3 - "$WORK/state/cargo-pause" "$1" <<'EOF'
import json, os, sys
d, minutes = sys.argv[1], int(sys.argv[2])
for n in os.listdir(d):
    p = os.path.join(d, n)
    s = json.load(open(p))
    for k in ("until", "told"):
        if s.get(k):
            s[k] -= minutes * 60000
    json.dump(s, open(p, "w"))
EOF
}

# 1. A cut-off keeps the secret warning. The key is built here: no literal in this file.
crate sec
printf 'const T: &str = "%s";\n' "npm_""$(printf 'a%.0s' $(seq 1 36))" > "$WORK/sec/src/lib.rs"
fire sec slow 6
[[ "$OUT" == *NPM_TOKEN* ]] && ok "cut-off: secret still reported" || bad "cut-off: secret lost, out='$OUT'"
[[ "$OUT" != *CARGO* ]] && ok "cut-off: not called a compile error" || bad "cut-off: out='$OUT'"
sleep 0.5
kill -0 "$(cat "$WORK/child")" 2>/dev/null && bad "cut-off: compiler child still runs" || ok "cut-off: compiler child stopped too"

# 2. Two cut-offs in a row pause the crate; another crate is not affected.
fire sec slow 6
[ "$RUNS" = 1 ] && ok "second try still runs" || bad "second try: runs=$RUNS"
fire sec slow 6
[ "$RUNS" = 0 ] && ok "third edit: paused" || bad "third edit: runs=$RUNS"
[[ "$OUT" == *NPM_TOKEN* ]] && ok "paused: secret still reported" || bad "paused: out='$OUT'"
crate other
fire other error
[ "$RUNS" = 1 ] && [[ "$OUT" == *CARGO_CHECK_FAIL* ]] \
  && ok "other crate: checked, compile error reported" || bad "other crate: runs=$RUNS out='$OUT'"

# 3. After the pause one try; a finished check clears the count.
age_pause 11
fire sec ok
[ "$RUNS" = 1 ] && ok "after the pause: tried again" || bad "after the pause: runs=$RUNS"
fire sec slow 6
fire sec ok
[ "$RUNS" = 1 ] && ok "one cut-off after a finished check does not pause" || bad "count not cleared: runs=$RUNS"

# 4. Setup problem: named as one, said once, cargo keeps being tried.
crate setup
fire setup setup
[[ "$OUT" == *CARGO_SETUP_PROBLEM* && "$OUT" == *"failed to load manifest"* && "$OUT" != *CARGO_CHECK_FAIL* ]] \
  && ok "setup problem: named as one" || bad "setup problem: out='$OUT'"
fire setup setup
[ -z "$OUT" ] && [ "$RUNS" = 1 ] && ok "setup problem: not repeated" || bad "setup repeat: runs=$RUNS out='$OUT'"
fire setup error
[[ "$OUT" == *CARGO_CHECK_FAIL* ]] && ok "compile error right after a setup problem is reported" || bad "after setup: out='$OUT'"
fire setup setup
age_pause 31
fire setup setup
[[ "$OUT" == *CARGO_SETUP_PROBLEM* ]] && ok "setup problem: said again after 30 min" || bad "setup later: out='$OUT'"

# 5. MDTWII's sched-guard refusal is silent; an unknown cargo failure is not.
crate guard
fire guard guard
[ -z "$OUT" ] && ok "sched-guard refusal: silent" || bad "sched-guard: out='$OUT'"
fire guard odd
[[ "$OUT" == *CARGO_CHECK_FAIL* ]] && ok "unknown cargo failure: still reported" || bad "odd failure: out='$OUT'"

printf '\npassed: %d   failed: %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
