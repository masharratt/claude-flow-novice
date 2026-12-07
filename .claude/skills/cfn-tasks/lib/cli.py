"""cfn-tasks CLI: the single writer of the task ledger. Everything else reads.

Exit codes: 0 ok, 1 refused / breaches, 2 ledger unreadable, zero tasks read, or bad usage.
"""
import argparse
import fcntl
import json
import os
import sqlite3
import sys

import ops
import probes
import queries
import reconcile as rec
from landprobe import ProbeFailure
from ledger import LedgerError, Refused, connect, now_epoch, parse_time, repo_dir, resolve_ledger
from policy import load as load_policy, policy_path


def _kv(pairs):
    out = {}
    for pair in pairs or []:
        if "=" not in pair:
            raise Refused(f"--evidence takes k=v missing=[= in {pair}]")
        key, value = pair.split("=", 1)
        out[key] = value
    return out


def build_parser():
    p = argparse.ArgumentParser(prog="cfn-tasks", description="One task ledger and one reconciler.")
    sub = p.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("add", help="add a task")
    a.add_argument("id")
    a.add_argument("--title", required=True)
    a.add_argument("--stage", default="planned")
    a.add_argument("--owner")
    a.add_argument("--sha")
    a.add_argument("--branch")
    a.add_argument("--alias", action="append", default=[])
    a.add_argument("--dep", action="append", default=[])
    a.add_argument("--project")
    a.add_argument("--since", help="stage_since (epoch or ISO), for seeding history")
    a.add_argument("--until")
    a.add_argument("--reason")
    m = sub.add_parser("move", help="move a task to a stage (landed needs the land probe to pass)")
    m.add_argument("id")
    m.add_argument("stage")
    m.add_argument("--evidence", action="append", default=[], metavar="K=V")
    m.add_argument("--reason")
    m.add_argument("--until")
    m.add_argument("--blocked-by", action="append", default=[])
    s = sub.add_parser("assign", help="set owner (role or address) and optionally the deadline")
    s.add_argument("id")
    s.add_argument("owner")
    s.add_argument("--deadline")
    n = sub.add_parser("note", help="record a note; never moves or closes a task")
    n.add_argument("id")
    n.add_argument("text")
    z = sub.add_parser("snooze", help="push next_check back (capped per stage)")
    z.add_argument("id")
    grp = z.add_mutually_exclusive_group(required=True)
    grp.add_argument("--minutes", type=int)
    grp.add_argument("--until")
    z.add_argument("--reason")
    sh = sub.add_parser("show", help="task, aliases, events and alerts as JSON")
    sh.add_argument("id")
    ls = sub.add_parser("list", help="list tasks (TSV)")
    ls.add_argument("--stage")
    ls.add_argument("--owner")
    ls.add_argument("--breach", action="store_true", help="only tasks past deadline/next_check")
    im = sub.add_parser("import", help="seed (--seed) or upsert by alias from a JSON list")
    im.add_argument("--json", required=True, dest="path")
    im.add_argument("--seed", action="store_true", help="create unknown ids (one-shot seeding)")
    im.add_argument("--since-now", action="store_true",
                    help="seed records without stage_since/stage_since_from at now (warned)")
    ex = sub.add_parser("export", help="all tasks as JSON")
    ex.add_argument("--json", action="store_true", required=True)
    r = sub.add_parser("reconcile", help="compare ledger with probes, walk the ladder (dry unless --act)")
    r.add_argument("--act", action="store_true")
    r.add_argument("--json", action="store_true")
    r.add_argument("--quiet", action="store_true", help="one line per breach + the summary line")
    pr = sub.add_parser("probe", help="run a probe: JSON task list on stdin, facts on stdout")
    pr.add_argument("name")
    sub.add_parser("where", help="print ledger, policy and repo paths")
    ow = sub.add_parser("owner", help="owner maintenance")
    ow_sub = ow.add_subparsers(dest="owner_cmd", required=True)
    rn = ow_sub.add_parser("rename", help="rename an owner/fallback across all open tasks")
    rn.add_argument("old")
    rn.add_argument("new")
    st = sub.add_parser("status", help="one-screen summary: counts per stage, overdue, my tasks")
    st.add_argument("--owner")
    st.add_argument("--stage")
    st.add_argument("--json", action="store_true")
    q = sub.add_parser("query", help="run a built-in view (v_open, v_overdue, v_by_owner, v_waiting_on, v_recent)"
                                     " or a saved SELECT-only query from policy \"queries\"")
    q.add_argument("name")
    fmt = q.add_mutually_exclusive_group()
    fmt.add_argument("--json", action="store_true")
    fmt.add_argument("--tsv", action="store_true")
    return p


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
        conn = connect(path, create=False, rule=rule)
        lines, summary, code = rec.reconcile(conn, policy, repo, now, args.act, quiet=args.quiet)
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


