#!/usr/bin/env bash
# cfn-unscoped-delete-guard.sh - PreToolUse (Bash|Edit|Write|MultiEdit).
#
# Enforces the core Test Database Safety rule with code instead of prose:
#   - Bash running a DB client (psql, sqlite3, mysql, supabase, ...) with a
#     DELETE that has no WHERE (or WHERE 1=1 / WHERE true): BLOCK (exit 2).
#     TRUNCATE/DROP in Bash is already handled by cfn-careful-guard.sh.
#   - Edit/Write/MultiEdit of TEST code adding an unscoped DELETE, a TRUNCATE,
#     or an ORM wipe (deleteMany() / deleteMany({}) / .truncate()): BLOCK.
#   - The same in non-test code: allow with a warning (purge jobs exist).
#   - Codex apply_patch (tool_input.command = patch text): each added or
#     updated file is judged like an Edit (+ lines new, - lines old).
# Added 2026-12-04 because glm lanes sometimes run outside the zai-fence
# sandbox and weaker models skip prose rules.
#
# Override: the USER starts the session with CFN_ALLOW_UNSCOPED_DELETE=1, or
# runs the command themselves. A model cannot set it: hooks read the session
# env, not the command line.
# Fail-open: python3 missing or a malformed payload -> exit 0.
set -uo pipefail

INPUT=$(cat)   # always drain the payload first, even on the early exits below
[ "${CFN_ALLOW_UNSCOPED_DELETE:-}" = "1" ] && exit 0
command -v python3 >/dev/null 2>&1 || exit 0
printf '%s' "$INPUT" | python3 -c '
import json, re, sys

try:
    d = json.loads(sys.stdin.read())
except Exception:
    sys.exit(0)
tool = d.get("tool_name") or ""
ti = d.get("tool_input") or {}
if not isinstance(ti, dict):
    sys.exit(0)

# Upper-case DELETE FROM is SQL; lower-case only counts on a line that looks
# like a query call, so English ("delete from Redis") passes.
# Identifier: optional opening quote then [\w.]+; never swallow a closing
# string quote, or the statement slice runs past the end of the string.
DELETE_UP_RE = re.compile(r"\bDELETE\s+FROM\s+[\"`]?[\w.]+")
DELETE_ANY_RE = re.compile(r"\bdelete\s+from\s+[\"`]?[\w.]+", re.I)
SQL_CALL_RE = re.compile(r"\b(query|execute|exec|executemany|run|prepare|raw|sql|psql|sqlite3|mysql)\b|[;`]", re.I)
WHERE_RE = re.compile(r"\bwhere\b", re.I)
FAKE_WHERE_RE = re.compile(r"\bwhere\s+(1\s*=\s*1|true)\b", re.I)
# TRUNCATE TABLE x (any case) or upper-case TRUNCATE x; never the English word or truncate().
TRUNCATE_RE = re.compile(r"\bTRUNCATE\s+(ONLY\s+)?(?!TABLE\b)[\"`]?[a-z_][\w.]*")
TRUNCATE_TABLE_RE = re.compile(r"\btruncate\s+table\s+[\"`]?[\w.]+", re.I)
ORM_WIPE_RE = re.compile(r"\bdeleteMany\s*\(\s*(\{\s*\})?\s*\)|\.truncate\s*\(\s*\)")
DB_CLIENT_RE = re.compile(r"\b(psql|pgcli|sqlite3|mysql|mariadb|supabase|duckdb|cockroach|clickhouse(-client)?|usql)\b")

def unscoped_deletes(text):
    """Return DELETE statements with no real WHERE. A statement ends at ; or a quote."""
    hits = []
    for m in DELETE_ANY_RE.finditer(text):
        if not DELETE_UP_RE.match(text, m.start()):
            line_start = text.rfind("\n", 0, m.start()) + 1
            line_end = text.find("\n", m.end())
            line = text[line_start:line_end if line_end != -1 else len(text)]
            if not SQL_CALL_RE.search(line):
                continue
        rest = text[m.end():]
        end = re.search(r"[;\x27\"`]", rest)
        stmt = m.group(0) + (rest[:end.start()] if end else rest[:400])
        if not WHERE_RE.search(stmt) or FAKE_WHERE_RE.search(stmt):
            hits.append(" ".join(stmt.split())[:120])
    return hits

def block(msg):
    sys.stderr.write(msg + "\n")
    sys.exit(2)

