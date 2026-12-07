"""Import: seed (--seed), upsert by alias, history (--history), collisions and the holding list.

- Unknown ids without --seed are held (held_imports), never created.
- Ids that normalise to the same key within one import, or whose id/aliases hit two existing
  tasks, are held with reason "collision" and the import exits 1.
- --history stores terminal rows (landed/dropped) with evidence_source and verified=0|1:
  one fetch and one batched land check over every row that carries a sha; no per-row probe.
"""
import json
import os

import landprobe
from landprobe import ProbeFailure
from ledger import TERMINAL, Refused, add_event, bind_alias, get_task, iso, normalise, parse_time, resolve, \
    task_dict, validate_name, write_tx
from ops import add, assign, check_blockers, land_proof, move, reblock
from planning import pick_plan, update_plan, update_refs, valid_sha

REPORT_KEYS = ("created", "updated", "unchanged", "held", "refused", "collisions")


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


def create_from_item(conn, policy, repo, now, raw, item, since, history=None):
    stage = item.get("stage", "planned")
    return add(conn, policy, repo, now, task_id=raw, title=item.get("title"), stage=stage,
               owner=item.get("owner"), refs=item.get("refs"), aliases=item.get("aliases", []),
               deps=item.get("deps", []), project=item.get("project"), stage_since=since,
               until=item.get("until"), reason=item.get("reason"), plan=pick_plan(item),
               blocked_by=_blockers(item) if stage == "blocked" else (), history=history)


def _blockers(item):
    """blocked_by of a record; v0 records carried the blockers in deps."""
    return item.get("blocked_by") if "blocked_by" in item else item.get("deps", [])


def _keys(item):
    return {normalise(n) for n in [item.get("id", ""), *item.get("aliases", [])] if str(n).strip()}


def _hits(conn, raw, item):
    return {t for t in (resolve(conn, n) for n in [raw, *item.get("aliases", [])]) if t}


def _colliding(conn, items):
    """Indexes of rows whose id/aliases normalise onto another row's key, or that resolve to the
    same existing task as another row (two rows, one task: never last-wins)."""
    owner, by_task, bad = {}, {}, set()
    for i, item in enumerate(items):
        for key in _keys(item):
            if key in owner and owner[key] != i:
                bad |= {i, owner[key]}
            owner.setdefault(key, i)
        for task_id in _hits(conn, str(item.get("id", "")).strip(), item):
            if task_id in by_task:
                bad |= {i, by_task[task_id]}
            by_task.setdefault(task_id, i)
    return bad


def history_facts(repo, policy, items):
    """One fetch + one batched land check over landed rows with a sha. ({id: facts}, warning)."""
    # Only well-formed shas reach git; a malformed one is refused with its row (validate_refs).
    rows = [{"id": str(it.get("id", "")).strip(), "refs": it.get("refs") or {}} for it in items
            if it.get("stage") == "landed" and valid_sha((it.get("refs") or {}).get("sha"))]
    if not rows:
        return {}, None
    try:
        return landprobe.run(repo, policy, rows), None
    except ProbeFailure as exc:
        return {}, f"WARN history land check failed, rows stored verified=0: {exc}"


def import_json(conn, policy, repo, now, items, *, seed=False, source=None, since_now=False, base_dir=None,
                history=False):
    report = {k: [] for k in REPORT_KEYS}
    report["warnings"] = []
    colliding = _colliding(conn, items)
    facts = {}
    if history:
        facts, warning = history_facts(repo, policy, items)
        if warning:
            report["warnings"].append(warning)
    for i, item in enumerate(items):
        raw = str(item.get("id", "")).strip()
        if not raw:
            report["refused"].append("<row without id>")
            continue
        if i in colliding:
            hold(conn, now, raw, item, source, "collision")
            report["collisions"].append(raw)
            continue
        hits = _hits(conn, raw, item)
        if len(hits) > 1:
            hold(conn, now, raw, item, source, "collision")
            report["collisions"].append(raw)
            continue
        try:
            if history:
                _history_row(conn, policy, repo, now, raw, item, hits, facts, source, report)
            elif not hits:
                if seed:
                    since, warning = evidence_time(item, now, since_now, base_dir)
                    create_from_item(conn, policy, repo, now, raw, item, since)
                    report["created"].append(raw)
                    if warning:
                        report["warnings"].append(warning)
                else:
                    hold(conn, now, raw, item, source, "unknown id")
                    report["held"].append(raw)
            else:
                changed = upsert(conn, policy, repo, now, hits.pop(), item)
                report["updated" if changed else "unchanged"].append(raw)
        except Refused as exc:
            report["refused"].append(f"{raw} ({exc})")
    return report


