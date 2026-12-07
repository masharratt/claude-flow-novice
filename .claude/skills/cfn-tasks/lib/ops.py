"""Ledger writes (the single writer): add, move, assign, note, snooze, import; and reads."""
import json
import os

import probes
from landprobe import NAME as LAND_PROBE, ProbeFailure
from ledger import (STAGES, TERMINAL, Refused, add_event, bind_alias, get_task, iso, normalise,
                    parse_time, resolve, task_dict, validate_name, write_tx)
from policy import stage_conf


# ------------------------------------------------------------------ helpers
def _check_stage(policy, stage):
    if stage not in STAGES:
        raise Refused(f"unknown stage unexpected=[{stage}] allowed=[{', '.join(STAGES)}]")
    if stage in policy["disabled_stages"]:
        raise Refused(f"stage disabled by policy unexpected=[{stage}]")


def land_proof(repo, policy, task):
    """Run the land probe now; return its facts or raise Refused naming the failed check."""
    try:
        facts = probes.run(LAND_PROBE, repo, policy, [task]).get(task["id"]) or {}
    except ProbeFailure as exc:
        raise Refused(f"move to landed refused: check={LAND_PROBE} probe failed: {exc}") from exc
    if facts.get("error"):
        raise Refused(f"move to landed refused: check={LAND_PROBE} probe failed: {facts['error']}")
    if facts.get("landed") is not True:
        missing = ", ".join(facts.get("missing") or ["landed=true"])
        raise Refused(f"move to landed refused: check={LAND_PROBE} failed missing=[{missing}]")
    return facts


def stage_fields(policy, stage, since, owner, fallback, until=None):
    """Owner, fallback and deadline a task gets on entering a stage."""
    conf = stage_conf(policy, stage)
    owner = conf.get("owner_role") or owner
    fallback = conf.get("fallback_role") or fallback
    if stage in ("blocked", "parked"):
        deadline = until
    elif conf.get("sla_minutes") is not None:
        deadline = since + int(conf["sla_minutes"]) * 60
    else:
        deadline = None
    return owner, fallback, deadline


def _stage_seq(conn, task_id):
    row = conn.execute("SELECT max(seq) FROM events WHERE task_id=? AND field IN ('created','stage')",
                       (task_id,)).fetchone()
    return row[0] or 0


def raise_alert(conn, task, key, now, level=1):
    conn.execute("INSERT OR IGNORE INTO alerts(task_id, stage, level, key, first_at, last_at, count)"
                 " VALUES(?,?,?,?,?,?,1)", (task["id"], task["stage"], level, key, iso(now), iso(now)))


# ------------------------------------------------------------------ add
def add(conn, policy, repo, now, *, task_id, title, stage="planned", owner=None, refs=None, aliases=(),
        deps=(), project=None, stage_since=None, until=None, reason=None):
    _check_stage(policy, stage)
    validate_name("task id", task_id)
    for name in (*aliases, *deps):
        validate_name("alias/dep", name)
    if owner is not None:
        validate_name("owner", owner)
    if stage == "dropped" and not reason:
        raise Refused("drop needs a reason missing=[--reason]")
    since = parse_time(stage_since) if stage_since is not None else now
    refs = refs or {}
    evidence = None
    if stage == "landed":
        evidence = land_proof(repo, policy, {"id": task_id, "refs": refs})
    owner, fallback, deadline = stage_fields(policy, stage, since, owner, None, parse_time(until))
    with write_tx(conn):
        existing = resolve(conn, task_id)
        if existing:
            raise Refused(f"task exists unexpected=[{task_id} -> {existing}]")
        for alias in (task_id, *aliases):
            bind_alias(conn, alias, task_id)
        conn.execute(
            "INSERT INTO tasks(id, project, title, kind, stage, owner, fallback, stage_since, deadline_at,"
            " reason, until_at, deps, refs, created_at, updated_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            (task_id, project, title, "task", stage, owner, fallback, iso(since),
             iso(deadline) if deadline else None, reason, iso(parse_time(until)) if until else None,
             json.dumps(list(deps)), json.dumps(refs, sort_keys=True), iso(now), iso(now)))
        add_event(conn, task_id, now, to_stage=stage, field="created", new=title, evidence=evidence)
    return task_id


