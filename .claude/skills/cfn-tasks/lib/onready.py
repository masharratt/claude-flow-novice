"""on_ready hook (plan-as-queue piece B).

Policy "on_ready": <command>. reconcile --act runs it once per transition of a task into the
ready set (planned or ready) from outside it: an import or add of an unblocked row, an
auto-unblock, a manual move. planned <-> ready is not a new transition. The task JSON goes on
stdin. Dedup is on the stage event's seq, persisted in on_ready_runs, so a rerun never fires
the same transition twice.

Exit 0: done (recorded). Exit 75: retry next tick (no alert). Any other exit, a timeout or a
failure to start: recorded, alerted through the reconciler's ladder (kind on-ready-failed) and
retried after ladder.l2_after_minutes, doubling per failure (capped at a day), never faster than
the ladder. A run left "running" by a crashed tick is read as a failure, not re-fired at once.

Dry (no --act): WOULD-READY lines only, including tasks this tick would unblock.
on_ready_paused: true, or a file on_ready.stop next to the ledger: nothing fires, one line says why.
"""
import json
import os
import shlex
import signal
import subprocess
import tempfile

from ledger import add_event, iso, parse_time, task_dict, write_tx

READY_STAGES = ("planned", "ready")
STOP_FILE = "on_ready.stop"
EXIT_RETRY = 75
KIND = "on-ready-failed"
MAX_BACKOFF_S = 86400
OUTPUT_TAIL = 200


def ledger_dir(conn):
    row = conn.execute("PRAGMA database_list").fetchone()
    return os.path.dirname(os.path.abspath(row["file"])) if row and row["file"] else None


def entry_event(conn, task_id):
    """The event that put the task into the ready set (newest entry from outside it)."""
    marks = ",".join("?" * len(READY_STAGES))
    return conn.execute(
        f"SELECT seq, at, from_stage, to_stage, field, evidence FROM events WHERE task_id=?"
        f" AND field IN ('created','stage') AND to_stage IN ({marks})"
        f" AND (from_stage IS NULL OR from_stage NOT IN ({marks})) ORDER BY seq DESC LIMIT 1",
        (task_id, *READY_STAGES, *READY_STAGES)).fetchone()


def _run_row(conn, seq):
    return conn.execute("SELECT * FROM on_ready_runs WHERE seq=?", (seq,)).fetchone()


def backoff_s(policy, failures):
    base = int(policy["ladder"]["l2_after_minutes"]) * 60
    return min(base * 2 ** max(failures - 1, 0), max(base, MAX_BACKOFF_S))


def payload(task, event, attempt, ledger):
    evidence = json.loads(event["evidence"]) if event["evidence"] else {}
    keys = ("id", "title", "group", "stage", "owner", "attrs", "refs", "deps", "plan_start", "plan_end",
            "estimate", "notes", "project")
    return {**{k: task.get(k) for k in keys}, "event_seq": event["seq"],
            "entered": {"at": event["at"], "from_stage": event["from_stage"], "to_stage": event["to_stage"],
                        "field": event["field"]},
            "unblock_evidence": evidence.get("unblocked_by"), "attempt": attempt, "ledger": ledger}


def execute(cmd, data, timeout, cwd):
    """(exit code or None, why) for one hook run.

    Output goes to a temp file, not a pipe: a worker the hook starts in the background may keep
    the hook's stdout open, and reconcile must not wait for it. The hook runs in its own process
    group; a timeout kills the group.
    """
    with tempfile.TemporaryFile() as out:
        try:
            proc = subprocess.Popen(shlex.split(cmd), stdin=subprocess.PIPE, stdout=out, stderr=out,
                                    cwd=cwd if cwd and os.path.isdir(cwd) else None, start_new_session=True)
        except (OSError, ValueError) as exc:
            return None, f"could not start: {exc}"
        try:
            proc.communicate(json.dumps(data, sort_keys=True).encode("utf-8"), timeout=timeout)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except OSError:
                pass
            proc.wait()
            return None, f"timeout after {timeout}s"
        except BrokenPipeError:
            proc.wait()
        out.seek(0)
        tail = " ".join(out.read().decode("utf-8", "replace").split())[-OUTPUT_TAIL:]
    return proc.returncode, tail