if tool == "Bash":
    cmd = ti.get("command") or ""
    if not DB_CLIENT_RE.search(cmd):
        sys.exit(0)
    hits = unscoped_deletes(cmd)
    if hits:
        block("BLOCKED: unscoped DELETE (no WHERE, or WHERE 1=1/true): %s\n"
              "Assume the database is production. Scope the DELETE to rows this task created "
              "(test markers such as test-%%, example.com, synthetic ids). If wiping the table is "
              "truly intended, stop and ask the user to run it themselves." % hits[0])
    sys.exit(0)

def wipes(t):
    out = unscoped_deletes(t)
    out += [" ".join(m.group(0).split()) for m in TRUNCATE_TABLE_RE.finditer(t)]
    out += [" ".join(m.group(0).split()) for m in TRUNCATE_RE.finditer(t)]
    out += [m.group(0) for m in ORM_WIPE_RE.finditer(t)]
    return out

def judge(path, text, before):
    """Wipes this change ADDS to one file: ("block", msg), ("warn", msg) or None.
    What the old text or the file on disk already held passes, so rewriting a
    legacy file is not blocked."""
    p = path.replace("\\", "/").lower()
    name = p.rsplit("/", 1)[-1]
    if re.search(r"\.(md|txt|rst|log|csv)$", name):
        return None   # notes and reports, not code
    old = {}
    for w in wipes(before):
        old[w] = old.get(w, 0) + 1
    found = []
    for w in wipes(text):
        if old.get(w, 0) > 0:
            old[w] -= 1
        else:
            found.append(w)
    if not found:
        return None
    is_test = bool(
        re.search(r"(^|/)(tests?|__tests__|specs?|e2e|fixtures?|testdata|test-utils)/", p)
        or re.search(r"\.(test|spec)\.[a-z0-9]+$", name)
        or re.match(r"(test_.*|.*_test|.*_spec|conftest)\.[a-z0-9]+$", name)
        or "teardown" in name
    )
    if is_test:
        return ("block", "BLOCKED: unscoped data wipe in test code (%s): %s\n"
                "Test databases are not isolated. Every DELETE needs a WHERE that targets rows the "
                "test created (test-%% markers, example.com, synthetic ids); no TRUNCATE, no "
                "deleteMany({}). See ~/.claude/references/test-db-safety.md." % (path, found[0]))
    return ("warn", "WARNING: unscoped data wipe in %s: %s. Make sure this is meant to remove every row; "
            "it is blocked in test code." % (path, found[0]))

def patch_files(patch):
    """Codex apply_patch text -> [(path, added text, removed text)] for added and updated files."""
    files, cur = [], None
    for line in patch.split("\n"):
        m = re.match(r"\*\*\* (Add|Update|Delete) File: (.+)$", line)
        if m:
            cur = None if m.group(1) == "Delete" else [m.group(2).strip(), [], []]
            if cur:
                files.append(cur)
            continue
        if cur is None or line.startswith("*** "):
            continue
        if line.startswith("+"):
            cur[1].append(line[1:])
        elif line.startswith("-"):
            cur[2].append(line[1:])
    return [(f[0], "\n".join(f[1]), "\n".join(f[2])) for f in files]

if tool == "apply_patch":
    patch = ti.get("command") or ti.get("input") or ""
    changes = patch_files(patch) if isinstance(patch, str) else []
elif tool in ("Edit", "Write", "MultiEdit"):
    path = ti.get("file_path") or ti.get("path") or ""
    if tool == "Write":
        texts = [ti.get("content") or ""]
    elif tool == "Edit":
        texts = [ti.get("new_string") or ""]
    else:
        texts = [(e or {}).get("new_string") or "" for e in (ti.get("edits") or []) if isinstance(e, dict)]
    text = "\n".join(t for t in texts if isinstance(t, str))
    before = ""
    if tool == "Edit":
        before = ti.get("old_string") or ""
    elif tool == "MultiEdit":
        before = "\n".join((e or {}).get("old_string") or "" for e in (ti.get("edits") or []) if isinstance(e, dict))
    if tool in ("Write", "MultiEdit") and path:
        try:
            with open(path, errors="ignore") as fh:
                before += "\n" + fh.read()
        except OSError:
            pass
    changes = [(path, text, before)]
else:
    sys.exit(0)

warnings = []
for path, text, before in changes:
    verdict = judge(path, text, before)
    if verdict and verdict[0] == "block":
        block(verdict[1])
    if verdict:
        warnings.append(verdict[1])
for w in warnings:
    print(w)
sys.exit(0)
'