# ------------------------------------------------------------------ move
def move(conn, policy, repo, now, raw, stage, *, evidence=None, reason=None, until=None, blocked_by=()):
    _check_stage(policy, stage)
    task = task_dict(get_task(conn, raw))
    if task["stage"] == stage:
        return False
    if task["stage"] in TERMINAL:
        raise Refused(f"move refused: {task['id']} is terminal unexpected=[{task['stage']} -> {stage}]")
    if stage == "dropped" and not reason:
        raise Refused("drop needs a reason missing=[--reason]")
    if stage in ("blocked", "parked") and (not reason or not until):
        missing = [flag for flag, val in (("--reason", reason), ("--until", until)) if not val]
        raise Refused(f"{stage} needs a reason and an until missing=[{', '.join(missing)}]")
    for dep in blocked_by:
        validate_name("blocked-by id", dep)
    if stage == "blocked" and not blocked_by:
        raise Refused("blocked needs the blocking task ids missing=[--blocked-by]")
    proof = dict(evidence or {})
    if stage == "landed":
        proof.update(land_proof(repo, policy, task))
    with write_tx(conn):
        current = task_dict(get_task(conn, task["id"]))
        if current["stage"] != task["stage"]:
            raise Refused(f"move refused: stage changed underneath unexpected=[{current['stage']}]")
        apply_stage(conn, policy, current, stage, now, evidence=proof or None, reason=reason,
                    until=parse_time(until), blocked_by=blocked_by)
    return True


def apply_stage(conn, policy, task, stage, now, *, evidence=None, reason=None, until=None, blocked_by=(),
                who=None, note=None):
    """Write a stage change inside an open transaction (shared by move and the reconciler)."""
    owner, fallback, deadline = stage_fields(policy, stage, now, task["owner"], task["fallback"], until)
    deps = sorted(set(task["deps"]) | set(blocked_by))
    conn.execute(
        "UPDATE tasks SET stage=?, owner=?, fallback=?, stage_since=?, deadline_at=?, next_check_at=NULL,"
        " reason=?, until_at=?, deps=?, updated_at=? WHERE id=?",
        (stage, owner, fallback, iso(now), iso(deadline) if deadline else None, reason,
         iso(until) if until else None, json.dumps(deps), iso(now), task["id"]))
    add_event(conn, task["id"], now, from_stage=task["stage"], to_stage=stage, field="stage",
              old=task["stage"], new=stage, evidence=evidence, note=note or reason, who=who)


# ------------------------------------------------------------------ assign / note / snooze
def assign(conn, policy, now, raw, owner, deadline=None):
    validate_name("owner", owner)
    with write_tx(conn):
        task = task_dict(get_task(conn, raw))
        if task["stage"] in TERMINAL:
            raise Refused(f"assign refused: {task['id']} is terminal unexpected=[{task['stage']}]")
        changed = False
        if owner != task["owner"]:
            conn.execute("UPDATE tasks SET owner=?, updated_at=? WHERE id=?", (owner, iso(now), task["id"]))
            add_event(conn, task["id"], now, field="owner", old=task["owner"], new=owner)
            changed = True
        if deadline is not None:
            new = iso(parse_time(deadline))
            if new != task["deadline_at"]:
                conn.execute("UPDATE tasks SET deadline_at=?, updated_at=? WHERE id=?", (new, iso(now), task["id"]))
                add_event(conn, task["id"], now, field="deadline_at", old=task["deadline_at"], new=new)
                changed = True
    return changed


