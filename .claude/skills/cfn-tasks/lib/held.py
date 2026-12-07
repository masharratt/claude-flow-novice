"""The holding list: import rows that matched no task (or collided), and what to do with each.

held list | held bind <held-id> <task-id> (the held id becomes an alias) |
held create <held-id> (a task from the held record) | held drop <held-id> --reason.
Rows are never deleted: bind/create/drop set state and resolution.
"""
import json

from importer import create_from_item, evidence_time
from ledger import Refused, add_event, bind_alias, get_task, iso, validate_name, write_tx


def _row(conn, held_id):
    row = conn.execute("SELECT * FROM held_imports WHERE import_id=? AND state='held'", (held_id,)).fetchone()
    if row is None:
        raise Refused(f"no held row missing=[{held_id}]")
    return row


def _resolve(conn, held_id, state, resolution):
    conn.execute("UPDATE held_imports SET state=?, resolution=? WHERE import_id=?", (state, resolution, held_id))


def held_list(conn):
    return [dict(r) for r in conn.execute(
        "SELECT import_id, reason, source, first_at, last_at FROM held_imports WHERE state='held' ORDER BY import_id")]


def _record_id(row):
    """The id the held record carries (a held key may be <id>:dup<n>)."""
    item = json.loads(row["payload"])
    return item, str(item.get("id") or row["import_id"]).strip()


def held_bind(conn, now, held_id, task_raw):
    with write_tx(conn):
        _, alias = _record_id(_row(conn, held_id))
        validate_name("alias", alias)
        task = get_task(conn, task_raw)
        bind_alias(conn, alias, task["id"])
        _resolve(conn, held_id, "bound", task["id"])
        add_event(conn, task["id"], now, field="alias", new=alias, note=f"held bind {held_id}")
    return task["id"]


def held_create(conn, policy, repo, now, held_id, since_now=False):
    """Create the task the held record describes. Same evidence-time rule as import --seed."""
    item, raw = _record_id(_row(conn, held_id))
    since, warning = evidence_time(item, now, since_now, None)
    task_id = create_from_item(conn, policy, repo, now, raw, item, since)
    with write_tx(conn):
        _resolve(conn, held_id, "created", task_id)
    return task_id, warning


def held_drop(conn, now, held_id, reason):
    if not reason:
        raise Refused("held drop needs a reason missing=[--reason]")
    with write_tx(conn):
        _row(conn, held_id)
        _resolve(conn, held_id, "dropped", reason)
        conn.execute("UPDATE held_imports SET last_at=? WHERE import_id=?", (iso(now), held_id))
