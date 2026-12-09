"""Ledger writes (the single writer): add, move, assign, note, snooze; and reads.

Imports live in importer.py, planning fields/refs/evidence in planning.py, conditions and
block/park in conditions.py, the holding list in held.py.
"""
import json

import probes
from landprobe import NAME as LAND_PROBE, ProbeFailure
from ledger import (STAGES, TERMINAL, Refused, add_event, bind_alias, get_task, iso, normalise,
                    parse_time, resolve, task_dict, validate_name, write_tx)
from planning import check_window, plan_values, record_refs, ref_history, update_refs, validate_refs
from policy import override_probe, stage_conf


# ------------------------------------------------------------------ helpers
def _check_stage(policy, stage):
    if stage not in STAGES:
        raise Refused(f"unknown stage unexpected=[{stage}] allowed=[{', '.join(STAGES)}]")
    if stage in policy["disabled_stages"]:
        raise Refused(f"stage disabled by policy unexpected=[{stage}]")


def land_proof(repo, policy, task):
    """Run the land probe now; return its facts or raise Refused naming the failed check.

    A probe_overrides entry for the task's current stage (or for "landed") replaces git-landed.
    """
    name = (override_probe(policy, task, task.get("stage")) if task.get("stage") else None) or \
        override_probe(policy, task, "landed") or LAND_PROBE
    try:
        facts = probes.run(name, repo, policy, [task]).get(task["id"]) or {}
    except ProbeFailure as exc:
        raise Refused(f"move to landed refused: check={name} probe failed: {exc}") from exc
    if not isinstance(facts, dict):
        raise Refused(f"move to landed refused: check={name} probe failed: no facts returned")
    if facts.get("error"):
        raise Refused(f"move to landed refused: check={name} probe failed: {facts['error']}")
    if facts.get("landed") is not True:
        missing = ", ".join(facts.get("missing") or ["landed=true"])
        raise Refused(f"move to landed refused: check={name} failed missing=[{missing}]")
    if (policy.get("proof") or {}).get("require_for_landed"):
        proof = facts.get("proof")
        if not isinstance(proof, dict) or proof.get("result") != "PASS":
            sha = facts.get("sha") or task["id"]
            res = proof.get("result") if isinstance(proof, dict) else "NONE"
            raise Refused(f"move to landed refused: proof required missing=[PASS proof for {sha}] (result={res})")
    return {"probe": name, **facts}


def check_blockers(conn, blockers):
    """blocked_by entries: task ids/aliases, cond:<name> (must exist) or pass:<task> (any task id;
    an unknown task is simply not met yet)."""
    for entry in blockers:
        validate_name("blocked-by id", entry)
    empty = [b for b in blockers if b in ("cond:", "pass:")]
    if empty:
        raise Refused(f"blocker needs a name missing=[name after {', '.join(empty)}]")
    missing = [b for b in blockers if b.startswith("cond:") and
               not conn.execute("SELECT 1 FROM conditions WHERE name=?", (b[len("cond:"):],)).fetchone()]
    if missing:
        raise Refused(f"unknown condition missing=[{', '.join(missing)}] (add it: cfn-tasks cond add <name>)")
    return sorted(set(blockers))


def stage_fields(policy, stage, since, owner, fallback, until=None):
    """Owner, fallback and deadline a task gets on entering a stage."""
    conf = stage_conf(policy, stage)
    owner = conf.get("owner_role") or owner
    fallback = conf.get("fallback_role") or fallback
    if stage in ("blocked", "parked") and until:
        deadline = until
    elif stage == "review" and conf.get("sla_start") is not None:
        deadline = since + int(conf["sla_start"]) * 60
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
        deps=(), project=None, stage_since=None, until=None, reason=None, plan=None, blocked_by=(),
        history=None):
    """Create a task. history: evidence dict for an --history import row (no land probe; verified in it)."""
    _check_stage(policy, stage)
    validate_name("task id", task_id)
    for name in (*aliases, *deps):
        validate_name("alias/dep", name)
    if owner is not None:
        validate_name("owner", owner)
    if stage == "dropped" and not reason:
        raise Refused("drop needs a reason missing=[--reason]")
    refs = validate_refs(refs)
    columns = plan_values(plan or {})
    check_window(columns.get("plan_start"), columns.get("plan_end"))
    blockers = check_blockers(conn, blocked_by)
    since = parse_time(stage_since) if stage_since is not None else now
    evidence = history
    if stage == "landed" and history is None:
        evidence = land_proof(repo, policy, {"id": task_id, "refs": refs, "group": columns.get("grp"),
                                             "kind": "task", "stage": None})
    owner, fallback, deadline = stage_fields(policy, stage, since, owner, None, parse_time(until))
    with write_tx(conn):
        existing = resolve(conn, task_id)
        if existing:
            raise Refused(f"task exists unexpected=[{task_id} -> {existing}]")
        for alias in (task_id, *aliases):
            bind_alias(conn, alias, task_id)
        conn.execute(
            "INSERT INTO tasks(id, project, title, kind, stage, owner, fallback, stage_since, deadline_at,"
            " reason, until_at, deps, refs, created_at, updated_at, grp, plan_start, plan_end, estimate, notes,"
            " attrs, blocked_by, land_verified) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            (task_id, project, title, "task", stage, owner, fallback, iso(since),
             iso(deadline) if deadline else None, reason, iso(parse_time(until)) if until else None,
             json.dumps(list(deps)), json.dumps(refs, sort_keys=True), iso(now), iso(now),
             columns.get("grp"), columns.get("plan_start"), columns.get("plan_end"), columns.get("estimate"),
             columns.get("notes"), columns.get("attrs") or "{}",
             json.dumps(blockers if stage == "blocked" else []),
             int(history["verified"]) if history and stage == "landed" else None))
        record_refs(conn, task_id, refs, now)
        add_event(conn, task_id, now, to_stage=stage, field="created", new=title, evidence=evidence)
    return task_id


