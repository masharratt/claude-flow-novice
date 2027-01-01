#!/usr/bin/env bash
# cfn-post-edit-check-hook — PostToolUse (Edit|Write|MultiEdit) hook.
#
# Runs post-edit-pipeline.js on the edited file automatically (it used to run
# only when an agent remembered cfn-invoke-post-edit.sh) and reports ONLY real
# findings back to the model as one hookSpecificOutput.additionalContext
# message:
#   - possible secrets (security scanner)
#   - shellcheck warning/error findings (notes and style dropped)
#   - blocking bash-validator errors
#   - cargo check failures, and once per 30 min a project cargo cannot load
# tsc/eslint/prettier are skipped (CFN_POST_EDIT_SKIP_JS_TOOLS=1): per-file tsc
# lacks the project tsconfig, so its warnings were mostly false and cost ~6s.
#
# H11 (MDTWII audit 2026-12-13, all projects): shellcheck SC2115 is a BLOCKING finding, and
# rm -rf "$VAR/..." in a .sh/.bash file with no earlier non-empty / under-/tmp check of VAR is
# blocking too (11-23: a test ran rm -rf /home /tmp). Blocking = {"decision":"block","reason":...}
# JSON on stdout; the file is already written, the model is told to fix it.
#
# Silent when clean. Always exits 0 (blocking is JSON feedback, not an exit code). The pipeline runs with
# cwd in a state dir so its .artifacts/ log never lands in the edited project.
# Env: CFN_POST_EDIT_STATE_DIR (default ~/.claude/cfn-data/post-edit),
#      CFN_POST_EDIT_TIMEOUT seconds (default 20). The cargo check gets 4 s less, so a slow
#      compile never costs the other findings; a crate that is cut off twice rests 10 minutes.
# Tests: tests/test-post-edit-check-hook.sh, tests/test-hook-cargo-trim.sh
set -uo pipefail

command -v jq >/dev/null 2>&1 || exit 0
command -v node >/dev/null 2>&1 || exit 0

HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PIPELINE="$HOOK_DIR/post-edit-pipeline.js"
[ -f "$PIPELINE" ] || exit 0

INPUT=$(cat 2>/dev/null) || exit 0
TOOL=$(printf '%s' "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null)
case "$TOOL" in Edit|Write|MultiEdit) ;; *) exit 0 ;; esac
FILE=$(printf '%s' "$INPUT" | jq -r '.tool_input.file_path // empty' 2>/dev/null)
[ -n "$FILE" ] && [ -f "$FILE" ] || exit 0

