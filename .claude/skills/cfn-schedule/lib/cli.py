#!/usr/bin/env python3
"""CLI entry point for cfn-schedule."""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import difflib
import json
import os
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

from cron import CronConflictError, CronError, merge_crontab, read_live_crontab, write_live_crontab
from deadman import (
    ALARM_STATES,
    atomic_write_json,
    ensure_state_dirs,
    evaluate_statuses,
    format_iso,
    now_epoch,
    read_json_file,
    record_first_seen,
    run_deadman,
    state_dir,
)
from live import run_inventory
from rows import RowError, load_files, resolve_local_host, resolve_source_paths
from systemd import (
    SystemdConflictError,
    SystemdError,
    apply_systemd,
    plan_systemd,
    restore_systemd_from_backup,
    unit_dir,
)
from when import format_duration


def _load_all(cli_files: list[str] | None):
    paths = resolve_source_paths(cli_files)
    data = load_files(paths, now_epoch=now_epoch())
    local_host = resolve_local_host(data.hosts)
    return data, local_host


def _cmd_check(args: argparse.Namespace) -> int:
    data, local_host = _load_all(args.file)
    by_kind: dict[str, int] = {}
    for r in data.rows:
        by_kind[r.kind] = by_kind.get(r.kind, 0) + 1
    parts = ' '.join(f'{k}={by_kind.get(k, 0)}' for k in ('cron', 'timer', 'service', 'external'))
    print(f'ok: sources={len(data.sources)} rows={len(data.rows)} local_host={local_host} {parts}')
    return 0


def _cmd_inventory(args: argparse.Namespace) -> int:
    data, local_host = _load_all(args.file)
    try:
        items = run_inventory(data.rows, local_host)
    except CronError as exc:
        print(f'cfn-schedule: {exc}', file=sys.stderr)
        return 4

    unlisted = 0
    missing = 0
    for it in items:
        if it.status == 'UNLISTED':
            unlisted += 1
        elif it.status == 'MISSING':
            missing += 1
        print(f'{it.status}\t{it.kind}\t{it.row_name}\t{it.detail}')

    if args.emit_rows:
        drafts = [it.draft_row for it in items if it.status == 'UNLISTED' and it.draft_row]
        if drafts:
            print('# --- draft rows for UNLISTED items ---')
            for d in drafts:
                print(d)

    print(f'summary: total={len(items)} unlisted={unlisted} missing={missing}')
    return 1 if (unlisted or missing) else 0


def _make_backup_dir(sdir: Path) -> Path:
    ensure_state_dirs(sdir)
    base_ts = datetime.fromtimestamp(now_epoch(), tz=timezone.utc).strftime('%Y%m%dT%H%M%SZ')
    bdir = sdir / 'backups' / base_ts
    suffix = 1
    while bdir.exists():
        bdir = sdir / 'backups' / f'{base_ts}-{suffix}'
        suffix += 1
    bdir.mkdir(parents=True, exist_ok=False)
    try:
        os.chmod(bdir, 0o700)
    except OSError:
        pass
    return bdir


