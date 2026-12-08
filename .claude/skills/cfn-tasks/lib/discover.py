"""Discover: read configured sources and upsert tasks through the import path (importer.py).

Dry by default: the whole run happens inside one transaction that is rolled back, so the report
is exactly what --apply would do. --apply writes each row in its own transaction.
Stage rules: forward only, never to landed/dropped. A lower stage moves a task back (rework) only
when the row's sha descends from (or is patch-equal to) the task's sha in the repo; the same sha is
held ("stage conflict"), undecidable ancestry is held ("ancestry unknown"), anything else changes
nothing. A row carrying a sha the task had before (not the current one) is stale. Branch rows
(git-branches) never set a stage on an existing task: they only record refs.branch and refs.tip.
PASS and FAIL for one id on one sha in one run are held ("verdict conflict").
Every applied row also writes a "discover" event (actor discover:<source>) carrying the evidence.
"""
import glob
import json
import os

import importer
from discover_sources import RowError, SourceError, fetch_remote, read, ref_age, validate
from landprobe import ProbeFailure, _patch_ids
from ledger import TERMINAL, LedgerError, Refused, acting, add_event, get_task, git, iso, normalise, task_dict, \
    write_tx
from planning import valid_sha

RANK = {"planned": 0, "ready": 1, "assigned": 2, "building": 3, "rework": 3, "review": 4, "passed": 5, "landing": 6}
COUNTS = ("sources", "rows", "add", "update", "held", "unchanged", "errors", "skipped", "dead")
LABELS = {"add": "ADD", "update": "UPDATE", "held": "HELD", "unchanged": "UNCHANGED", "errors": "ERROR",
          "skipped": "SKIP"}


def load_sources(policy, only=None):
    sources = policy.get("discover")
    if sources is None:
        sources = []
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
    tmp = f"{path}.tmp{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(state, fh, indent=2, sort_keys=True)
    os.replace(tmp, path)


def _sha(row):
    return (row["item"].get("refs") or {}).get("sha")


def latest_per_id(rows):
    """(kept, conflicts): the newest row per normalised id (later rows win ties); when rows on that
    row's sha disagree on the stage, all of them are conflicts instead."""
    groups = {}
    for row in rows:
        groups.setdefault(normalise(row["id"]), []).append(row)
    kept, conflicts = [], []
    for group in groups.values():
        newest = group[0]
        for row in group[1:]:
            if row["item"]["stage_since"] >= newest["item"]["stage_since"]:
                newest = row
        newest_sha = (_sha(newest) or "").lower()
        same = [r for r in group if newest_sha and (_sha(r) or "").lower() == newest_sha]
        if len({r["item"].get("stage") for r in same if r["item"].get("stage")}) > 1:
            conflicts += same
        else:
            kept.append(newest)
    return kept, conflicts


def _seen_shas(conn, task_id):
    return {r[0] for r in conn.execute("SELECT value FROM ref_history WHERE task_id=? AND key='sha'", (task_id,))}


def _commit_sha(repo, sha):
    """Full 40-hex commit sha if sha resolves to a commit in repo, else None."""
    if not valid_sha(sha):
        return None
    proc = git(repo, "rev-parse", "--verify", "-q", f"{sha}^{{commit}}", check=False)
    return proc.stdout.strip().lower() if proc.returncode == 0 and proc.stdout.strip() else None


def _is_stale_sha(conn, repo, task_id, sha, current):
    """True when sha matches an older sha in ref_history (and not the task's current sha)."""
    sha_low, cur_low = sha.lower(), (current or "").lower()
    if sha_low == cur_low:
        return False
    seen = _seen_shas(conn, task_id)
    if not seen:
        return False
    full_sha = _commit_sha(repo, sha)
    full_cur = _commit_sha(repo, current) if current else None
    if full_sha and full_cur and full_sha == full_cur:
        return False
    if any(s.lower() == sha_low for s in seen):
        return True
    if full_sha:
        return any(_commit_sha(repo, s) == full_sha for s in seen if s.lower() != cur_low)
    return False


def relation(repo, base, sha):
    """How sha relates to base: "same", "descendant", "equal-patch", "other", or None (undecidable)."""
    full_base, full_sha = _commit_sha(repo, base), _commit_sha(repo, sha)
    if not (full_base and full_sha):
        return None
    if full_base == full_sha:
        return "same"
    rc = git(repo, "merge-base", "--is-ancestor", full_base, full_sha, check=False).returncode
    if rc == 0:
        return "descendant"
    if rc != 1:
        return None
    if git(repo, "merge-base", "--is-ancestor", full_sha, full_base, check=False).returncode == 0:
        return "other"
    try:
        a, b = _patch_ids(repo, ["diff-tree", "-p", full_base]), _patch_ids(repo, ["diff-tree", "-p", full_sha])
    except ProbeFailure:
        return None
    return "equal-patch" if a and a == b else "other"


def _refs_only(item):
    """A branch row on an existing task: branch and tip refs, no stage, never refs.sha."""
    refs = {k: v for k, v in (item.get("refs") or {}).items() if k != "sha"}
    out = {k: v for k, v in item.items() if k not in ("stage", "refs")}
    return {**out, "refs": refs} if refs else out