def rename_owner(conn, now, old, new):
    """Bulk-rename an owner/fallback across open tasks; one event per changed field."""
    validate_name("owner", new)
    changed = []
    with write_tx(conn):
        rows = conn.execute("SELECT * FROM tasks WHERE (owner=? OR fallback=?) AND stage NOT IN (?, ?) ORDER BY id",
                            (old, old, *TERMINAL)).fetchall()
        for row in rows:
            for field in ("owner", "fallback"):
                if row[field] == old:
                    conn.execute(f"UPDATE tasks SET {field}=?, updated_at=? WHERE id=?", (new, iso(now), row["id"]))
                    add_event(conn, row["id"], now, field=field, old=old, new=new, note="owner rename")
                    changed.append(f"{row['id']}.{field}")
    if not changed:
        raise Refused(f"no open task owned by it missing=[{old}]")
    return changed


def note(conn, now, raw, text):
    """A note is a reply: it is recorded and never moves or closes anything."""
    with write_tx(conn):
        task = get_task(conn, raw)
        add_event(conn, task["id"], now, field="note", note=text)


def snooze(conn, policy, now, raw, until, reason=None):
    """Push next_check back; at most snooze_cap_per_stage times per stage, then refuse + alert."""
    cap = int(policy["snooze_cap_per_stage"])
    with write_tx(conn):
        task = task_dict(get_task(conn, raw))
        if task["stage"] in TERMINAL:
            raise Refused(f"snooze refused: {task['id']} is terminal unexpected=[{task['stage']}]")
        used = conn.execute("SELECT count(*) FROM events WHERE task_id=? AND field='next_check_at' AND seq>?",
                            (task["id"], _stage_seq(conn, task["id"]))).fetchone()[0]
        if used >= cap:
            raise_alert(conn, task, f"snooze-cap|{task['owner']}|{task['deadline_at']}", now)
            refused = True
        else:
            new = iso(until)
            conn.execute("UPDATE tasks SET next_check_at=?, updated_at=? WHERE id=?", (new, iso(now), task["id"]))
            add_event(conn, task["id"], now, field="next_check_at", old=task["next_check_at"], new=new, note=reason)
            refused = False
    if refused:
        raise Refused(f"snooze cap reached for {task['id']} in stage {task['stage']}: "
                      f"unexpected=[snooze {used + 1} of {cap}] (alert raised)")
    return used + 1


# ------------------------------------------------------------------ import
def evidence_time(item, now, since_now, base_dir):
    """stage_since for a seeded record: given, or a file's mtime, or (only with --since-now) now.

    Seeding with "now" hid every breach in the MDTWII dry trial, so it is opt-in and warned.
    Returns (epoch, warning or None); raises Refused.
    """
    if item.get("stage_since") not in (None, ""):
        try:
            return parse_time(item["stage_since"]), None
        except ValueError as exc:
            raise Refused(f"bad stage_since unexpected=[{item['stage_since']}]") from exc
    source = item.get("stage_since_from")
    if source is not None:
        path = source.get("file") if isinstance(source, dict) else None
        if not path:
            raise Refused("stage_since_from needs a file missing=[stage_since_from.file]")
        path = path if os.path.isabs(path) else os.path.join(base_dir or os.getcwd(), path)
        if not os.path.exists(path):
            raise Refused(f"evidence file not found missing=[{path}]")
        return int(os.path.getmtime(path)), None
    if since_now:
        return now, f"WARN {item.get('id')} stage_since absent, using now (--since-now)"
    raise Refused("no evidence time missing=[stage_since or stage_since_from] (or pass --since-now)")


def import_json(conn, policy, repo, now, items, *, seed=False, source=None, since_now=False, base_dir=None):
    """Seed (--seed creates unknown ids) or upsert by alias; unmatched ids are held, never created."""
    report = {"created": [], "updated": [], "unchanged": [], "held": [], "refused": [], "warnings": []}
    for item in items:
        raw = str(item.get("id", "")).strip()
        if not raw:
            report["refused"].append("<row without id>")
            continue
        names = [raw, *item.get("aliases", [])]
        hits = {t for t in (resolve(conn, n) for n in names) if t}
        if len(hits) > 1:
            report["refused"].append(f"{raw} (aliases map to {', '.join(sorted(hits))})")
            continue
        try:
            if not hits:
                if seed:
                    since, warning = evidence_time(item, now, since_now, base_dir)
                    add(conn, policy, repo, now, task_id=raw, title=item.get("title"),
                        stage=item.get("stage", "planned"), owner=item.get("owner"), refs=item.get("refs"),
                        aliases=item.get("aliases", []), deps=item.get("deps", []),
                        project=item.get("project"), stage_since=since,
                        until=item.get("until"), reason=item.get("reason"))
                    report["created"].append(raw)
                    if warning:
                        report["warnings"].append(warning)
                else:
                    _hold(conn, now, raw, item, source)
                    report["held"].append(raw)
                continue
            changed = _upsert(conn, policy, repo, now, hits.pop(), item)
            report["updated" if changed else "unchanged"].append(raw)
        except Refused as exc:
            report["refused"].append(f"{raw} ({exc})")
    return report