def run(argv):
    args = build_parser().parse_args(argv)
    repo = repo_dir()
    now = now_epoch()
    policy = load_policy(repo)
    path, rule = resolve_ledger(repo, policy, policy_path(repo))
    if args.cmd == "where":
        print(json.dumps({"ledger": path, "ledger_rule": rule, "policy": policy_path(repo), "repo": repo}, indent=2))
        return 0
    if args.cmd == "reconcile":
        return cmd_reconcile(args, repo, policy, path, now, rule)
    if args.cmd == "probe":
        tasks = json.load(sys.stdin)
        print(json.dumps(probes.run(args.name, repo, policy, tasks), indent=2))
        return 0
    if args.cmd in ("status", "query"):
        return cmd_read(args, policy, path, rule, now)
    writer = args.cmd in ("add", "move", "assign", "note", "snooze", "import", "owner")
    conn = connect(path, create=writer, rule=rule)
    if args.cmd == "add":
        refs = {k: v for k, v in (("sha", args.sha), ("branch", args.branch)) if v}
        ops.add(conn, policy, repo, now, task_id=args.id, title=args.title, stage=args.stage, owner=args.owner,
                refs=refs, aliases=args.alias, deps=args.dep, project=args.project, stage_since=args.since,
                until=args.until, reason=args.reason)
        print(f"added {args.id}")
    elif args.cmd == "move":
        moved = ops.move(conn, policy, repo, now, args.id, args.stage, evidence=_kv(args.evidence),
                         reason=args.reason, until=args.until, blocked_by=args.blocked_by)
        print(f"moved {args.id} -> {args.stage}" if moved else f"unchanged {args.id} already {args.stage}")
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
        with open(args.path, encoding="utf-8") as fh:
            items = json.load(fh)
        if not isinstance(items, list):
            raise Refused(f"import expects a JSON list missing=[list in {args.path}]")
        report = ops.import_json(conn, policy, repo, now, items, seed=args.seed, source=args.path,
                                 since_now=args.since_now,
                                 base_dir=os.path.dirname(os.path.abspath(args.path)))
        for warning in report["warnings"]:
            print(warning)
        for key in ("created", "updated", "unchanged", "held", "refused"):
            print(f"{key}=[{', '.join(report[key])}]")
        print(f"rows={len(items)} created={len(report['created'])} updated={len(report['updated'])} "
              f"unchanged={len(report['unchanged'])} held={len(report['held'])} refused={len(report['refused'])}")
        if not items:
            return 2
        return 1 if report["refused"] else 0
    elif args.cmd == "show":
        print(json.dumps(ops.show(conn, args.id), indent=2, default=str))
    elif args.cmd == "export":
        print(json.dumps(ops.export(conn), indent=2))
    elif args.cmd == "list":
        tasks = ops.all_tasks(conn)
        shown = [t for t in tasks if (not args.stage or t["stage"] == args.stage)
                 and (not args.owner or t["owner"] == args.owner)
                 and (not args.breach or ops.overdue(t, now))]
        for t in shown:
            print("\t".join(str(t[k] or "-") for k in ("id", "stage", "owner", "stage_since", "deadline_at", "title")))
        print(f"tasks={len(tasks)} shown={len(shown)}")
        return 2 if not tasks else 0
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