def _cmd_install(args: argparse.Namespace) -> int:
    data, local_host = _load_all(args.file)
    source_ids = [sid for sid, _ in data.sources]

    # Note rows belonging to other hosts without writing them.
    other_hosts: dict[str, int] = {}
    for r in data.rows:
        if r.host != local_host and r.kind != 'external':
            other_hosts[r.host] = other_hosts.get(r.host, 0) + 1
    for h, cnt in sorted(other_hosts.items()):
        print(f'skip: {cnt} row(s) for {h} (run on {h})')

    try:
        live1 = read_live_crontab()
    except CronError as exc:
        print(f'cfn-schedule: {exc}', file=sys.stderr)
        return 4

    try:
        new_cron, adopted_notes = merge_crontab(live1, data.rows, source_ids, local_host, adopt=args.adopt)
    except CronConflictError as exc:
        print(f'cfn-schedule: conflict: {exc}', file=sys.stderr)
        return 3
    except CronError as exc:
        print(f'cfn-schedule: {exc}', file=sys.stderr)
        return 4

    try:
        sysd_plan = plan_systemd(data.rows, source_ids, local_host, adopt=args.adopt)
    except SystemdConflictError as exc:
        print(f'cfn-schedule: conflict: {exc}', file=sys.stderr)
        return 3
    except SystemdError as exc:
        print(f'cfn-schedule: {exc}', file=sys.stderr)
        return 4

    cron_changed = (new_cron != live1)
    cron_diff = list(
        difflib.unified_diff(live1.splitlines(), new_cron.splitlines(), 'live', 'rendered', lineterm='')
    ) if cron_changed else []

    for note in adopted_notes:
        print(note)
    if cron_diff:
        print('\n'.join(cron_diff))
    if sysd_plan.diff_lines:
        print('\n'.join(sysd_plan.diff_lines))

    has_changes = cron_changed or sysd_plan.has_changes

    if not args.apply:
        if has_changes:
            print('(dry run: nothing written; add --apply)')
            return 1
        print('up to date: no changes')
        return 0

    # Race guard: re-read live crontab immediately before writing.
    try:
        live2 = read_live_crontab()
    except CronError as exc:
        print(f'cfn-schedule: {exc}', file=sys.stderr)
        return 4
    if live2 != live1:
        print('cfn-schedule: live crontab changed while rendering; retry', file=sys.stderr)
        return 6

    if not has_changes:
        print('up to date: no changes')
        return 0

    sdir = state_dir()
    bdir = _make_backup_dir(sdir)
    cron_bak = bdir / 'crontab.before'
    cron_bak.write_text(live1, encoding='utf-8')
    try:
        os.chmod(cron_bak, 0o600)
    except OSError:
        pass

    unit_manifest: list[dict] = []
    cron_written = False
    try:
        if cron_changed:
            write_live_crontab(new_cron)
            cron_written = True
        if sysd_plan.has_changes:
            unit_manifest = apply_systemd(sysd_plan, bdir / 'units')
    except (CronError, SystemdError, OSError) as exc:
        # Roll back anything written so apply never leaves half-applied state.
        if unit_manifest:
            try:
                restore_systemd_from_backup(unit_manifest, bdir / 'units')
            except Exception:
                pass
        if cron_written:
            try:
                write_live_crontab(live1)
            except Exception:
                pass
        print(f'cfn-schedule: write failed (rolled back): {exc}', file=sys.stderr)
        if isinstance(exc, SystemdError) and 'not been booted with systemd' in str(exc):
            return 4
        return 5

    atomic_write_json(bdir / 'manifest.json', {
        'timestamp': bdir.name,
        'host': local_host,
        'crontab_changed': cron_changed,
        'units': unit_manifest,
    })
    record_first_seen(data.rows, local_host, now_epoch(), sdir=sdir)
    print(f'applied: backup={bdir.name} cron_changed={int(cron_changed)} unit_changes={len(unit_manifest)}')
    return 0


def _resolve_backup_dir(sdir: Path, to_ts: str | None) -> Path | None:
    broot = sdir / 'backups'
    if not broot.is_dir():
        return None
    if to_ts:
        cand = broot / to_ts
        return cand if cand.is_dir() else None
    dirs = sorted(p for p in broot.iterdir() if p.is_dir() and (p / 'manifest.json').is_file())
    return dirs[-1] if dirs else None


def _cmd_rollback(args: argparse.Namespace) -> int:
    sdir = state_dir()
    bdir = _resolve_backup_dir(sdir, args.to)
    if bdir is None:
        print(f'cfn-schedule: no backup found ({args.to or "latest"})', file=sys.stderr)
        return 2

    manifest = read_json_file(bdir / 'manifest.json', {})
    cron_bak = bdir / 'crontab.before'
    target_cron = cron_bak.read_text(encoding='utf-8') if cron_bak.is_file() else ''

    try:
        live_cron = read_live_crontab()
    except CronError as exc:
        print(f'cfn-schedule: {exc}', file=sys.stderr)
        return 4

    cron_diff = list(
        difflib.unified_diff(live_cron.splitlines(), target_cron.splitlines(), 'live', f'backup:{bdir.name}', lineterm='')
    ) if live_cron != target_cron else []

    udir = unit_dir()
    unit_entries = manifest.get('units') if isinstance(manifest.get('units'), list) else []
    unit_diffs: list[str] = []
    for entry in unit_entries:
        rel = entry['rel']
        cur = udir / rel
        if entry.get('was_dir'):
            unit_diffs.append(f'~dir {rel} (restore)')
        elif entry.get('existed'):
            src = bdir / 'units' / rel
            if not cur.exists() or (src.is_file() and cur.read_bytes() != src.read_bytes()):
                unit_diffs.append(f'~unit {rel} (restore)')
        else:
            if cur.exists():
                unit_diffs.append(f'-unit {rel} (remove added unit)')

    if cron_diff:
        print('\n'.join(cron_diff))
    if unit_diffs:
        print('\n'.join(unit_diffs))

    has_changes = bool(cron_diff or unit_diffs)
    if not args.apply:
        if has_changes:
            print(f'(dry rollback to {bdir.name}: nothing written; add --apply)')
            return 1
        print(f'already matches backup {bdir.name}')
        return 0

    try:
        if live_cron != target_cron:
            write_live_crontab(target_cron)
        if unit_entries:
            restore_systemd_from_backup(unit_entries, bdir / 'units', udir=udir)
    except (CronError, SystemdError, OSError) as exc:
        print(f'cfn-schedule: rollback failed: {exc}', file=sys.stderr)
        return 5

    print(f'rolled back to {bdir.name}')
    return 0


