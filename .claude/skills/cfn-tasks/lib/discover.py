"""Discover: read configured sources and upsert tasks through the import path (importer.py).

Dry by default: the whole run happens inside one transaction that is rolled back, so the report
is exactly what --apply would do. --apply writes each row in its own transaction.
Stage rules: forward only, never to landed/dropped; a lower stage on the SAME sha the task holds
is held ("stage conflict"); on a sha the task never had it moves back (rework); a row carrying a
sha the task had before (not the current one) is stale and changes nothing.
Every applied row also writes a "discover" event (actor discover:<source>) carrying the evidence.
"""
import json
import os

import importer
from discover_sources import RowError, SourceError, read, validate
from ledger import TERMINAL, LedgerError, Refused, acting, add_event, get_task, iso, normalise, task_dict, write_tx

RANK = {"planned": 0, "ready": 1, "assigned": 2, "building": 3, "rework": 3, "review": 4, "passed": 5, "landing": 6}
COUNTS = ("sources", "rows", "add", "update", "held", "unchanged", "errors", "skipped", "dead")
LABELS = {"add": "ADD", "update": "UPDATE", "held": "HELD", "unchanged": "UNCHANGED", "errors": "ERROR",
          "skipped": "SKIP"}


def load_sources(policy, only=None):
    sources = policy.get("discover") or []
    if not isinstance(sources, list):
        raise LedgerError("policy invalid: discover unexpected=[not a list]")
    bad, seen = [], set()
    for source in sources:
        bad += validate(source, seen)
        if isinstance(source, dict):
            seen.add(source.get("name"))
    if bad:
        raise LedgerError(f"policy invalid: discover unexpected=[{'; '.join(bad)}]")
    if not sources:
        raise LedgerError("no discover sources missing=[policy \"discover\" list]")
    if only:
        sources = [s for s in sources if s["name"] == only]
        if not sources:
            raise LedgerError(f"unknown discover source missing=[{only}] known=[{', '.join(sorted(seen))}]")
    return sources


def _state_path(ledger_path):
    return f"{ledger_path}.discover.json"


def _load_state(ledger_path):
    try:
        with open(_state_path(ledger_path), encoding="utf-8") as fh:
            data = json.load(fh)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _save_state(ledger_path, state):
    path = _state_path(ledger_path)
    tmp = f"{path}.tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(state, fh, indent=2, sort_keys=True)
    os.replace(tmp, path)


def latest_per_id(rows):
    """One row per normalised id: the newest by stage_since (later rows win ties)."""
    keep = {}
    for row in rows:
        key = normalise(row["id"])
        if key not in keep or row["item"]["stage_since"] >= keep[key]["item"]["stage_since"]:
            keep[key] = row
    return list(keep.values())


def _seen_shas(conn, task_id):
    return {r[0] for r in conn.execute("SELECT value FROM ref_history WHERE task_id=? AND key='sha'", (task_id,))}


def stage_rule(conn, task, item):
    """("apply", item) | ("held", reason) | ("unchanged", why) for a row hitting an existing task."""
    if task["stage"] in TERMINAL:
        return "unchanged", f"task is {task['stage']}"
    sha = (item.get("refs") or {}).get("sha")
    current = task["refs"].get("sha")
    if sha and sha != current and sha in _seen_shas(conn, task["id"]):
        return "unchanged", f"stale sha {sha[:12]}"
    target = item.get("stage")
    if not target:
        return "apply", item
    keep_stage = dict(item)
    keep_stage.pop("stage")
    cur = task["stage"]
    if cur not in RANK or target not in RANK or RANK[target] == RANK[cur]:
        return "apply", (item if target not in RANK and cur in RANK else keep_stage)
    if RANK[target] > RANK[cur]:
        return "apply", item
    if sha and sha == current:
        return "held", "stage conflict"
    if sha:
        return "apply", item  # a sha the task never had: rework
    return "apply", keep_stage


def _event(conn, task_id, now, action, evidence):
    add_event(conn, task_id, now, field="discover", new=action, evidence=evidence)


