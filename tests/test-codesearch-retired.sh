#!/usr/bin/env bash
# tests/test-codesearch-retired.sh
# Code search was retired on 2026-12-01 (unused; its hourly indexing loaded the work server).
# ~28 repos still call the shared post-commit re-index script by path from their git hooks, so
# that script must do nothing unless re-enabled on purpose, and the global guide must not
# tell agents to use code search.
set -u
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=test-utils.sh
source "$REPO_ROOT/tests/test-utils.sh"
# shellcheck source=/dev/null
source "$REPO_ROOT/.claude/cfn-scripts/lib/safe-rm.sh"

HOOK="$REPO_ROOT/.claude/hooks/cfn-post-commit-codesearch-index.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/cs-retired.XXXXXX") || exit 1
T=$(cd -P "$T" && pwd -P)
trap 'cfn_safe_rm_tmp "$T"' EXIT

# A fake indexer that records any call, under a fake HOME, inside a throwaway git repo.
mkdir -p "$T/home/.local/bin" "$T/repo"
printf '#!/usr/bin/env bash\necho "$*" >> "%s/indexer-calls"\n' "$T" > "$T/home/.local/bin/local-codesearch"
chmod +x "$T/home/.local/bin/local-codesearch"
# The live script indexes only when an index database exists and the commit changed a code file.
mkdir -p "$T/home/.local/share/codesearch"; : > "$T/home/.local/share/codesearch/index_v2.db"
gc() { git -C "$T/repo" -c user.email=t@t -c user.name=t "$@"; }
gc init -q && gc commit -q --allow-empty -m init     # the script diffs against the parent commit
mkdir -p "$T/repo/src"   # it skips files at the repo root
echo 'echo hi' > "$T/repo/src/a.sh" && gc add src/a.sh && gc commit -q -m "add src/a.sh"

(cd "$T/repo" && HOME="$T/home" bash "$HOOK" </dev/null >/dev/null 2>&1); rc=$?
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$T/indexer-calls" ] && break; sleep 0.5; done   # its worker runs in the background
assert_equals "0" "$rc" "post-commit hook exits 0 (never fails a commit)"
assert_equals "no" "$([ -s "$T/indexer-calls" ] && echo yes || echo no)" "post-commit hook starts no indexer"

GUIDE="$(cat "$REPO_ROOT/.claude/global/CLAUDE.md")"
assert_not_contains "$GUIDE" "codebase-search" "global guide has no code-search rule"
PRELUDE="$(cat "$REPO_ROOT/.claude/agents/cfn-dev-team/_shared/agent-prelude.md")"
assert_not_contains "$PRELUDE" "codebase-search" "agent prelude has no code-search rule"

print_test_summary
