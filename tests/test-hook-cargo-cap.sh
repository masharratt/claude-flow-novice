#!/usr/bin/env bash
# Post-edit hook cargo cap (MDTWII tools desk request, 2026-12-10).
# The PHASE 2.7 cargo check ran at nice 0 with no job cap; 14 lanes editing
# Rust drove the 16-core desktop to load 26-28. The check must run under
# nice 10 with CARGO_BUILD_JOBS=2 (CFN_HOOK_CARGO_JOBS overrides; a lower
# caller value is kept).
#
# Run: bash tests/test-hook-cargo-cap.sh

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PIPELINE="$REPO_ROOT/.claude/hooks/post-edit-pipeline.js"
# shellcheck source=/dev/null
. "$REPO_ROOT/.claude/cfn-scripts/lib/safe-rm.sh"
SCRATCH=$(mktemp -d /tmp/hook-cargo-cap-XXXXXX) || exit 1
trap 'cfn_safe_rm_tmp "$SCRATCH"' EXIT

PASS=0
FAIL=0
ok()  { printf '  PASS %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  FAIL %s\n' "$1"; FAIL=$((FAIL + 1)); }

# Fake cargo records the job cap and niceness it was started with.
cat > "$SCRATCH/fake-cargo" <<'EOF'
#!/usr/bin/env bash
echo "jobs=${CARGO_BUILD_JOBS:-unset} nice=$(nice)" > "$CARGO_SEEN"
exit 0
EOF
chmod +x "$SCRATCH/fake-cargo"

mkdir -p "$SCRATCH/crate/src"
printf '[package]\nname = "t"\nversion = "0.1.0"\n' > "$SCRATCH/crate/Cargo.toml"
printf 'fn main() {}\n' > "$SCRATCH/crate/src/main.rs"

run_case() { # $1 label, $2 expected line, rest = env assignments
    local label="$1" want="$2"; shift 2
    rm -f "$SCRATCH/seen"
    ( cd "$SCRATCH" && env -u CARGO_BUILD_JOBS -u CFN_HOOK_CARGO_JOBS "$@" \
        CFN_HOOK_CARGO_BIN="$SCRATCH/fake-cargo" CARGO_SEEN="$SCRATCH/seen" \
        node "$PIPELINE" "$SCRATCH/crate/src/main.rs" >/dev/null 2>&1 )
    local got
    got=$(cat "$SCRATCH/seen" 2>/dev/null || echo "fake cargo never ran")
    if [ "$got" = "$want" ]; then ok "$label ($got)"; else bad "$label: want '$want' got '$got'"; fi
}

base=$(nice)
want_nice=$((base + 10)); [ "$want_nice" -gt 19 ] && want_nice=19

run_case "default: 2 jobs at nice +10" "jobs=2 nice=$want_nice"
run_case "CFN_HOOK_CARGO_JOBS overrides" "jobs=3 nice=$want_nice" CFN_HOOK_CARGO_JOBS=3
run_case "lower caller CARGO_BUILD_JOBS kept" "jobs=1 nice=$want_nice" CARGO_BUILD_JOBS=1
run_case "higher caller CARGO_BUILD_JOBS capped" "jobs=2 nice=$want_nice" CARGO_BUILD_JOBS=8

printf '\npassed: %d   failed: %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
