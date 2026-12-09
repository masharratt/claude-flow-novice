"""pass:<task> blockers (plan-as-queue piece A).

"pass:<task>" in blocked_by is met when <task>'s attrs.candidate (a commit sha) has a landing
proof PASS: proof_format.verdict() on that sha with the repo's proof config (a review PASS and a
gate PASS, the same rule the landing lock uses). Only the newest attrs.candidate counts: a builder
sets it again after a FAIL. An unknown task, a missing or malformed candidate, or any verdict
other than PASS is "not met". Proof notes are read from the local notes ref (cfn-tasks proof
fetch brings remote ones in).
"""
import json

import proof_format as pf
from ledger import resolve
from planning import valid_sha

PREFIX = "pass:"


def is_pass(entry):
    return str(entry).startswith(PREFIX)


def _notes_commit(repo, notes_ref):
    proc = pf.git_run(repo, ["rev-parse", "--verify", "-q", notes_ref])
    sha = proc.stdout.strip() if proc.returncode == 0 else ""
    return sha if pf.is_sha(sha) else None


def verdict_for(tick, sha):
    """proof_format.verdict for sha, cached per tick (the unblock write re-checks without git again)."""
    cache = tick.__dict__.setdefault("_pass_verdicts", {})
    if sha not in cache:
        cfg = pf.policy_cfg(tick.policy)
        try:
            cache[sha] = pf.verdict(tick.repo, _notes_commit(tick.repo, cfg["notes_ref"]), sha, cfg)
        except Exception as exc:  # noqa: BLE001 a broken repo or note is "not met", never a crash
            cache[sha] = {"result": "ERROR", "sha": sha, "reasons": [str(exc)]}
    return cache[sha]


def check(tick, entry):
    """(met, detail) for one pass:<task> blocker; detail is the evidence or why not met."""
    name = entry[len(PREFIX):]
    task_id = resolve(tick.conn, name)
    if not task_id:
        return False, f"unknown task {name}"
    row = tick.conn.execute("SELECT attrs FROM tasks WHERE id=?", (task_id,)).fetchone()
    sha = (json.loads(row["attrs"] or "{}") if row else {}).get("candidate")
    if not sha:
        return False, f"{task_id} has no attrs.candidate"
    if not valid_sha(sha):
        return False, f"{task_id} attrs.candidate is not a sha"
    res = verdict_for(tick, str(sha))
    if res.get("result") != "PASS":
        return False, f"proof {res.get('result')} for {sha}"
    return True, f"pass {res.get('sha') or sha}"


__all__ = ["PREFIX", "is_pass", "check", "verdict_for"]
