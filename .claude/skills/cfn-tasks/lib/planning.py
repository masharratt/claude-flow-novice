"""Planning fields, refs with history, evidence-only events, and the Gantt export.

Planning fields (G1): group, plan_start, plan_end, estimate (minutes), notes, attrs (JSON object).
Refs (G4): tasks.refs holds the current value per key; ref_history keeps every value a key had,
so a task can carry many lanes over time.
"""
import json
import re

from ledger import TERMINAL, Refused, actor, add_event, get_task, iso, parse_time, task_dict, validate_name, write_tx
from policy import stage_conf

# user-facing name -> column
PLAN_FIELDS = {"group": "grp", "plan_start": "plan_start", "plan_end": "plan_end", "estimate": "estimate",
               "notes": "notes", "attrs": "attrs"}
GANTT_KEYS = ("id", "title", "group", "stage", "owner", "plan_start", "plan_end", "estimate", "deps", "notes",
              "attrs", "overdue_min")


def kv_pairs(pairs, what="k=v"):
    out = {}
    for pair in pairs or []:
        if "=" not in pair:
            raise Refused(f"{what} takes k=v missing=[= in {pair}]")
        key, value = pair.split("=", 1)
        out[key] = value
    return out


def _attrs(value):
    if isinstance(value, dict):
        return value
    try:
        data = json.loads(value)
    except (TypeError, ValueError) as exc:
        raise Refused(f"attrs must be a JSON object unexpected=[{value}]") from exc
    if not isinstance(data, dict):
        raise Refused(f"attrs must be a JSON object unexpected=[{value}]")
    return data


def plan_values(fields, current_attrs=None):
    """Validate user planning fields -> {column: stored value}. attrs.<k>=v merges one attrs key."""
    out = {}
    attrs = dict(current_attrs or {})
    attrs_touched = False
    for key, value in fields.items():
        if key.startswith("attrs."):
            sub = key[len("attrs."):]
            if not sub:
                raise Refused(f"unknown field unexpected=[{key}]")
            if value in (None, ""):
                attrs.pop(sub, None)
            else:
                attrs[sub] = value
            attrs_touched = True
            continue
        if key not in PLAN_FIELDS:
            raise Refused(f"unknown field unexpected=[{key}] allowed=[{', '.join(PLAN_FIELDS)}, attrs.<k>]")
        empty = value is None or value == ""
        if key == "attrs":
            attrs = {} if empty else _attrs(value)
            attrs_touched = True
        elif empty:
            out[PLAN_FIELDS[key]] = None
        elif key in ("plan_start", "plan_end"):
            try:
                out[key] = iso(parse_time(value))
            except (TypeError, ValueError) as exc:
                raise Refused(f"bad {key} unexpected=[{value}] (ISO date/time or epoch)") from exc
        elif key == "estimate":
            try:
                minutes = int(value)
            except (TypeError, ValueError) as exc:
                raise Refused(f"estimate is whole minutes unexpected=[{value}]") from exc
            if minutes < 0:
                raise Refused(f"estimate is whole minutes unexpected=[{value}]")
            out["estimate"] = minutes
        elif key == "group":
            out["grp"] = validate_name("group", value)
        else:
            out["notes"] = str(value)
    if attrs_touched:
        if "candidate" in attrs and not valid_sha(attrs["candidate"]):
            raise Refused(f"attrs.candidate must be a 7-40 hex sha unexpected=[{attrs['candidate']}]")
        out["attrs"] = json.dumps(attrs, sort_keys=True)
    return out


def check_window(start, end):
    if start and end and parse_time(end) < parse_time(start):
        raise Refused(f"plan_end before plan_start unexpected=[{end} < {start}]")


def pick_plan(item):
    """Planning fields present in an import record."""
    return {k: item[k] for k in PLAN_FIELDS if k in item}


def update_plan(conn, task, fields, now):
    """Inside an open tx: write changed planning fields, one event per changed field."""
    values = plan_values(fields, task["attrs"])
    current = {"grp": task["group"], "plan_start": task.get("plan_start"), "plan_end": task.get("plan_end"),
               "estimate": task.get("estimate"), "notes": task.get("notes"),
               "attrs": json.dumps(task["attrs"], sort_keys=True)}
    check_window(values.get("plan_start", current["plan_start"]), values.get("plan_end", current["plan_end"]))
    changed = False
    for column, new in values.items():
        if new == current[column]:
            continue
        name = next(k for k, c in PLAN_FIELDS.items() if c == column)
        conn.execute(f"UPDATE tasks SET {column}=?, updated_at=? WHERE id=?", (new, iso(now), task["id"]))
        add_event(conn, task["id"], now, field=name, old=current[column], new=new)
        changed = True
    return changed


