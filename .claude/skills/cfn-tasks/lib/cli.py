"""cfn-tasks CLI: the single writer of the task ledger. Everything else reads.

Exit codes: 0 ok, 1 refused / breaches, 2 ledger unreadable, zero tasks read, or bad usage.
"""
import fcntl
import json
import os
import sqlite3
import sys

import conditions
import discover
import held
import importer
import ops
import planning
import probes
import proof
import queries
import reconcile as rec
from cliargs import build_parser
from landprobe import ProbeFailure
from ledger import LedgerError, Refused, connect, now_epoch, parse_time, repo_dir, resolve_ledger, set_actor
from policy import load as load_policy, policy_path

WRITERS = ("add", "move", "block", "park", "set", "evidence", "assign", "note", "snooze", "import", "owner")


def cmd_reconcile(args, repo, policy, path, now, rule):
    hb = os.environ.get("CFN_TASKS_HEARTBEAT") or policy.get("heartbeat_file") or \
        os.path.join(os.path.dirname(os.path.abspath(path)), "reconcile.heartbeat")
    empty = {"tasks": 0, "open": 0, "breaches": 0, "acted": 0, "probe_failures": 0}
    lock_dir = os.path.dirname(os.path.abspath(path))
    lock = None
    if os.path.isdir(lock_dir):
        lock = open(f"{path}.reconcile.lock", "a", encoding="utf-8")  # noqa: SIM115 held for the run
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print("reconcile already running")
            return 0
    try:
        conn = connect(path, create=False, rule=rule, upgrade=args.act)  # dry never migrates
        pre, pre_code = _discover_first(conn, policy, repo, now, path, args.act)
        lines, summary, code = rec.reconcile(conn, policy, repo, now, args.act, quiet=args.quiet)
        lines, code = pre + lines, max(code, pre_code)
    except LedgerError as exc:
        lines, summary, code = [f"LEDGER {exc}"], empty, 2
    except sqlite3.Error as exc:
        lines, summary, code = [f"LEDGER ledger error: {_one_line(exc)}"], empty, 2
    if summary["tasks"] == 0:
        code = 2
    rec.heartbeat(hb, summary, code, now)
    line = rec.summary_line(summary)
    if args.json:
        print(json.dumps({"lines": lines, "summary": summary, "exit": code}, indent=2))
        print(line, file=sys.stderr)
    else:
        for item in lines:
            print(item)
        print(line)
    return code


def _discover_first(conn, policy, repo, now, path, act):
    """policy discover_on_reconcile: discover --apply at the start of reconcile --act (inside its lock)."""
    if not (act and policy.get("discover_on_reconcile")):
        return [], 0
    lines, counts, code = discover.run(conn, policy, repo, now, path, apply=True)
    # A dead source is a probe-style failure here: reported, exit 1 at most (2 stays "ledger unreadable").
    lines = [f"PROBE-FAIL discover:{ln.split()[1].split('=', 1)[1]} dead {' '.join(ln.split()[2:])}"
             if ln.startswith("DEAD ") else ln for ln in lines]
    return [*lines, f"DISCOVER {discover.summary_line(counts)}"], min(code, 1)


def cmd_discover(args, repo, policy, path, now, rule):
    """Dry by default (one rolled-back transaction; a missing ledger is read as an empty one)."""
    discover.load_sources(policy, only=args.source)  # validate config/filter before creating a ledger
    if args.apply:
        conn = connect(path, create=True, rule=rule)
    elif os.path.exists(path):
        conn = connect(path, create=False, rule=rule, upgrade=False)
    else:
        conn = connect(":memory:", create=True, rule=rule)
    lines, counts, code = discover.run(conn, policy, repo, now, path, args.apply, only=args.source)
    line = discover.summary_line(counts)
    if args.json:
        print(json.dumps({"lines": lines, "summary": counts, "exit": code}, indent=2))
        print(line, file=sys.stderr)
        return code
    if not args.apply:
        print("discover dry: nothing written (--apply to write)")
    for item in lines:
        print(item)
    print(line)
    return code


def cmd_read(args, policy, path, rule, now):
    """status / query: read-only connection, exit 2 on zero tasks."""
    conn = queries.connect_ro(path, rule)
    if args.cmd == "status":
        data = queries.status(conn, now, owner=args.owner, stage=args.stage)
        print(json.dumps(data, indent=2) if args.json else queries.status_text(data))
        return 2 if conn.execute("SELECT count(*) FROM tasks").fetchone()[0] == 0 else 0
    cols, rows = queries.run_query(conn, policy, args.name)
    print(queries.render(cols, rows, args.json))
    return 0


