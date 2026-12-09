"""Reconciler: compare the ledger with probe evidence, auto-move on proof, walk the ladder.

Ladder per breach (one step per tick per task, deduped in alerts, keyed by
kind|owner|deadline so it resets only when stage, owner or deadline changes):
  L1 mail the owner role (grouped: one mail per recipient per tick, only when the set
     of undelivered breaches is non-empty) ->
  L2 after ladder.l2_after_minutes, mail the fallback role. (Phase A: no reassignment,
     no action executor, no digest; see docs/FEATURE_cfn-tasks.md "Rollout".)
Dry by default: without --act nothing is written and mail is only printed.
"""
import json
import os
import shlex
import subprocess
import time

import conditions
import onready
import probes
from landprobe import ProbeFailure
from ledger import TERMINAL, iso, parse_time, task_dict, write_tx
from ops import all_tasks, apply_stage, overdue
from policy import address, probe_for, stage_conf

# cfn: no rework auto-land, add "rework" once the Phase B merge-tree probe exists
AUTO_LAND_FROM = ("passed", "landing")
TEST_HOOK_ENV = "CFN_TASKS_TEST_HOOK_PRE_AUTOLAND"
CLI = "$HOME/.claude/skills/cfn-tasks/cli/cfn-tasks"
MAIL_TIMEOUT_S = 60