SHA_RE = re.compile(r"[0-9a-fA-F]{7,40}")


def valid_sha(value):
    return bool(SHA_RE.fullmatch(str(value or "")))


def validate_refs(refs):
    """Ref keys/values are inert names; refs.sha must be 7-40 hex before any git command sees it."""
    for key, value in (refs or {}).items():
        validate_name("ref key", key)
        validate_name(f"ref {key}", value)
        if key == "sha" and not valid_sha(value):
            raise Refused(f"refs.sha must be 7-40 hex unexpected=[{value}]")
    return refs or {}


def record_refs(conn, task_id, refs, now):
    """ref_history rows for refs a task gets (add, or a changed key)."""
    for key, value in sorted(refs.items()):
        conn.execute("INSERT INTO ref_history(task_id, key, value, at, actor) VALUES(?,?,?,?,?)",
                     (task_id, key, value, iso(now), actor()))


def update_refs(conn, task, refs, now):
    """Inside an open tx: merge refs; history row + event per changed key."""
    refs = validate_refs(refs)
    changed = {k: v for k, v in refs.items() if task["refs"].get(k) != v}
    if not changed:
        return False
    merged = {**task["refs"], **changed}
    conn.execute("UPDATE tasks SET refs=?, updated_at=? WHERE id=?",
                 (json.dumps(merged, sort_keys=True), iso(now), task["id"]))
    record_refs(conn, task["id"], changed, now)
    for key, value in sorted(changed.items()):
        add_event(conn, task["id"], now, field=f"refs.{key}", old=task["refs"].get(key), new=value)
    task["refs"] = merged
    return True


def set_fields(conn, now, raw, fields, refs):
    """The `set` verb: planning fields and refs, one transaction."""
    if not fields and not refs:
        raise Refused("set needs k=v or --ref missing=[k=v]")
    with write_tx(conn):
        task = task_dict(get_task(conn, raw))
        changed = update_plan(conn, task, fields, now) if fields else False
        changed |= update_refs(conn, task, refs, now) if refs else False
    return task["id"], changed


def evidence(conn, policy, now, raw, pairs):
    """Append an evidence-only event. Never moves or closes a task.

    review_started on a review task switches its deadline to review.sla_verdict (G12).
    """
    if not pairs:
        raise Refused("evidence needs k=v pairs missing=[k=v]")
    with write_tx(conn):
        task = task_dict(get_task(conn, raw))
        add_event(conn, task["id"], now, field="evidence", evidence=pairs)
        verdict = stage_conf(policy, "review").get("sla_verdict")
        if "review_started" in pairs and task["stage"] == "review" and verdict is not None:
            new = iso(now + int(verdict) * 60)
            if new != task["deadline_at"]:
                conn.execute("UPDATE tasks SET deadline_at=?, updated_at=? WHERE id=?", (new, iso(now), task["id"]))
                add_event(conn, task["id"], now, field="deadline_at", old=task["deadline_at"], new=new,
                          note="review started: sla_verdict")
    return task["id"]


def ref_history(conn, task_id):
    return [dict(r) for r in conn.execute("SELECT key, value, at, actor FROM ref_history WHERE task_id=? ORDER BY rowid",
                                          (task_id,))]


def gantt_rows(tasks, now):
    """Rows for a Gantt view, sorted by group then plan_start (unplanned last)."""
    rows = []
    for t in tasks:
        end = parse_time(t.get("plan_end"))
        if end is None:
            overdue = None
        elif t["stage"] in TERMINAL:
            overdue = 0
        else:
            overdue = max(0, (now - end) // 60)
        row = {k: t.get(k) for k in GANTT_KEYS}
        row["overdue_min"] = overdue
        rows.append(row)
    rows.sort(key=lambda r: (r["group"] is None, r["group"] or "", r["plan_start"] is None, r["plan_start"] or "",
                             r["id"]))
    return rows
