"""External conditions (G7) and the block/park verbs.

A condition is a named external fact (assets delivered, a vendor reply) with an optional
probe. blocked_by entries may be "cond:<name>" or "pass:<task>" (passblock.py). The reconciler probes every condition once
per tick (probe protocol: input [{"id": "cond:<name>", "name", "kind": "condition"}],
output {"cond:<name>": {"met": true}}; only a JSON true counts). A condition with no probe
is set by hand (`cond set <name> met|unmet`). A blocked task whose blockers are all met
conditions or landed tasks is auto-unblocked to the stage it was blocked from.
"""
import os
import shlex
import subprocess

import passblock
import probes
from landprobe import ProbeFailure
from ledger import Refused, get_task, iso, task_dict, validate_name, write_tx
from ops import apply_stage, check_blockers, move, reblock

STATES = ("met", "unmet")
FALLBACK_STAGE = "ready"
TEST_HOOK_ENV = "CFN_TASKS_TEST_HOOK_PRE_UNBLOCK"  # tests only: runs between snapshot and unblock write


def cond_add(conn, now, name, probe=None):
    validate_name("condition", name)
    if probe is not None:
        validate_name("probe", probe)
    with write_tx(conn):
        row = conn.execute("SELECT probe FROM conditions WHERE name=?", (name,)).fetchone()
        if row and row["probe"] != probe:
            raise Refused(f"condition exists unexpected=[{name} probe={row['probe']}]")
        if not row:
            conn.execute("INSERT INTO conditions(name, probe, state) VALUES(?,?,'unknown')", (name, probe))
            return True
    return False


def cond_set(conn, now, name, state):
    if state not in STATES:
        raise Refused(f"condition state unexpected=[{state}] allowed=[{', '.join(STATES)}]")
    with write_tx(conn):
        if not conn.execute("SELECT 1 FROM conditions WHERE name=?", (name,)).fetchone():
            raise Refused(f"unknown condition missing=[cond:{name}]")
        conn.execute("UPDATE conditions SET state=?, checked_at=? WHERE name=?", (state, iso(now), name))


def cond_list(conn):
    return [dict(r) for r in conn.execute("SELECT name, probe, state, checked_at FROM conditions ORDER BY name")]


def split_by(values):
    """--by takes repeats and comma lists."""
    return [v.strip() for value in values for v in value.split(",") if v.strip()]


def block(conn, policy, repo, now, raw, by, reason=None, until=None):
    """block: enter blocked (needs --reason and --until), or on a blocked task replace blocked_by."""
    blockers = split_by(by)
    if not blockers:
        raise Refused("block needs blockers missing=[--by]")
    task = task_dict(get_task(conn, raw))
    if task["stage"] == "blocked":
        return "blocked_by" if reblock(conn, now, task["id"], check_blockers(conn, blockers), reason, until) else False
    return move(conn, policy, repo, now, raw, "blocked", reason=reason, until=until, blocked_by=blockers)


def park(conn, policy, repo, now, raw, reason=None, until=None):
    return move(conn, policy, repo, now, raw, "parked", reason=reason, until=until)


def probe_all(tick):
    """Probe every condition once; returns {name: state} for this tick (written only with --act)."""
    rows = cond_list(tick.conn)
    states = {r["name"]: r["state"] for r in rows}
    by_probe = {}
    for r in rows:
        if r["probe"]:
            by_probe.setdefault(r["probe"], []).append(r["name"])
    for name, conds in sorted(by_probe.items()):
        inputs = [{"id": f"cond:{c}", "name": c, "kind": "condition"} for c in conds]
        try:
            result = probes.run(name, tick.repo, tick.policy, inputs)
        except ProbeFailure as exc:
            tick._probe_failed(name, [i["id"] for i in inputs], str(exc))
            states.update({c: "error" for c in conds})
            continue
        for c in conds:
            got = result.get(f"cond:{c}")
            states[c] = "met" if isinstance(got, dict) and got.get("met") is True else "unmet"
        if tick.act:
            with write_tx(tick.conn):
                for c in conds:
                    tick.conn.execute("UPDATE conditions SET state=?, checked_at=? WHERE name=?",
                                      (states[c], iso(tick.now), c))
    return states


def blocked_from(conn, task_id):
    row = conn.execute("SELECT from_stage FROM events WHERE task_id=? AND to_stage='blocked' AND from_stage IS NOT NULL"
                       " ORDER BY seq DESC LIMIT 1", (task_id,)).fetchone()
    stage = row["from_stage"] if row else None
    return stage if stage and stage not in ("blocked", "landed", "dropped") else FALLBACK_STAGE


def satisfied(tick, task, states):
    """{blocker: evidence} when every blocker is a met condition, a landed task or a proved
    pass:<task> candidate, else None."""
    out = {}
    for b in task["blocked_by"]:
        if b.startswith("cond:"):
            if states.get(b[len("cond:"):]) != "met":
                return None
            out[b] = "met"
        elif passblock.is_pass(b):
            met, detail = passblock.check(tick, b)
            if not met:
                return None
            out[b] = detail
        elif tick._landed(b):
            out[b] = "landed"
        else:
            return None
    return out or None


def unblock(tick, task, evidence, states):
    """Move a blocked task back; blockers are re-read and re-checked inside the write."""
    target = blocked_from(tick.conn, task["id"])
    if target in tick.policy["disabled_stages"]:
        target = "planned"
    blockers = ", ".join(sorted(evidence))
    if not tick.act:
        tick.lines.append(f"UNBLOCK {task['id']} blocked -> {target} blockers=[{blockers}] (dry)")
        if target in ("planned", "ready"):
            tick.would_ready.append((task["id"], target))
        return
    hook = os.environ.get(TEST_HOOK_ENV)
    if hook:
        subprocess.run(shlex.split(hook), check=False, capture_output=True)
    with write_tx(tick.conn):
        current = task_dict(get_task(tick.conn, task["id"]))
        if current["stage"] != "blocked":
            tick.lines.append(f"SKIP {task['id']} unblock: stage changed unexpected=[{current['stage']}]")
            return
        if sorted(current["blocked_by"]) != sorted(task["blocked_by"]) or not satisfied(tick, current, states):
            tick.lines.append(f"SKIP {task['id']} unblock: blockers changed since snapshot "
                              f"unexpected=[{', '.join(current['blocked_by'])}]")
            return
        apply_stage(tick.conn, tick.policy, current, target, tick.now, evidence={"unblocked_by": evidence},
                    who="cfn-tasks-reconcile", note="auto unblock: blockers satisfied")
    tick.acted += 1
    tick.lines.append(f"UNBLOCK {task['id']} blocked -> {target} blockers=[{blockers}]")


__all__ = ["cond_add", "cond_set", "cond_list", "block", "park", "probe_all", "satisfied", "unblock"]
