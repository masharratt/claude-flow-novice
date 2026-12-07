"""Team status reads: built-in views, saved SELECT-only queries, and a one-screen status.

Everything here opens the ledger read-only (sqlite URI mode=ro + PRAGMA query_only),
so a saved query cannot write even if it slips past the SELECT-only check.
"""
import json
import re
import sqlite3
from urllib.parse import quote

from ledger import STAGES, TERMINAL, LedgerError, Refused, iso
from ops import all_tasks, overdue
from views import VIEWS

_READ_START = re.compile(r"^\s*(SELECT|WITH)\b", re.IGNORECASE)


def connect_ro(path, rule):
    try:
        conn = sqlite3.connect(f"file:{quote(path)}?mode=ro", uri=True)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA query_only=ON")
        conn.execute("SELECT count(*) FROM tasks").fetchone()
    except sqlite3.OperationalError as exc:
        raise LedgerError(f"ledger not found or unreadable: {path} (chosen by {rule}): {exc}") from exc
    return conn


def _strip_comments(sql):
    sql = re.sub(r"/\*.*?\*/", " ", sql, flags=re.DOTALL)
    return re.sub(r"--[^\n]*", " ", sql)


def check_select_only(name, sql):
    body = _strip_comments(sql).strip().rstrip(";").strip()
    if not _READ_START.match(body) or ";" in body:
        raise Refused(f"saved query {name} refused: SELECT-only, one statement unexpected=[{body[:60]}]")
    return body


def resolve_query(policy, name):
    if name in VIEWS:
        return VIEWS[name].strip()
    saved = (policy.get("queries") or {}).get(name)
    if saved is None:
        known = sorted(VIEWS) + sorted(policy.get("queries") or {})
        raise Refused(f"unknown query missing=[{name}] known=[{', '.join(known)}]")
    return check_select_only(name, str(saved))


def run_query(conn, policy, name):
    sql = resolve_query(policy, name)
    try:
        cur = conn.execute(sql)
    except sqlite3.OperationalError as exc:
        if "readonly" in str(exc) or "query_only" in str(exc) or "read-only" in str(exc):
            raise Refused(f"saved query {name} refused: SELECT-only (it tried to write)") from exc
        raise
    cols = [d[0] for d in cur.description or []]
    return cols, [dict(zip(cols, row)) for row in cur.fetchall()]


def render(cols, rows, as_json):
    if as_json:
        return json.dumps(rows, indent=2, default=str)
    lines = ["\t".join(cols)]
    lines += ["\t".join("-" if r[c] is None else str(r[c]) for c in cols) for r in rows]
    return "\n".join(lines)


def status(conn, now, owner=None, stage=None):
    """Counts per stage, overdue open tasks, and the given owner's open tasks (ledger clock)."""
    tasks = [t for t in all_tasks(conn) if not stage or t["stage"] == stage]
    counts = {s: sum(1 for t in tasks if t["stage"] == s) for s in STAGES}
    late = [t for t in tasks if overdue(t, now)]
    mine = [t for t in tasks if owner and t["owner"] == owner and t["stage"] not in TERMINAL]
    return {"at": iso(now), "filters": {"owner": owner, "stage": stage}, "tasks": len(tasks),
            "counts": {k: v for k, v in counts.items() if v}, "overdue": [_brief(t) for t in late],
            "mine": [_brief(t) for t in mine], "in_stage": [_brief(t) for t in tasks] if stage else []}


def _brief(t):
    return {"id": t["id"], "stage": t["stage"], "owner": t["owner"], "deadline_at": t["deadline_at"],
            "waiting_on": t["blocked_by"] if t["stage"] == "blocked" else t["owner"], "title": t["title"]}


def status_text(data):
    out = [f"cfn-tasks status at {data['at']}: tasks={data['tasks']} "
           + " ".join(f"{k}={v}" for k, v in data["counts"].items())]
    for t in data["overdue"]:
        out.append(f"OVERDUE {t['id']} stage={t['stage']} owner={t['owner'] or '-'} deadline={t['deadline_at']} "
                   f"waiting_on={t['waiting_on'] or '-'}")
    if data["filters"]["owner"]:
        out.append(f"MINE ({data['filters']['owner']}): {len(data['mine'])}")
        out += [f"  {t['id']} {t['stage']} deadline={t['deadline_at'] or '-'} {t['title'] or ''}" for t in data["mine"]]
    if data["filters"]["stage"]:
        out.append(f"STAGE {data['filters']['stage']}: {len(data['in_stage'])}")
        out += [f"  {t['id']} owner={t['owner'] or '-'} waiting_on={t['waiting_on'] or '-'} {t['title'] or ''}"
                for t in data["in_stage"]]
    return "\n".join(out)