class OnReady:
    def __init__(self, tick):
        self.tick, self.conn, self.policy, self.now = tick, tick.conn, tick.policy, tick.now
        self.cmd = self.policy.get("on_ready")
        self.ledger = ledger_dir(self.conn)

    def stopped(self):
        """Why nothing fires this tick, or None."""
        if self.policy.get("on_ready_paused"):
            return "paused by policy on_ready_paused=true"
        stop = os.path.join(self.ledger, STOP_FILE) if self.ledger else None
        if stop and os.path.exists(stop):
            return f"stopped by stop file {stop}"
        return None

    def candidates(self):
        """[(task, entry event, run row or None)] for tasks now in the ready set."""
        marks = ",".join("?" * len(READY_STAGES))
        rows = self.conn.execute(f"SELECT * FROM tasks WHERE stage IN ({marks}) ORDER BY id", READY_STAGES)
        out = []
        for task in (task_dict(r) for r in rows.fetchall()):
            event = entry_event(self.conn, task["id"])
            if event:
                out.append((task, event, _run_row(self.conn, event["seq"])))
        return out

    def run(self):
        if not self.cmd:
            return
        lines, why = self.tick.lines, self.stopped()
        due = []
        for task, event, row in self.candidates():
            if row and row["state"] == "done":
                continue
            if row and row["state"] == "running":
                row = self._interrupted(task, event, row)
            if row and row["state"] == "failed":
                if parse_time(row["next_at"]) > self.now or why:
                    self._alert(task, row)
                    continue
            due.append((task, event, row))
        if why:
            lines.append(f"ON-READY {why}: due=[{', '.join(t['id'] for t, _, _ in due)}] not fired")
            return
        if not self.tick.act:
            for task, event, _ in due:
                lines.append(f"WOULD-READY {task['id']} seq={event['seq']} stage={task['stage']} (dry)")
            for task_id, target in self.tick.would_ready:
                lines.append(f"WOULD-READY {task_id} stage={target} after unblock (dry)")
            return
        for task, event, row in due:
            self._fire(task, event, row)

    def _interrupted(self, task, event, row):
        """A run still 'running' at tick start was cut off by a crashed tick: a failure."""
        if not self.tick.act:
            return {**dict(row), "state": "failed", "next_at": row["last_at"]}
        failures = row["failures"] + 1
        with write_tx(self.conn):
            self.conn.execute("UPDATE on_ready_runs SET state='failed', failures=?, exit=NULL, note=?, next_at=?"
                              " WHERE seq=?", (failures, "previous run interrupted",
                                               iso(self.now + backoff_s(self.policy, failures)), row["seq"]))
        return _run_row(self.conn, event["seq"])

    def _claim(self, task, event, row):
        attempt = (row["attempts"] if row else 0) + 1
        with write_tx(self.conn):
            if row:
                self.conn.execute("UPDATE on_ready_runs SET state='running', attempts=?, last_at=? WHERE seq=?",
                                  (attempt, iso(self.now), event["seq"]))
            else:
                self.conn.execute("INSERT INTO on_ready_runs(seq, task_id, state, attempts, first_at, last_at)"
                                  " VALUES(?,?,'running',?,?,?)",
                                  (event["seq"], task["id"], attempt, iso(self.now), iso(self.now)))
        return attempt

    def _fire(self, task, event, row):
        seq = event["seq"]
        attempt = self._claim(task, event, row)
        timeout = int(self.policy.get("on_ready_timeout_s") or 120)
        code, why = execute(self.cmd, payload(task, event, attempt, self.ledger), timeout, self.tick.repo)
        self.tick.acted += 1
        if code == 0:
            with write_tx(self.conn):
                self.conn.execute("UPDATE on_ready_runs SET state='done', exit=0, note=NULL, next_at=NULL"
                                  " WHERE seq=?", (seq,))
                self.conn.execute("DELETE FROM alerts WHERE task_id=? AND key LIKE ?", (task["id"], f"{KIND}|%"))
                add_event(self.conn, task["id"], self.now, field="on_ready", new="done",
                          evidence={"event_seq": seq, "exit": 0, "attempt": attempt}, who="cfn-tasks-reconcile")
            self.tick.lines.append(f"READY {task['id']} seq={seq} exit=0 attempt={attempt}")
            return
        if code == EXIT_RETRY:
            with write_tx(self.conn):
                self.conn.execute("UPDATE on_ready_runs SET state='retry', exit=?, note=?, next_at=NULL WHERE seq=?",
                                  (code, why or None, seq))
            self.tick.lines.append(f"READY-RETRY {task['id']} seq={seq} exit=75 attempt={attempt} (retry next tick)")
            return
        failures = (row["failures"] if row else 0) + 1
        next_at = self.now + backoff_s(self.policy, failures)
        note = f"exit={code}" if code is not None else why
        if code is not None and why:
            note += f" {why}"
        with write_tx(self.conn):
            self.conn.execute("UPDATE on_ready_runs SET state='failed', failures=?, exit=?, note=?, next_at=?"
                              " WHERE seq=?", (failures, code, note, iso(next_at), seq))
        self.tick.lines.append(f"READY-FAIL {task['id']} seq={seq} {note} attempt={attempt} next={iso(next_at)}")
        self._alert(task, _run_row(self.conn, seq))

    def _alert(self, task, row):
        what = f"exit={row['exit']}" if row["exit"] is not None else (row["note"] or "failed")
        self.tick.ladder(task, KIND, [f"on_ready {what} (seq {row['seq']}, failures {row['failures']},"
                                      f" next try {row['next_at']})"])


def run(tick):
    OnReady(tick).run()


__all__ = ["run", "READY_STAGES", "STOP_FILE", "EXIT_RETRY", "KIND", "entry_event", "backoff_s"]