def stage_rule(conn, repo, task, item, branch_row=False):
    """("apply", item) | ("held", reason) | ("unchanged", why) for a row hitting an existing task."""
    if task["stage"] in TERMINAL:
        return "unchanged", f"task is {task['stage']}"
    if branch_row:
        return "apply", _refs_only(item)
    sha = (item.get("refs") or {}).get("sha")
    current = task["refs"].get("sha")
    if sha and _is_stale_sha(conn, repo, task["id"], sha, current):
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
    if not sha:
        return "apply", keep_stage
    if current and sha.lower() == current.lower():
        return "held", "stage conflict"
    found = relation(repo, current, sha)
    if found == "same":
        return "held", "stage conflict"
    if found in ("descendant", "equal-patch"):
        return "apply", item  # rework on newer work
    if found is None:
        return "held", "ancestry unknown"
    return "unchanged", f"not a descendant of {current[:12]}"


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
            if row.get("branch_row"):
                item = {**item, "stage": "building"}
            title = item.get("title") or f"{raw} (discovered by {source['name']})"
            task_id = importer.create_from_item(conn, policy, repo, now, raw, {**item, "title": title},
                                                item["stage_since"])
            _event(conn, task_id, now, "add", row["evidence"])
            return "add", f"stage={item.get('stage', 'planned')}"
        task = task_dict(get_task(conn, hits.pop()))
        verdict, out = stage_rule(conn, repo, task, item, row.get("branch_row", False))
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
            if not os.path.isabs(value):
                base = glob.escape(repo) if key == "glob" else repo
                value = os.path.join(base, value)
            out[key] = value
    return out


def _dead(policy, source, state, now, rows, errors, counts, lines):
    """Dead alarm: once per drop to zero, reported on at most dead_report_runs runs, then cleared."""
    name = source["name"]
    entry = state.get(name)
    if not isinstance(entry, dict):
        entry = {}
    try:
        previous, runs = int(entry.get("rows") or 0), int(entry.get("dead_runs") or 0)
    except (TypeError, ValueError):
        previous, runs = 0, 0
    if rows:
        state[name] = {"rows": len(rows), "dead_runs": 0, "at": iso(now)}
    elif not errors and previous > 0 and not source.get("allow_empty"):
        limit = int(policy.get("dead_report_runs") or 3)
        runs += 1
        counts["dead"] += 1
        lines.append(f"DEAD source={name} rows=0 previous={previous} report={runs}/{limit}")
        cleared = runs >= limit
        state[name] = {"rows": 0 if cleared else previous, "dead_runs": 0 if cleared else runs, "at": iso(now)}


def _source(conn, policy, repo, now, source, state, fetch_errors, counts, lines):
    name = source["name"]
    try:
        rows, errors = read(_resolved(source, repo), repo, fetch_errors)
    except SourceError as exc:
        counts["errors"] += 1
        lines.append(f"ERROR - source={name} {exc}")
        return
    for label, msg in errors:
        counts["errors"] += 1
        lines.append(f"ERROR {label} source={name} {msg}")
    _dead(policy, source, state, now, rows, errors, counts, lines)
    counts["rows"] += len(rows)
    rows, conflicts = latest_per_id(rows)
    for row in conflicts:
        importer.hold(conn, now, str(row["id"]).strip(), row["item"], f"discover:{name}", "verdict conflict")
        counts["held"] += 1
        lines.append(f"HELD {row['id']} source={name} reason=verdict conflict sha={_sha(row)}")
    conflict_tasks = {t for r in conflicts for t in importer.hits(conn, str(r["id"]).strip(), r["item"])}
    colliding = importer.colliding(conn, [r["item"] for r in rows])
    if conflict_tasks:
        colliding |= {i for i, r in enumerate(rows)
                      if importer.hits(conn, str(r["id"]).strip(), r["item"]) & conflict_tasks}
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
    lines, fetch_errors = [], {}
    state = _load_state(ledger_path)
    branch_sources = [s for s in sources if s["kind"] == "git-branches"]
    if apply:  # every fetch happens before any transaction opens
        timeout = int(policy.get("fetch_timeout_s") or 60)
        for remote in sorted({str(s.get("remote") if s.get("remote") is not None else "origin")
                              for s in branch_sources if s.get("fetch", True)}):
            err = fetch_remote(repo, remote, timeout)
            if err:
                fetch_errors[remote] = err
    else:
        for source in branch_sources:
            age = ref_age(repo, source)
            lines.append(f"REFS source={source['name']} no fetch (dry) ref_age={'unknown' if age is None else f'{age}s'}")
    if not apply:
        conn.execute("BEGIN")
    try:
        for source in sources:
            with acting(f"discover:{source['name']}"):
                _source(conn, policy, repo, now, source, state, fetch_errors, counts, lines)
    finally:
        if not apply and conn.in_transaction:
            conn.execute("ROLLBACK")
    if apply:
        _save_state(ledger_path, state)
    code = 2 if counts["dead"] else 1 if counts["held"] or counts["errors"] else 0
    return lines, counts, code


def summary_line(counts):
    return " ".join(f"{k}={counts[k]}" for k in COUNTS)


__all__ = ["run", "summary_line", "load_sources", "stage_rule", "latest_per_id", "relation"]