def apply_row(conn, policy, repo, now, source, row, collides):
    """(action, detail) for one row; writes inside one transaction (a savepoint when dry)."""
    raw, item, src = str(row["id"]).strip(), row["item"], f"discover:{source['name']}"
    if item.get("stage") in TERMINAL:
        raise Refused(f"discover never moves to {item['stage']} unexpected=[stage={item['stage']}]")
    if collides:
        importer.hold(conn, now, raw, item, src, "collision")
        return "held", "reason=collision"
    hits = importer.hits(conn, raw, item)
    if len(hits) > 1:
        importer.hold(conn, now, raw, item, src, "collision")
        return "held", "reason=collision"
    with write_tx(conn):
        if not hits:
            if source.get("alias_only"):
                return "skipped", "reason=alias_only unknown id"
            title = item.get("title") or f"{raw} (discovered by {source['name']})"
            task_id = importer.create_from_item(conn, policy, repo, now, raw, {**item, "title": title},
                                                item["stage_since"])
            _event(conn, task_id, now, "add", row["evidence"])
            return "add", f"stage={item.get('stage', 'planned')}"
        task = task_dict(get_task(conn, hits.pop()))
        verdict, out = stage_rule(conn, task, item)
        if verdict == "held":
            importer.hold(conn, now, raw, item, src, out)
            return "held", f"reason={out}"
        if verdict == "unchanged":
            return "unchanged", out
        changed = importer.upsert(conn, policy, repo, now, task["id"], {**out, "evidence": row["evidence"]})
        if not changed:
            return "unchanged", ""
        _event(conn, task["id"], now, "update", row["evidence"])
        new = task_dict(get_task(conn, task["id"]))["stage"]
        return "update", f"stage={task['stage']}->{new}" if new != task["stage"] else "fields"


def _resolved(source, repo):
    """Relative glob/path from the repo root, ~ expanded."""
    out = dict(source)
    for key in ("glob", "path"):
        if out.get(key):
            value = os.path.expanduser(str(out[key]))
            out[key] = value if os.path.isabs(value) else os.path.join(repo, value)
    return out


def _source(conn, policy, repo, now, source, state, fetched, counts, lines):
    name = source["name"]
    try:
        rows, errors = read(_resolved(source, repo), repo, fetched)
    except SourceError as exc:
        counts["errors"] += 1
        lines.append(f"ERROR - source={name} {exc}")
        return
    for label, msg in errors:
        counts["errors"] += 1
        lines.append(f"ERROR {label} source={name} {msg}")
    previous = int((state.get(name) or {}).get("rows") or 0)
    if not rows and not errors and previous > 0:
        counts["dead"] += 1
        lines.append(f"DEAD source={name} rows=0 previous={previous}")
    elif rows:
        state[name] = {"rows": len(rows), "at": iso(now)}
    counts["rows"] += len(rows)
    rows = latest_per_id(rows)
    colliding = importer.colliding(conn, [r["item"] for r in rows])
    for i, row in enumerate(rows):
        try:
            action, detail = apply_row(conn, policy, repo, now, source, row, i in colliding)
        except (Refused, RowError, ValueError) as exc:
            action, detail = "errors", " ".join(str(exc).split())
        counts[action] += 1
        lines.append(f"{LABELS[action]} {row['id']} source={name} {detail}".rstrip())


def run(conn, policy, repo, now, ledger_path, apply, only=None):
    """(lines, summary dict, exit code). Exit 2 dead source, 1 held or errors, else 0."""
    sources = load_sources(policy, only)
    counts = {k: 0 for k in COUNTS}
    counts["sources"] = len(sources)
    lines, fetched = [], set()
    state = _load_state(ledger_path)
    if not apply:
        conn.execute("BEGIN")
    try:
        for source in sources:
            with acting(f"discover:{source['name']}"):
                _source(conn, policy, repo, now, source, state, fetched, counts, lines)
    finally:
        if not apply:
            conn.execute("ROLLBACK")
    if apply:
        _save_state(ledger_path, state)
    code = 2 if counts["dead"] else 1 if counts["held"] or counts["errors"] else 0
    return lines, counts, code


def summary_line(counts):
    return " ".join(f"{k}={counts[k]}" for k in COUNTS)


__all__ = ["run", "summary_line", "load_sources", "stage_rule", "latest_per_id"]