def _hold(conn, now, raw, item, source):
    payload = json.dumps(item, sort_keys=True)
    with write_tx(conn):
        conn.execute("INSERT INTO held_imports(import_id, source, first_at, last_at, payload) VALUES(?,?,?,?,?)"
                     " ON CONFLICT(import_id) DO UPDATE SET last_at=excluded.last_at, payload=excluded.payload,"
                     " source=excluded.source", (raw, source, iso(now), iso(now), payload))


def _upsert(conn, policy, repo, now, task_id, item):
    changed = False
    with write_tx(conn):
        task = task_dict(get_task(conn, task_id))
        for alias in item.get("aliases", []):
            validate_name("alias", alias)
            changed |= bind_alias(conn, alias, task_id)
        if "title" in item and item["title"] != task["title"]:
            conn.execute("UPDATE tasks SET title=?, updated_at=? WHERE id=?", (item["title"], iso(now), task_id))
            add_event(conn, task_id, now, field="title", old=task["title"], new=item["title"])
            changed = True
        if item.get("refs"):
            merged = {**task["refs"], **item["refs"]}
            if merged != task["refs"]:
                conn.execute("UPDATE tasks SET refs=?, updated_at=? WHERE id=?",
                             (json.dumps(merged, sort_keys=True), iso(now), task_id))
                add_event(conn, task_id, now, field="refs", old=json.dumps(task["refs"], sort_keys=True),
                          new=json.dumps(merged, sort_keys=True))
                changed = True
    if item.get("owner") and item["owner"] != task["owner"]:
        changed |= assign(conn, policy, now, task_id, item["owner"])
    if item.get("stage") and item["stage"] != task["stage"]:
        changed |= move(conn, policy, repo, now, task_id, item["stage"], reason=item.get("reason"),
                        until=item.get("until"), blocked_by=item.get("deps", []))
    return changed


# ------------------------------------------------------------------ reads
def all_tasks(conn):
    return [task_dict(r) for r in conn.execute("SELECT * FROM tasks ORDER BY id")]


def aliases_of(conn, task_id):
    return [r[0] for r in conn.execute("SELECT alias FROM aliases WHERE task_id=? ORDER BY alias", (task_id,))]


def show(conn, raw):
    task = task_dict(get_task(conn, raw))
    task["aliases"] = aliases_of(conn, task["id"])
    task["events"] = [dict(r) for r in conn.execute("SELECT * FROM events WHERE task_id=? ORDER BY seq", (task["id"],))]
    task["alerts"] = [dict(r) for r in conn.execute("SELECT * FROM alerts WHERE task_id=?", (task["id"],))]
    return task


def export(conn):
    out = []
    for task in all_tasks(conn):
        task["aliases"] = aliases_of(conn, task["id"])
        out.append(task)
    return out


def overdue(task, now):
    """Deadline (or snoozed next_check) passed; structural checks live in the reconciler."""
    if task["stage"] in TERMINAL:
        return False
    nxt = parse_time(task["next_check_at"])
    if nxt and now < nxt:
        return False
    deadline = parse_time(task["deadline_at"])
    return bool(deadline and now > deadline)


__all__ = ["add", "move", "assign", "note", "snooze", "import_json", "show", "export", "all_tasks",
           "apply_stage", "overdue", "raise_alert", "normalise"]