class Tick:
    def __init__(self, conn, policy, repo, now, act):
        self.conn, self.policy, self.repo, self.now, self.act = conn, policy, repo, now, act
        self.lines, self.breaches, self.acted, self.probe_failures, self.moved = [], [], 0, 0, 0
        self.would_ready = []  # (task id, stage) a dry tick would unblock into the ready set

    # -------------------------------------------------------------- alerts
    def _alert(self, task_id, stage, key):
        return self.conn.execute("SELECT * FROM alerts WHERE task_id=? AND stage=? AND key=?",
                                 (task_id, stage, key)).fetchone()

    def _bump(self, task_id, stage, key, level):
        """Upsert an alert row and return its count after this tick."""
        row = self._alert(task_id, stage, key)
        if not self.act:
            return (row["count"] + 1) if row else 1
        with write_tx(self.conn):
            if row:
                self.conn.execute("UPDATE alerts SET count=count+1, last_at=? WHERE task_id=? AND stage=? AND key=?",
                                  (iso(self.now), task_id, stage, key))
            else:
                self.conn.execute("INSERT INTO alerts(task_id, stage, level, key, first_at, last_at, count)"
                                  " VALUES(?,?,?,?,?,?,1)", (task_id, stage, level, key, iso(self.now), iso(self.now)))
        return (row["count"] + 1) if row else 1

    def _clear(self, task_id, stage, key):
        if self.act:
            with write_tx(self.conn):
                self.conn.execute("DELETE FROM alerts WHERE task_id=? AND stage=? AND key=?", (task_id, stage, key))

    # -------------------------------------------------------------- probes
    def run_probes(self, open_tasks):
        """Return (facts by task id, set of skipped task ids)."""
        by_probe = {}
        for task in open_tasks:
            name = probe_for(self.policy, task)
            if name:
                by_probe.setdefault(name, []).append(task)
        facts, skipped = {}, set()
        for name, tasks in sorted(by_probe.items()):
            try:
                result = probes.run(name, self.repo, self.policy, tasks)
            except ProbeFailure as exc:
                self._probe_failed(name, [t["id"] for t in tasks], str(exc))
                skipped.update(t["id"] for t in tasks)
                continue
            self._clear(f"probe:{name}", "probe", "probe-failure")
            for task in tasks:
                got = result.get(task["id"])
                if not isinstance(got, dict) or got.get("error"):
                    why = got.get("error") if isinstance(got, dict) else "no facts returned"
                    self._probe_failed(name, [task["id"]], why)
                    skipped.add(task["id"])
                else:
                    facts[task["id"]] = got
        return facts, skipped

    def _probe_failed(self, name, ids, why):
        self.probe_failures += 1
        count = self._bump(f"probe:{name}", "probe", "probe-failure", 1)
        self.lines.append(f"PROBE-FAIL {name} tasks=[{', '.join(ids)}] count={count} error={why}")

    # -------------------------------------------------------------- breaches
    def find_breaches(self, task, facts, skipped):
        """List of (kind, missing) for one open task this tick."""
        out = []
        k_ticks = int(self.policy["probe_skip_breach_ticks"])
        if task["id"] in skipped:
            count = self._bump(task["id"], task["stage"], "probe-skip", 0)
            if count >= k_ticks:
                out.append(("probe-skipped", [f"probe evidence ({count} ticks skipped, limit {k_ticks})"]))
            return out
        if task["id"] in facts:
            self._clear(task["id"], task["stage"], "probe-skip")
        if overdue(task, self.now):
            out.append(("deadline", (facts.get(task["id"]) or {}).get("missing") or [f"exit from {task['stage']}"]))
        conf = stage_conf(self.policy, task["stage"])
        if conf.get("sla_minutes") is not None and not task["owner"]:
            out.append(("no-owner", ["owner"]))
        if task["stage"] == "blocked":
            missing = [name for name, val in (("until", task["until_at"]), ("blocked_by", task["blocked_by"]))
                       if not val]
            if missing:
                out.append(("blocked-incomplete", missing))
            landed = [d for d in task["blocked_by"] if not d.startswith(("cond:", "pass:")) and self._landed(d)]
            if landed:
                out.append(("dep-landed", [f"unblock (dep landed: {', '.join(landed)})"]))
        cap = self._alert(task["id"], task["stage"], f"snooze-cap|{task['owner']}|{task['deadline_at']}")
        if cap:
            out.append(("snooze-cap", ["a decision (snooze cap reached)"]))
        return out

    def _landed(self, dep):
        """Landed on proof. An --history row stored landed with land_verified=0 never counts."""
        row = self.conn.execute("SELECT t.stage, t.land_verified FROM aliases a JOIN tasks t ON t.id=a.task_id"
                                " WHERE a.alias=lower(?)", (dep,)).fetchone()
        return bool(row and row["stage"] == "landed" and row["land_verified"] != 0)

    def ladder(self, task, kind, missing):
        key = f"{kind}|{task['owner']}|{task['deadline_at']}"
        row = self._alert(task["id"], task["stage"], key)
        level, delivered, due = 1, [], []
        if row:
            level, delivered = row["level"], json.loads(row["delivered_to"])
            fresh = row["last_at"] == iso(self.now)
            delay = int(self.policy["ladder"]["l2_after_minutes"]) * 60
            if not fresh and level < 2 and self.now - parse_time(row["first_at"]) >= delay:
                level = 2
            if self.act and not fresh:
                with write_tx(self.conn):
                    self.conn.execute("UPDATE alerts SET count=count+1, last_at=?, level=?"
                                      " WHERE task_id=? AND stage=? AND key=?",
                                      (iso(self.now), level, task["id"], task["stage"], key))
        elif self.act:
            with write_tx(self.conn):
                self.conn.execute("INSERT INTO alerts(task_id, stage, level, key, first_at, last_at, count)"
                                  " VALUES(?,?,1,?,?,?,1)", (task["id"], task["stage"], key, iso(self.now), iso(self.now)))
        owner_addr = address(self.policy, task["owner"] or task["fallback"] or self.policy["default_role"])
        fallback_addr = address(self.policy, task["fallback"] or self.policy["default_role"])
        due.append(("L1", owner_addr))
        if level >= 2:
            due.append(("L2", fallback_addr))
        breach = {"task": task, "kind": kind, "missing": missing, "key": key, "level": level,
                  "delivered": delivered,
                  "pending": [(lvl, addr) for lvl, addr in due if addr and f"{lvl}:{addr}" not in delivered],
                  "recipients": [(lvl, addr) for lvl, addr in due if addr]}
        self.breaches.append(breach)
        self.lines.append(
            f"BREACH {task['id']} kind={kind} stage={task['stage']} owner={task['owner'] or '-'} "
            f"since={task['stage_since']} deadline={task['deadline_at'] or '-'} level=L{level} "
            f"missing=[{', '.join(missing)}] unexpected=[]")

    # -------------------------------------------------------------- mail
    def deliver(self):
        """One mail per recipient per tick, sent only if that recipient has an undelivered breach."""
        groups = {}
        for breach in self.breaches:
            for lvl, addr in breach["recipients"]:
                groups.setdefault(addr, []).append((lvl, breach))
        mail = self.policy["mail"]
        for addr, items in sorted(groups.items()):
            if not any((lvl, addr) in b["pending"] for lvl, b in items):
                continue
            text = self._mail_text(addr, items)
            ids = sorted({b["task"]["id"] for _, b in items})
            if not (self.act and mail.get("enabled")):
                # Dry: print the group once. "D" markers (not "L") record it was shown, so a later
                # switch-on of mail still delivers it; without --act nothing is recorded.
                if self.act and not any(f"D{lvl}:{addr}" not in b["delivered"] for lvl, b in items):
                    continue
                self.lines.append(f"MAIL dry to={addr} tasks=[{', '.join(ids)}]")
                self.lines.extend("  " + line for line in text.splitlines())
                if self.act:
                    self._mark(items, addr, "D")
                continue
            cmd = os.environ.get("CFN_TASKS_MAIL_CMD") or mail.get("command") or \
                os.path.expanduser("~/.claude/skills/cfn-mailbox/mailbox.sh") + " send"
            # "--" ends mailbox.sh send's flag parsing, so an address can never act as a flag.
            argv = shlex.split(cmd) + ["--kind", mail.get("kind") or "ask", "--", addr, text]
            try:
                proc = subprocess.run(argv, capture_output=True, text=True, encoding="utf-8",
                                      errors="replace", timeout=MAIL_TIMEOUT_S)
                ok, why = proc.returncode == 0, proc.stderr.strip()[:200]
            except (OSError, subprocess.TimeoutExpired) as exc:
                ok, why = False, str(exc)
            if not ok:
                self.lines.append(f"MAIL-FAIL to={addr} tasks=[{', '.join(ids)}] error={why}")
                continue
            self.acted += 1
            self.lines.append(f"MAIL sent to={addr} tasks=[{', '.join(ids)}]")
            self._mark(items, addr, "")

    def _mark(self, items, addr, prefix):
        with write_tx(self.conn):
            for lvl, b in items:
                row = self._alert(b["task"]["id"], b["task"]["stage"], b["key"])
                done = sorted(set(json.loads(row["delivered_to"])) | {f"{prefix}{lvl}:{addr}"})
                self.conn.execute("UPDATE alerts SET delivered_to=? WHERE task_id=? AND stage=? AND key=?",
                                  (json.dumps(done), b["task"]["id"], b["task"]["stage"], b["key"]))

    def _mail_text(self, addr, items):
        lines = [f"cfn-tasks: {len(items)} open breach(es) for {addr}. Mail never closes a task; only the CLI does."]
        for lvl, b in items:
            t = b["task"]
            lines.append(f"- [{lvl}] {shlex.quote(t['id'])} {b['kind']} stage={t['stage']} owner={t['owner'] or '-'} "
                         f"deadline={t['deadline_at'] or '-'} missing=[{', '.join(b['missing'])}]")
        # Hints once per group, not per task.
        lines.append(f"To resolve: {CLI} move <id> landed (land-probed stages) or {CLI} move <id> <stage>; "
                     f"to push back: {CLI} snooze <id> --minutes 120 --reason '<why>' (2 per stage).")
        return "\n".join(lines)

    def _auto_land(self, task, facts):
        """Move to landed only if the stage is still what the probe saw (re-read inside the tx)."""
        hook = os.environ.get(TEST_HOOK_ENV)
        if hook:
            subprocess.run(shlex.split(hook), check=False, capture_output=True)
        with write_tx(self.conn):
            row = self.conn.execute("SELECT * FROM tasks WHERE id=?", (task["id"],)).fetchone()
            current = task_dict(row) if row else None
            if current is None or current["stage"] != task["stage"]:
                now_stage = current["stage"] if current else "gone"
                self.lines.append(f"SKIP {task['id']} auto-land: stage changed since snapshot "
                                  f"unexpected=[{task['stage']} -> {now_stage}]")
                return
            apply_stage(self.conn, self.policy, current, "landed", self.now, evidence=facts,
                        who="cfn-tasks-reconcile", note="auto move on land probe")
        self.moved += 1
        self.acted += 1
        self.lines.append(f"MOVE {task['id']} {current['stage']} -> landed method={facts.get('method')} "
                          f"ref_age={facts.get('ref_age_seconds')}s")

    # -------------------------------------------------------------- tick
    def run(self):
        tasks = all_tasks(self.conn)
        open_tasks = [t for t in tasks if t["stage"] not in TERMINAL]
        facts, skipped = self.run_probes(open_tasks)
        cond_states = conditions.probe_all(self)
        for task in open_tasks:
            if task["stage"] == "blocked" and task["id"] not in skipped:
                cleared = conditions.satisfied(self, task, cond_states)
                if cleared:
                    conditions.unblock(self, task, cleared, cond_states)
                    continue
            got = facts.get(task["id"]) or {}
            if got.get("landed") is True and task["stage"] in AUTO_LAND_FROM:
                if not self.act:
                    self.lines.append(f"MOVE {task['id']} {task['stage']} -> landed method={got.get('method')} "
                                      f"ref_age={got.get('ref_age_seconds')}s (dry)")
                    continue
                self._auto_land(task, got)
                continue
            for kind, missing in self.find_breaches(task, facts, skipped):
                self.ladder(task, kind, missing)
        onready.run(self)
        self.deliver()
        open_after = len(open_tasks) - self.moved
        return {"tasks": len(tasks), "open": open_after, "breaches": len(self.breaches),
                "acted": self.acted, "probe_failures": self.probe_failures}