case "$FILE" in
  */node_modules/*|*/.git/*|*/dist/*|*/build/*|*/target/*|*/.backups/*|*/.artifacts/*) exit 0 ;;
esac
case "$FILE" in
  *.ts|*.tsx|*.js|*.jsx|*.mjs|*.cjs|*.json|*.md|*.sh|*.bash|*.py|*.rs) ;;
  *) exit 0 ;;
esac

STATE="${CFN_POST_EDIT_STATE_DIR:-$HOME/.claude/cfn-data/post-edit}"
mkdir -p "$STATE" 2>/dev/null || exit 0
OUT_FILE=$(mktemp "$STATE/run.XXXXXX" 2>/dev/null) || exit 0
trap 'rm -f "$OUT_FILE"' EXIT

LIMIT="${CFN_POST_EDIT_TIMEOUT:-20}"
[[ "$LIMIT" =~ ^[0-9]+$ ]] || LIMIT=20
CARGO_DEADLINE=$((LIMIT > 5 ? LIMIT - 4 : 1))
(cd "$STATE" && CFN_POST_EDIT_SKIP_JS_TOOLS=1 \
  CFN_HOOK_CARGO_DEADLINE="$CARGO_DEADLINE" CFN_HOOK_CARGO_STATE_DIR="$STATE/cargo-pause" \
  timeout "$LIMIT" node "$PIPELINE" "$FILE" >"$OUT_FILE" 2>/dev/null) || true

# shellcheck disable=SC2016  # the python source is single-quoted on purpose
python3 -c '
import json, re, sys
RM_RE = re.compile(r"\brm\s+(?:-[A-Za-z]*[rR][A-Za-z]*|--recursive)\b")
VAR_PATH_RE = re.compile(r"[\"\x27]?\$(?:\{([A-Za-z_]\w*)(:[-=+?][^}]*)?\}|([A-Za-z_]\w*))/")
def unguarded_rm_findings(path):
    """H11: recursive delete of "$VAR/..." with no earlier non-empty / under-/tmp check of VAR."""
    try:
        lines = open(path, encoding="utf-8", errors="replace").read().splitlines()
    except Exception:
        return []
    out = []
    for n, line in enumerate(lines):
        code = line.split("#", 1)[0] if not re.search(r"[\"\x27].*#.*[\"\x27]", line) else line
        if not RM_RE.search(code):
            continue
        for m in VAR_PATH_RE.finditer(code[RM_RE.search(code).end():]):
            var = m.group(1) or m.group(3)
            mod = m.group(2) or ""
            if mod.startswith(":?") or mod.startswith("?"):
                continue
            esc = re.escape(var)
            guarded = False
            for prev in lines[:n]:
                p = prev.strip()
                if p.startswith("#"):
                    continue
                if re.search(r"\$\{" + esc + r":\?", p):
                    guarded = True
                elif re.search(r"(-n|-z)\s+[\"\x27]?\$\{?" + esc + r"\b", p) or re.search(r"case\s+[\"\x27]?\$\{?" + esc + r"\b", p):
                    guarded = True
                elif re.match(r"^(?:local\s+|readonly\s+|export\s+)?" + esc + r"=[\"\x27]?(?:/tmp/|\$\{TMPDIR:-/tmp\}/)", p):
                    guarded = True
                if guarded:
                    break
            if not guarded:
                out.append("H11 %s:%d recursive delete of $%s/... with no earlier non-empty / under-/tmp check of %s" % (path.split("/")[-1], n + 1, var, var))
    return out
path, out_file = sys.argv[1], sys.argv[2]
NOT_SECRETS = {"SQL_INJECTION", "XSS_VULNERABILITY", "INSECURE_DEPENDENCIES", "FILE_NOT_FOUND"}
items = []
try:
    lines = open(out_file, encoding="utf-8", errors="replace").read().splitlines()
except Exception:
    sys.exit(0)
for line in lines:
    try:
        d = json.loads(line)
    except Exception:
        continue
    st = d.get("status")
    if st in ("VALIDATOR_ERROR", "CARGO_CHECK_FAIL", "CARGO_SETUP_PROBLEM"):
        items.append((st + ": " + str(d.get("message") or ""))[:200])
    sec = d.get("security")
    if isinstance(sec, dict) and sec.get("passed") is False:
        # The scanner also flags SQL strings, innerHTML/eval and any versioned
        # package.json; those are not secrets and were pure noise here.
        kinds = [k for k in (sec.get("issues") or []) if k not in NOT_SECRETS]
        if kinds:
            items.append("possible secret (" + ", ".join(kinds) + "): remove it, load from env instead")
    sc = d.get("shellcheck")
    if isinstance(sc, dict):
        for f in sc.get("findings") or []:
            if re.search(r": (warning|error): ", f):
                items.append("shellcheck " + f.split("/")[-1][:200])
blocking = []
if path.endswith((".sh", ".bash")):
    blocking += unguarded_rm_findings(path)
seen, uniq = set(), []
for i in items:
    if i not in seen:
        seen.add(i); uniq.append(i)
# H11: SC2115 (rm -rf "$var/"* with an unset var) is blocking.
blocking += [i for i in uniq if "[SC2115]" in i]
uniq = [i for i in uniq if "[SC2115]" not in i]
if not uniq and not blocking:
    sys.exit(0)
if blocking:
    msg = ("H11 BLOCKING in " + path + " (an empty variable here deletes the wrong tree; incident 11-23: a test ran rm -rf /home /tmp):\n"
           + "\n".join("- " + i for i in blocking[:10])
           + "\nFix: check the variable is non-empty and under /tmp before the rm, or use \"${VAR:?}/...\"."
           + ("\nOther findings:\n" + "\n".join("- " + i for i in uniq[:10]) if uniq else ""))
    print(json.dumps({"decision": "block", "reason": msg}))
    sys.exit(0)
msg = "post-edit check for " + path + ":\n" + "\n".join("- " + i for i in uniq[:10])
print(json.dumps({"hookSpecificOutput": {"hookEventName": "PostToolUse", "additionalContext": msg}}))
' "$FILE" "$OUT_FILE" 2>/dev/null || true

exit 0
