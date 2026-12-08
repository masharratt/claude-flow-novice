"""Read live crontab and systemd units and compare them against loaded schedule rows."""
from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
import re

from cron import escape_cron_percent, read_live_crontab, render_cron_row, unescape_cron_percent
from rows import Row, extract_conflict_keys, home_for_host
from systemd import EXEC_SEP, effective_unit_values, unescape_systemd_exec, unit_dir


@dataclass
class InventoryItem:
    status: str       # MATCH | UNLISTED | MISSING
    kind: str         # cron | timer | service
    row_name: str     # row name or '-'
    detail: str       # live line / unit name
    draft_row: str = ''


def _strip_cfn_tag(line: str) -> tuple[str, str | None]:
    m = re.search(r'\s+#\s*cfn:([a-z0-9][a-z0-9_-]{0,63})\s*$', line)
    if not m:
        return line.strip(), None
    return line[:m.start()].strip(), m.group(1)


def _norm_spaces(s: str) -> str:
    return ' '.join(s.strip().split())


def _cron_matches_row(live_line: str, row: Row, local_host: str) -> bool:
    """Return True if an active live crontab line corresponds to row."""
    stripped = live_line.strip()
    untagged, tag = _strip_cfn_tag(stripped)
    if tag and tag == row.name:
        return True

    # Direct raw match: "<when> <command>" (with or without % escaping)
    raw_expected = f'{row.when} {row.command}'.strip()
    esc_expected = f'{row.when} {escape_cron_percent(row.command)}'.strip()
    if untagged in (raw_expected, esc_expected):
        return True
    if unescape_cron_percent(untagged) == raw_expected:
        return True

    # Rendered (including wrap=1) match
    rendered = render_cron_row(row, local_host)
    r_untagged, _ = _strip_cfn_tag(rendered)
    if stripped == rendered or untagged == r_untagged:
        return True

    # Whitespace-normalized fallback for identical schedule + command
    if _norm_spaces(unescape_cron_percent(untagged)) == _norm_spaces(raw_expected):
        return True

    return False


def _slug_from_cron_cmd(cmd: str, idx: int) -> str:
    keys = sorted(extract_conflict_keys(cmd))
    base = keys[0] if keys else f'unlisted-cron-{idx}'
    base = re.sub(r'\.(sh|py|mjs|ts)$', '', base)
    slug = re.sub(r'[^a-z0-9_-]+', '-', base.lower()).strip('-_')
    if not slug or not slug[0].isalnum():
        slug = f'job-{idx}'
    return slug[:64]


def _draft_cron_row(live_line: str, local_host: str, idx: int) -> str:
    parts = live_line.strip().split(None, 5)
    if len(parts) < 6:
        when = '* * * * *'
        cmd = live_line.strip()
    else:
        when = ' '.join(parts[:5])
        cmd = parts[5]
    name = _slug_from_cron_cmd(cmd, idx)
    keys = extract_conflict_keys(cmd)
    opts = 'managed=0'
    if not keys:
        first_tok = cmd.split()[0] if cmd.split() else cmd
        opts = f'managed=0;key={first_tok}'
    return '\t'.join([name, local_host, 'cron', when, cmd, 'michael/me', '-', 'none:draft from inventory', opts])


def _discover_live_units(udir: Path, home_val: str) -> tuple[dict[str, dict], dict[str, dict]]:
    """Discover live timers and enabled standalone services from udir.

    Returns (timers_by_name, services_by_name).
    """
    timers: dict[str, dict] = {}
    services: dict[str, dict] = {}

    if not udir.is_dir():
        return timers, services

    # 1. Timers: every *.timer file in udir (plus symlinks in timers.target.wants/)
    timer_names: set[str] = set()
    for p in sorted(udir.glob('*.timer')):
        timer_names.add(p.name[:-len('.timer')])
    twants = udir / 'timers.target.wants'
    if twants.is_dir():
        for p in sorted(twants.glob('*.timer')):
            timer_names.add(p.name[:-len('.timer')])

    for name in sorted(timer_names):
        when_vals = effective_unit_values(udir, name, 'timer', r'On\w+|Persistent|RandomizedDelaySec|AccuracySec')
        exec_vals = effective_unit_values(udir, name, 'service', 'ExecStart')
        exec_cmds = [unescape_systemd_exec(v.split('=', 1)[1], home_val) for v in exec_vals]
        timers[name] = {
            'when': ';'.join(when_vals) if when_vals else 'OnCalendar=daily',
            'exec': EXEC_SEP.join(exec_cmds) if exec_cmds else '-',
        }

    # 2. Enabled standalone services:
    # Prefer default.target.wants/*.service (and multi-user.target.wants) when present;
    # otherwise fall back to *.service files without a paired *.timer that carry an [Install] section.
    svc_names: set[str] = set()
    wants_dirs = [udir / 'default.target.wants', udir / 'multi-user.target.wants']
    has_wants = any(w.is_dir() for w in wants_dirs)
    if has_wants:
        for w in wants_dirs:
            if not w.is_dir():
                continue
            for p in sorted(w.glob('*.service')):
                sname = p.name[:-len('.service')]
                if sname not in timer_names:
                    svc_names.add(sname)
    else:
        for p in sorted(udir.glob('*.service')):
            sname = p.name[:-len('.service')]
            if sname in timer_names:
                continue
            try:
                text = p.read_text(encoding='utf-8', errors='replace')
            except OSError:
                continue
            if '[Install]' in text:
                svc_names.add(sname)

    for name in sorted(svc_names):
        exec_vals = effective_unit_values(udir, name, 'service', 'ExecStart')
        exec_cmds = [unescape_systemd_exec(v.split('=', 1)[1], home_val) for v in exec_vals]
        services[name] = {
            'exec': EXEC_SEP.join(exec_cmds) if exec_cmds else '-',
        }

    return timers, services