# ------------------------------------------------------------------ move
def move(conn, policy, repo, now, raw, stage, *, evidence=None, reason=None, until=None, blocked_by=(),
         refs=None, proof=None):
    """Change stage. Returns True (moved), "blocked_by" (re-blocked in place) or False (unchanged).

    blocked and parked need --reason and --until; blocked also needs --blocked-by. On a task that
    is already blocked, --blocked-by replaces its blockers without leaving the stage.
    """
    _check_stage(policy, stage)
    task = task_dict(get_task(conn, raw))
    blockers = check_blockers(conn, blocked_by)
    if task["stage"] == stage:
        if stage == "blocked" and blockers:
            return "blocked_by" if reblock(conn, now, task["id"], blockers, reason, until, refs) else False
        if refs:
            with write_tx(conn):
                update_refs(conn, task_dict(get_task(conn, task["id"])), refs, now)
        return False
    if task["stage"] in TERMINAL:
        raise Refused(f"move refused: {task['id']} is terminal unexpected=[{task['stage']} -> {stage}]")
    if stage == "dropped" and not reason:
        raise Refused("drop needs a reason missing=[--reason]")
    if stage in ("blocked", "parked") and (not reason or not until):
        missing = [flag for flag, val in (("--reason", reason), ("--until", until)) if not val]
        raise Refused(f"{stage} needs --reason and --until missing=[{', '.join(missing)}]")
    if stage == "blocked" and not blockers:
        raise Refused("blocked needs the blocking task ids missing=[--blocked-by]")
    facts = dict(evidence or {})
    if stage == "landed":
        # --ref sha=... on the same move: prove the new sha, not the stored one.
        land_facts = (proof if proof is not None else
                      land_proof(repo, policy, {**task, "refs": {**task["refs"], **validate_refs(refs)}}))
        if proof is not None and (policy.get("proof") or {}).get("require_for_landed"):
            pinfo = land_facts.get("proof") if isinstance(land_facts, dict) else None
            if not isinstance(pinfo, dict) or pinfo.get("result") != "PASS":
                sha = (land_facts.get("sha") if isinstance(land_facts, dict) else None) or task["id"]
                res = pinfo.get("result") if isinstance(pinfo, dict) else "NONE"
                raise Refused(f"move to landed refused: proof required missing=[PASS proof for {sha}] (result={res})")
        facts.update(land_facts)
    proof = facts
    with write_tx(conn):
        current = task_dict(get_task(conn, task["id"]))
        if current["stage"] != task["stage"]:
            raise Refused(f"move refused: stage changed underneath unexpected=[{current['stage']}]")
        apply_stage(conn, policy, current, stage, now, evidence=proof or None, reason=reason,
                    until=parse_time(until), blocked_by=blockers)
        if refs:
            update_refs(conn, task_dict(get_task(conn, task["id"])), refs, now)
    return True


def reblock(conn, now, task_id, blockers, reason=None, until=None, refs=None):
    """Replace a blocked task's blockers (and reason/until when given) in place; event per change."""
    changed = False
    with write_tx(conn):
        task = task_dict(get_task(conn, task_id))
        if task["stage"] != "blocked":
            raise Refused(f"re-block refused: stage changed underneath unexpected=[{task['stage']}]")
        if blockers != sorted(task["blocked_by"]):
            conn.execute("UPDATE tasks SET blocked_by=?, updated_at=? WHERE id=?",
                         (json.dumps(blockers), iso(now), task_id))
            add_event(conn, task_id, now, field="blocked_by", old=json.dumps(task["blocked_by"]),
                      new=json.dumps(blockers), note=reason)
            changed = True
        if reason and reason != task["reason"]:
            conn.execute("UPDATE tasks SET reason=?, updated_at=? WHERE id=?", (reason, iso(now), task_id))
            add_event(conn, task_id, now, field="reason", old=task["reason"], new=reason)
            changed = True
        if until:
            new = iso(parse_time(until))
            if new != task["until_at"]:
                conn.execute("UPDATE tasks SET until_at=?, deadline_at=?, updated_at=? WHERE id=?",
                             (new, new, iso(now), task_id))
                add_event(conn, task_id, now, field="until_at", old=task["until_at"], new=new)
                changed = True
        if refs:
            changed |= update_refs(conn, task, refs, now)
    return changed


def apply_stage(conn, policy, task, stage, now, *, evidence=None, reason=None, until=None, blocked_by=(),
                who=None, note=None):
    """Write a stage change inside an open transaction (shared by move and the reconciler)."""
    owner, fallback, deadline = stage_fields(policy, stage, now, task["owner"], task["fallback"], until)
    blockers = sorted(set(blocked_by)) if stage == "blocked" else []
    conn.execute(
        "UPDATE tasks SET stage=?, owner=?, fallback=?, stage_since=?, deadline_at=?, next_check_at=NULL,"
        " reason=?, until_at=?, blocked_by=?, updated_at=? WHERE id=?",
        (stage, owner, fallback, iso(now), iso(deadline) if deadline else None, reason,
         iso(until) if until else None, json.dumps(blockers), iso(now), task["id"]))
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
    task["ref_history"] = ref_history(conn, task["id"])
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


__all__ = ["add", "move", "reblock", "assign", "note", "snooze", "show", "export", "all_tasks", "apply_stage",
           "overdue", "raise_alert", "normalise", "check_blockers", "land_proof"]