def summary_line(s):
    return (f"tasks={s['tasks']} open={s['open']} breaches={s['breaches']} "
            f"acted={s['acted']} probe_failures={s['probe_failures']}")


def heartbeat(path, summary, code, now):
    """The reconciler's own heartbeat, for the project's dead-man check."""
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    tmp = f"{path}.tmp{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump({"at": iso(time.time()), "ledger_now": iso(now), "exit": code, **summary}, fh)
    os.replace(tmp, path)


def quiet_line(breach, now):
    """BREACH <id> stage owner age over-SLA, nothing else (reconcile --quiet)."""
    t = breach["task"]
    age = (now - parse_time(t["stage_since"])) / 3600
    deadline = parse_time(t["deadline_at"])
    over = f"{(now - deadline) / 3600:.1f}h" if deadline else "-"
    if t["stage"] == "blocked":
        blocker = f"blocked_by=[{', '.join(t['blocked_by'])}]"
    else:
        blocker = f"waiting_on={t['owner'] or t['fallback'] or '-'}"
    if t["reason"]:
        blocker += f" reason={shlex.quote(t['reason'])}"
    return (f"BREACH {t['id']} stage={t['stage']} owner={t['owner'] or '-'} age={age:.1f}h "
            f"over_sla={over} kind={breach['kind']} {blocker}")


def reconcile(conn, policy, repo, now, act, quiet=False):
    tick = Tick(conn, policy, repo, now, act)
    summary = tick.run()
    code = 1 if summary["breaches"] or summary["probe_failures"] else 0
    lines = [quiet_line(b, now) for b in tick.breaches] if quiet else tick.lines
    return lines, summary, code


__all__ = ["reconcile", "summary_line", "heartbeat"]