def _one_line(exc):
    return " ".join(str(exc).split())


def _writer(args):
    if args.cmd in WRITERS:
        return True
    return (args.cmd == "held" and args.held_cmd != "list") or (args.cmd == "cond" and args.cond_cmd != "list")


def _tsv(rows, cols):
    out = ["\t".join(cols)]
    out += ["\t".join("-" if r.get(c) is None else str(r[c]) for c in cols) for r in rows]
    return "\n".join(out)


def cmd_import(conn, policy, repo, now, args):
    with open(args.path, encoding="utf-8") as fh:
        items = json.load(fh)
    if not isinstance(items, list):
        raise Refused(f"import expects a JSON list missing=[list in {args.path}]")
    report = importer.import_json(conn, policy, repo, now, items, seed=args.seed, source=args.path,
                                  since_now=args.since_now, history=args.history,
                                  base_dir=os.path.dirname(os.path.abspath(args.path)))
    for warning in report["warnings"]:
        print(warning)
    for key in importer.REPORT_KEYS:
        print(f"{key}=[{', '.join(report[key])}]")
    print(f"rows={len(items)} " + " ".join(f"{k}={len(report[k])}" for k in importer.REPORT_KEYS))
    print(f"missing=[{', '.join(report['held'])}] unexpected=[{', '.join(report['refused'])}] "
          f"collisions=[{', '.join(report['collisions'])}]")
    if not items:
        return 2
    return 1 if report["refused"] or report["collisions"] else 0


def cmd_held(conn, policy, repo, now, args):
    if args.held_cmd == "list":
        rows = held.held_list(conn)
        print(_tsv(rows, ("import_id", "reason", "source", "first_at", "last_at")))
        print(f"held={len(rows)}")
    elif args.held_cmd == "bind":
        print(f"bound {args.held_id} -> {held.held_bind(conn, now, args.held_id, args.task_id)}")
    elif args.held_cmd == "create":
        task_id, warning = held.held_create(conn, policy, repo, now, args.held_id, args.since_now)
        if warning:
            print(warning)
        print(f"created {task_id} from held {args.held_id}")
    else:
        held.held_drop(conn, now, args.held_id, args.reason)
        print(f"dropped held {args.held_id}")
    return 0


def cmd_cond(conn, now, args):
    if args.cond_cmd == "list":
        rows = conditions.cond_list(conn)
        print(_tsv(rows, ("name", "probe", "state", "checked_at")))
        print(f"conditions={len(rows)}")
    elif args.cond_cmd == "add":
        added = conditions.cond_add(conn, now, args.name, args.probe)
        print(f"{'added' if added else 'unchanged'} cond:{args.name}")
    else:
        conditions.cond_set(conn, now, args.name, args.state)
        print(f"cond:{args.name} -> {args.state}")
    return 0


def _moved(task_id, stage, result):
    if result == "blocked_by":
        return f"updated {task_id} blocked_by (still blocked)"
    return f"moved {task_id} -> {stage}" if result else f"unchanged {task_id} already {stage}"