def run_inventory(rows: list[Row], local_host: str, udir: Path | None = None) -> list[InventoryItem]:
    """Compare live crontab, timers, and enabled services against local rows."""
    live_cron = read_live_crontab()
    d = udir or unit_dir()
    home_val = home_for_host(local_host, local_host=local_host)
    live_timers, live_services = _discover_live_units(d, home_val)

    local_cron_rows = [r for r in rows if r.host == local_host and r.kind == 'cron']
    local_timer_rows = [r for r in rows if r.host == local_host and r.kind == 'timer']
    local_service_rows = [r for r in rows if r.host == local_host and r.kind == 'service']

    items: list[InventoryItem] = []

    # --- cron ---
    matched_cron_rows: set[str] = set()
    unlisted_idx = 0
    for raw_line in live_cron.splitlines():
        s = raw_line.strip()
        if not s or s.startswith('#'):
            continue
        # Ignore crontab environment assignments like PATH=... or SHELL=...
        if re.match(r'^[A-Za-z_][A-Za-z0-9_]*=', s):
            continue
        found = None
        for r in local_cron_rows:
            if _cron_matches_row(s, r, local_host):
                found = r
                break
        if found is not None:
            matched_cron_rows.add(found.name)
            items.append(InventoryItem('MATCH', 'cron', found.name, s[:120]))
        else:
            unlisted_idx += 1
            draft = _draft_cron_row(s, local_host, unlisted_idx)
            items.append(InventoryItem('UNLISTED', 'cron', '-', s[:120], draft_row=draft))

    for r in local_cron_rows:
        if r.paused:
            continue
        if r.name not in matched_cron_rows:
            items.append(InventoryItem('MISSING', 'cron', r.name, f'expected cron row {r.name}'))

    # --- timers ---
    timer_by_unit = {r.unit: r for r in local_timer_rows}
    matched_timers: set[str] = set()
    for uname, info in sorted(live_timers.items()):
        r = timer_by_unit.get(uname)
        if r is not None:
            matched_timers.add(r.name)
            items.append(InventoryItem('MATCH', 'timer', r.name, f'{uname}.timer'))
        else:
            draft = '\t'.join([
                uname, local_host, 'timer', info['when'], info['exec'],
                'michael/me', '-', 'none:draft from inventory', 'managed=0',
            ])
            items.append(InventoryItem('UNLISTED', 'timer', '-', f'{uname}.timer', draft_row=draft))

    for r in local_timer_rows:
        if r.paused:
            continue
        if r.name not in matched_timers:
            items.append(InventoryItem('MISSING', 'timer', r.name, f'expected {r.unit}.timer'))

    # --- services ---
    svc_by_unit = {r.unit: r for r in local_service_rows}
    matched_svcs: set[str] = set()
    for uname, info in sorted(live_services.items()):
        r = svc_by_unit.get(uname)
        if r is not None:
            matched_svcs.add(r.name)
            items.append(InventoryItem('MATCH', 'service', r.name, f'{uname}.service'))
        else:
            draft = '\t'.join([
                uname, local_host, 'service', '-', info['exec'],
                'michael/me', '-', 'none:draft from inventory', 'managed=0',
            ])
            items.append(InventoryItem('UNLISTED', 'service', '-', f'{uname}.service', draft_row=draft))

    for r in local_service_rows:
        if r.paused:
            continue
        if r.name not in matched_svcs:
            items.append(InventoryItem('MISSING', 'service', r.name, f'expected {r.unit}.service'))

    return items