def _cmd_status(args: argparse.Namespace) -> int:
    data, local_host = _load_all(args.file)
    target_host = args.host or local_host
    if target_host not in data.hosts and not any(r.host == target_host for r in data.rows):
        print(f'cfn-schedule: unknown host {target_host!r}', file=sys.stderr)
        return 2
    now = now_epoch()
    statuses = evaluate_statuses(data.rows, target_host=target_host, local_host=local_host, now=now)
    alarms = sum(1 for st in statuses if st.state in ALARM_STATES)

    if args.json:
        payload = {
            'host': target_host,
            'local_host': local_host,
            'now': now,
            'jobs': [st.to_dict() for st in statuses],
            'summary': {'total': len(statuses), 'alarms': alarms},
        }
        print(json.dumps(payload, indent=2))
    else:
        for st in statuses:
            print(
                f'{st.name}\t{st.state}\tlast_ok={format_iso(st.last_ok)}\t'
                f'age={format_duration(st.age_seconds)}\twindow={format_duration(st.window_seconds)}\t{st.report}'
            )
    return 1 if alarms else 0


def _cmd_deadman(args: argparse.Namespace) -> int:
    data, local_host = _load_all(args.file)
    rc, lines = run_deadman(data.rows, local_host=local_host, act=args.act, quiet=args.quiet)
    for line in lines:
        print(line)
    return rc


def _cmd_export(args: argparse.Namespace) -> int:
    data, local_host = _load_all(args.file)
    payload = {
        'local_host': local_host,
        'sources': [{'id': sid, 'path': spath} for sid, spath in data.sources],
        'hosts': {h.name: {'tag': h.tag, 'ssh': h.ssh} for h in data.hosts.values()},
        'rows': [r.to_export_dict() for r in data.rows],
    }
    print(json.dumps(payload, indent=2))
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog='cfn-schedule')
    sub = p.add_subparsers(dest='verb', required=True)

    def add_files(sp: argparse.ArgumentParser) -> None:
        sp.add_argument('--file', action='append', default=None, help='override source row file (repeatable)')

    p_check = sub.add_parser('check', help='validate schedule row files')
    add_files(p_check)
    p_check.set_defaults(func=_cmd_check)

    p_inv = sub.add_parser('inventory', help='compare live crontab and systemd units against rows')
    p_inv.add_argument('--emit-rows', action='store_true', help='print draft rows for UNLISTED live items')
    add_files(p_inv)
    p_inv.set_defaults(func=_cmd_inventory)

    p_inst = sub.add_parser('install', help='diff or apply local crontab blocks and systemd units')
    p_inst.add_argument('--apply', action='store_true', help='write changes (dry by default)')
    p_inst.add_argument('--adopt', action='store_true', help='take over unmarked live lines or units matching a row')
    add_files(p_inst)
    p_inst.set_defaults(func=_cmd_install)

    p_rb = sub.add_parser('rollback', help='restore a backed-up crontab and unit snapshot')
    p_rb.add_argument('--to', default=None, help='backup timestamp directory name (default: latest)')
    p_rb.add_argument('--apply', action='store_true', help='apply rollback (dry by default)')
    p_rb.set_defaults(func=_cmd_rollback)

    p_st = sub.add_parser('status', help='show dead-man status for each row')
    p_st.add_argument('--json', action='store_true', help='output JSON')
    p_st.add_argument('--host', default=None, help='target host name (default: local host)')
    add_files(p_st)
    p_st.set_defaults(func=_cmd_status)

    p_dm = sub.add_parser('deadman', help='evaluate jobs and send grouped alarms/recoveries')
    p_dm.add_argument('--act', action='store_true', help='send mail and persist alarm state (dry by default)')
    p_dm.add_argument('--quiet', action='store_true', help='omit OK rows from output')
    add_files(p_dm)
    p_dm.set_defaults(func=_cmd_deadman)

    p_exp = sub.add_parser('export', help='export all expanded rows')
    p_exp.add_argument('--json', action='store_true', required=True, help='output JSON')
    add_files(p_exp)
    p_exp.set_defaults(func=_cmd_export)

    return p


def main(argv: list[str]) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except RowError as exc:
        print(f'cfn-schedule: {exc}', file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