def cmd_write(conn, policy, repo, now, args):
    kv = planning.kv_pairs
    if args.cmd == "add":
        refs = {k: v for k, v in (("sha", args.sha), ("branch", args.branch)) if v}
        refs.update(kv(args.ref, "--ref"))
        plan = {k: v for k, v in (("group", args.group), ("plan_start", args.plan_start),
                                  ("plan_end", args.plan_end), ("estimate", args.estimate),
                                  ("notes", args.notes), ("attrs", args.attrs)) if v is not None}
        ops.add(conn, policy, repo, now, task_id=args.id, title=args.title, stage=args.stage, owner=args.owner,
                refs=refs, aliases=args.alias, deps=args.dep, project=args.project, stage_since=args.since,
                until=args.until, reason=args.reason, plan=plan)
        print(f"added {args.id}")
    elif args.cmd == "move":
        moved = ops.move(conn, policy, repo, now, args.id, args.stage, evidence=kv(args.evidence, "--evidence"),
                         reason=args.reason, until=args.until, blocked_by=args.blocked_by,
                         refs=kv(args.ref, "--ref"))
        print(_moved(args.id, args.stage, moved))
    elif args.cmd == "block":
        moved = conditions.block(conn, policy, repo, now, args.id, args.by, args.reason, args.until)
        print(_moved(args.id, "blocked", moved))
    elif args.cmd == "park":
        print(_moved(args.id, "parked", conditions.park(conn, policy, repo, now, args.id, args.reason, args.until)))
    elif args.cmd == "set":
        fields = kv(args.fields)
        fields.update({f"attrs.{k}": v for k, v in kv(args.attr, "--attr").items()})
        task_id, changed = planning.set_fields(conn, now, args.id, fields, kv(args.ref, "--ref"))
        print(f"{'set' if changed else 'unchanged'} {task_id}")
    elif args.cmd == "evidence":
        print(f"evidence {planning.evidence(conn, policy, now, args.id, kv(args.pairs))}")
    elif args.cmd == "assign":
        ops.assign(conn, policy, now, args.id, args.owner, args.deadline)
        print(f"assigned {args.id} -> {args.owner}")
    elif args.cmd == "owner":
        changed = ops.rename_owner(conn, now, args.old, args.new)
        print(f"renamed={len(changed)} {args.old} -> {args.new} fields=[{', '.join(changed)}]")
    elif args.cmd == "note":
        ops.note(conn, now, args.id, args.text)
        print(f"noted {args.id}")
    elif args.cmd == "snooze":
        until = now + args.minutes * 60 if args.minutes is not None else parse_time(args.until)
        used = ops.snooze(conn, policy, now, args.id, until, args.reason)
        print(f"snoozed {args.id} ({used} of {policy['snooze_cap_per_stage']} this stage)")
    elif args.cmd == "import":
        return cmd_import(conn, policy, repo, now, args)
    return 0


def cmd_list(conn, now, args):
    tasks = ops.all_tasks(conn)
    shown = [t for t in tasks if (not args.stage or t["stage"] == args.stage)
             and (not args.owner or t["owner"] == args.owner)
             and (not args.batch or t["refs"].get("batch") == args.batch)
             and (not args.group or t["group"] == args.group)
             and (not args.breach or ops.overdue(t, now))]
    for t in shown:
        print("\t".join(str(t[k] or "-") for k in ("id", "stage", "owner", "stage_since", "deadline_at", "title")))
    print(f"tasks={len(tasks)} shown={len(shown)}")
    return 2 if not tasks else 0


def run(argv):
    args = build_parser().parse_args(argv)
    who = getattr(args, "actor", None) or args.actor_global
    if who:
        set_actor(who)
    repo = repo_dir()
    now = now_epoch()
    policy = load_policy(repo)
    path, rule = resolve_ledger(repo, policy, policy_path(repo))
    if args.cmd == "where":
        print(json.dumps({"ledger": path, "ledger_rule": rule, **policy["_source"], "repo": repo}, indent=2))
        return 0
    if args.cmd == "proof":
        return proof.run_cli(args, repo, policy, now)
    if args.cmd == "reconcile":
        return cmd_reconcile(args, repo, policy, path, now, rule)
    if args.cmd == "discover":
        return cmd_discover(args, repo, policy, path, now, rule)
    if args.cmd == "probe":
        tasks = json.load(sys.stdin)
        print(json.dumps(probes.run(args.name, repo, policy, tasks), indent=2))
        return 0
    if args.cmd in ("status", "query"):
        return cmd_read(args, policy, path, rule, now)
    conn = connect(path, create=_writer(args), rule=rule)
    if args.cmd in WRITERS:
        return cmd_write(conn, policy, repo, now, args)
    if args.cmd == "held":
        return cmd_held(conn, policy, repo, now, args)
    if args.cmd == "cond":
        return cmd_cond(conn, now, args)
    if args.cmd == "show":
        print(json.dumps(ops.show(conn, args.id), indent=2, default=str))
    elif args.cmd == "export":
        tasks = ops.export(conn)
        print(json.dumps(planning.gantt_rows(tasks, now) if args.format == "gantt" else tasks, indent=2))
    elif args.cmd == "list":
        return cmd_list(conn, now, args)
    return 0


def main():
    try:
        return run(sys.argv[1:])
    except Refused as exc:
        print(f"cfn-tasks: {exc}", file=sys.stderr)
        return 1
    except (LedgerError, ProbeFailure) as exc:
        print(f"cfn-tasks: {exc}", file=sys.stderr)
        if len(sys.argv) > 1 and sys.argv[1] == "list":
            print("tasks=0 shown=0")
        return 2
    except sqlite3.Error as exc:
        print(f"cfn-tasks: ledger error: {_one_line(exc)}", file=sys.stderr)
        return 2
    except (OSError, ValueError) as exc:
        print(f"cfn-tasks: {_one_line(exc)}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