def _history_row(conn, policy, repo, now, raw, item, hits, facts, source, report):
    stage = item.get("stage")
    if stage not in TERMINAL:
        raise Refused(f"--history takes terminal rows unexpected=[stage={stage}] allowed=[{', '.join(TERMINAL)}]")
    if hits:
        report["unchanged"].append(raw)
        return
    got = facts.get(raw) or {}
    verified = 1 if stage == "landed" and got.get("landed") is True else 0
    evidence = {"evidence_source": item.get("evidence_source") or source, "verified": verified}
    for key in ("method", "ref", "sha"):
        if got.get(key):
            evidence[key] = got[key]
    if stage == "dropped" and not item.get("reason"):
        item = {**item, "reason": "imported from history"}
    since = parse_time(item["stage_since"]) if item.get("stage_since") not in (None, "") else now
    create_from_item(conn, policy, repo, now, raw, item, since, history=evidence)
    report["created"].append(raw)


HELD_SUFFIX = ":dup"


def hold(conn, now, raw, item, source, reason):
    """Hold a row. Same raw id + same payload refreshes that row; a different payload under the
    same raw id gets its own row (<id>:dup<n>), so held payloads never overwrite each other."""
    payload = json.dumps(item, sort_keys=True)
    with write_tx(conn):
        rows = conn.execute("SELECT import_id, payload FROM held_imports WHERE import_id=? OR"
                            " substr(import_id, 1, ?)=?", (raw, len(raw) + len(HELD_SUFFIX), raw + HELD_SUFFIX)).fetchall()
        same = next((r["import_id"] for r in rows if r["payload"] == payload), None)
        if same:
            conn.execute("UPDATE held_imports SET last_at=?, source=?, reason=? WHERE import_id=?",
                         (iso(now), source, reason, same))
            return same
        taken = {r["import_id"] for r in rows}
        key, n = raw, 1
        while key in taken:
            n += 1
            key = f"{raw}{HELD_SUFFIX}{n}"
        conn.execute("INSERT INTO held_imports(import_id, source, first_at, last_at, payload, reason, state)"
                     " VALUES(?,?,?,?,?,?,'held')", (key, source, iso(now), iso(now), payload, reason))
        return key


def upsert(conn, policy, repo, now, task_id, item):
    """Update what the record sets: aliases, title, deps, refs, planning fields, owner, stage, blocked_by.

    A field the record does not carry is never reset (a blocked task keeps its stage and blockers).
    All or nothing: the whole row is one transaction (nested writes are savepoints), so a refused
    owner or stage change rolls back the title/refs/plan writes before it. A land proof runs first,
    outside the transaction, so no probe holds the write lock.
    """
    task = task_dict(get_task(conn, task_id))
    if item.get("owner"):
        validate_name("owner", item["owner"])
    stage = item.get("stage")
    proof = None
    if stage == "landed" and task["stage"] != "landed":
        proof = land_proof(repo, policy, {**task, "refs": {**task["refs"], **(item.get("refs") or {})}})
    with write_tx(conn):
        return _upsert_tx(conn, policy, repo, now, task_id, item, proof)


def _upsert_tx(conn, policy, repo, now, task_id, item, proof):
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
        if "deps" in item:
            for dep in item["deps"]:
                validate_name("dep", dep)
            deps = sorted(set(item["deps"]))
            if deps != sorted(task["deps"]):
                conn.execute("UPDATE tasks SET deps=?, updated_at=? WHERE id=?", (json.dumps(deps), iso(now), task_id))
                add_event(conn, task_id, now, field="deps", old=json.dumps(task["deps"]), new=json.dumps(deps))
                changed = True
        if item.get("refs"):
            changed |= update_refs(conn, task, item["refs"], now)
        plan = pick_plan(item)
        if plan:
            changed |= update_plan(conn, task, plan, now)
    if item.get("owner") and item["owner"] != task["owner"]:
        changed |= assign(conn, policy, now, task_id, item["owner"])
    stage = item.get("stage")
    if stage and stage != task["stage"]:
        blockers = _blockers(item) if stage == "blocked" else ()
        evidence = item.get("evidence") if isinstance(item.get("evidence"), dict) else None
        changed |= bool(move(conn, policy, repo, now, task_id, stage, reason=item.get("reason"),
                             evidence=evidence,
                             until=item.get("until"), blocked_by=blockers, proof=proof))
    elif "blocked_by" in item and task["stage"] == "blocked":
        changed |= reblock(conn, now, task_id, check_blockers(conn, item["blocked_by"]))
    return changed


hits = _hits            # discover.py shares the import path's alias and collision rules
colliding = _colliding

__all__ = ["import_json", "create_from_item", "evidence_time", "hold", "upsert", "hits", "colliding"]
