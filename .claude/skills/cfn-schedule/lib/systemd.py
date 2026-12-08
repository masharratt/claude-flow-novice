"""Systemd user unit rendering, conflict detection, apply, and rollback helpers."""
from __future__ import annotations

from dataclasses import dataclass
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess

from cron import shell_single_quote_escape
from rows import Row, home_for_host
from when import parse_timer_when

EXEC_SEP = ' ;; '
MANAGED_RE = re.compile(r'^#\s*managed-by:\s*cfn-schedule\s+source=([a-z0-9-]+)\s+row=([a-z0-9][a-z0-9_-]{0,63})\s*$')


class SystemdError(Exception):
    """Systemd unavailable or unit I/O error (exit 4)."""


class SystemdConflictError(Exception):
    """Unmarked unit file or override .d/ folder blocks apply without --adopt (exit 3)."""


def unit_dir() -> Path:
    override = os.environ.get('CFN_SCHEDULE_UNIT_DIR', '').strip()
    if override:
        return Path(override)
    return Path.home() / '.config/systemd/user'


def systemctl_argv() -> list[str]:
    override = os.environ.get('CFN_SCHEDULE_SYSTEMCTL', '').strip()
    if override:
        return shlex.split(override)
    return ['systemctl', '--user']


def run_systemctl(args: list[str]) -> subprocess.CompletedProcess:
    cmd = systemctl_argv() + args
    try:
        return subprocess.run(cmd, text=True, capture_output=True)
    except OSError as exc:
        raise SystemdError(f'failed to run {" ".join(cmd)}: {exc}') from exc


def managed_header(source: str, row_name: str) -> str:
    return f'# managed-by: cfn-schedule source={source} row={row_name}'


def parse_managed_header(path: Path) -> tuple[str, str] | None:
    """Return (source, row_name) if path starts with our managed header, else None."""
    if not path.is_file():
        return None
    try:
        first_line = path.read_text(encoding='utf-8', errors='replace').splitlines()[:1]
    except OSError:
        return None
    if not first_line:
        return None
    m = MANAGED_RE.match(first_line[0])
    if not m:
        return None
    return m.group(1), m.group(2)


def escape_systemd_exec(cmd: str, home_val: str) -> str:
    """Unit-file ExecStart form: % and $ doubled, home path written as %h."""
    return cmd.replace('%', '%%').replace('$', '$$').replace(home_val, '%h')


def unescape_systemd_exec(val: str, home_val: str) -> str:
    return val.replace('%h', home_val).replace('%%', '%').replace('$$', '$')


def unit_files_with_dropins(udir: Path, name: str, suffix: str) -> list[Path]:
    base = udir / f'{name}.{suffix}'
    drop_dir = udir / f'{name}.{suffix}.d'
    drops = sorted(drop_dir.glob('*.conf')) if drop_dir.is_dir() else []
    return [p for p in [base, *drops] if p.is_file()]


def effective_unit_values(udir: Path, name: str, suffix: str, key_re: str) -> list[str]:
    """Read effective key=value entries across base unit + drop-ins (empty value resets list)."""
    vals: list[str] = []
    pat = re.compile(rf'^({key_re})=(.*)$')
    for p in unit_files_with_dropins(udir, name, suffix):
        for raw in p.read_text(encoding='utf-8', errors='replace').splitlines():
            line = raw.strip()
            if not line or line.startswith('#') or line.startswith(';'):
                continue
            m = pat.match(line)
            if not m:
                continue
            if m.group(2) == '':
                vals = []
            else:
                vals.append(f'{m.group(1)}={m.group(2)}')
    return vals


def render_timer_units(row: Row, local_host: str) -> dict[str, str]:
    """Return {filename: text} for a managed timer row (<unit>.service and <unit>.timer)."""
    home_val = home_for_host(row.host, local_host=local_host)
    hdr = managed_header(row.source, row.name)
    exec_parts = [p.strip() for p in row.command.split(EXEC_SEP) if p.strip()]
    if row.wrap:
        runner = f'{home_val}/.claude/skills/cfn-schedule/bin/cfn-job-run'
        joined = ' && '.join(exec_parts)
        escaped_sh = shell_single_quote_escape(joined)
        wrapped = f"{runner} {row.name} -- /bin/sh -c '{escaped_sh}'"
        exec_lines = [f'ExecStart={escape_systemd_exec(wrapped, home_val)}']
    else:
        exec_lines = [f'ExecStart={escape_systemd_exec(p, home_val)}' for p in exec_parts]

    svc_lines = [
        hdr,
        '[Unit]',
        f'Description=cfn-schedule {row.name}',
        '',
        '[Service]',
        'Type=oneshot',
        *exec_lines,
    ]
    if row.paused:
        svc_lines.insert(1, f'#PAUSED {row.pause_reason}')

    timer_pairs = parse_timer_when(row.when)
    timer_lines = [
        hdr,
        '[Unit]',
        f'Description=cfn-schedule {row.name} timer',
        '',
        '[Timer]',
        *[f'{k}={v}' for k, v in timer_pairs],
        '',
        '[Install]',
        'WantedBy=timers.target',
    ]
    if row.paused:
        timer_lines.insert(1, f'#PAUSED {row.pause_reason}')

    return {
        f'{row.unit}.service': '\n'.join(svc_lines) + '\n',
        f'{row.unit}.timer': '\n'.join(timer_lines) + '\n',
    }


def render_service_unit(row: Row, local_host: str) -> dict[str, str]:
    """Return {filename: text} for a managed service row (<unit>.service)."""
    home_val = home_for_host(row.host, local_host=local_host)
    hdr = managed_header(row.source, row.name)
    svc_lines = [
        hdr,
        '[Unit]',
        f'Description=cfn-schedule {row.name}',
        '',
        '[Service]',
        f'ExecStart={escape_systemd_exec(row.command, home_val)}',
        'Restart=always',
        'RestartSec=10',
        '',
        '[Install]',
        'WantedBy=default.target',
    ]
    if row.paused:
        svc_lines.insert(1, f'#PAUSED {row.pause_reason}')
    return {f'{row.unit}.service': '\n'.join(svc_lines) + '\n'}


@dataclass
class SystemdPlan:
    writes: dict[str, str]              # rel filename -> new content
    removals: list[str]                 # rel filenames to delete (guaranteed managed header)
    adopt_dirs: list[str]               # rel override .d/ dir names to back up and remove
    enable_units: list[str]             # unit names to `enable --now`
    disable_units: list[str]            # unit names to `disable --now`
    diff_lines: list[str]

    @property
    def has_changes(self) -> bool:
        return bool(self.writes or self.removals or self.adopt_dirs)


def plan_systemd(
    rows: list[Row],
    sources: list[str],
    local_host: str,
    udir: Path | None = None,
    adopt: bool = False,
) -> SystemdPlan:
    """Compute exact unit writes, removals, conflicts, and diff lines without writing disk."""
    d = udir or unit_dir()
    loaded_sources = set(sources)

    writes: dict[str, str] = {}
    removals: list[str] = []
    adopt_dirs: list[str] = []
    enable_units: list[str] = []
    disable_units: list[str] = []
    diff_lines: list[str] = []

    desired_files: dict[str, tuple[Row, str]] = {}

    for r in rows:
        if r.host != local_host or not r.managed:
            continue
        if r.kind == 'timer':
            rendered = render_timer_units(r, local_host)
            for fname, content in rendered.items():
                desired_files[fname] = (r, content)
            # Check override .d/ dirs for both service and timer
            for suffix in ('service', 'timer'):
                ddir = d / f'{r.unit}.{suffix}.d'
                if ddir.exists():
                    if adopt:
                        adopt_dirs.append(ddir.name)
                        diff_lines.append(f'-dir {ddir.name} (adopted into backup)')
                    else:
                        raise SystemdConflictError(
                            f'row {r.name}: override folder {ddir.name} exists; re-run with --adopt'
                        )
        elif r.kind == 'service':
            rendered = render_service_unit(r, local_host)
            for fname, content in rendered.items():
                desired_files[fname] = (r, content)
            ddir = d / f'{r.unit}.service.d'
            if ddir.exists():
                if adopt:
                    adopt_dirs.append(ddir.name)
                    diff_lines.append(f'-dir {ddir.name} (adopted into backup)')
                else:
                    raise SystemdConflictError(
                        f'row {r.name}: override folder {ddir.name} exists; re-run with --adopt'
                    )

    # Check desired files against existing unit dir
    changed_rows: dict[str, Row] = {}
    for fname, (row, content) in sorted(desired_files.items()):
        path = d / fname
        if path.exists():
            hdr = parse_managed_header(path)
            if hdr is None:
                if not adopt:
                    raise SystemdConflictError(
                        f'row {row.name}: unit {fname} exists without managed-by header; re-run with --adopt'
                    )
                writes[fname] = content
                changed_rows[row.name] = row
                diff_lines.append(f'~unit {fname} (adopt)')
            else:
                existing = path.read_text(encoding='utf-8', errors='replace')
                if existing != content:
                    writes[fname] = content
                    changed_rows[row.name] = row
                    diff_lines.append(f'~unit {fname} (update)')
        else:
            writes[fname] = content
            changed_rows[row.name] = row
            diff_lines.append(f'+unit {fname} (new)')

    for row in changed_rows.values():
        if row.kind == 'timer':
            if row.paused:
                disable_units.append(f'{row.unit}.timer')
            else:
                enable_units.append(f'{row.unit}.timer')
        elif row.kind == 'service':
            if row.paused:
                disable_units.append(f'{row.unit}.service')
            else:
                enable_units.append(f'{row.unit}.service')

    # Scan for previously managed unit files whose rows were removed from loaded sources
    removed_units: set[str] = set()
    if d.is_dir():
        for entry in sorted(d.iterdir()):
            if not entry.is_file():
                continue
            if not (entry.name.endswith('.timer') or entry.name.endswith('.service')):
                continue
            hdr = parse_managed_header(entry)
            if hdr is None:
                continue
            src, _rname = hdr
            if src not in loaded_sources:
                continue
            if entry.name not in desired_files:
                removals.append(entry.name)
                diff_lines.append(f'-unit {entry.name} (removed)')
                if entry.name.endswith('.timer'):
                    removed_units.add(entry.name)
                elif entry.name.endswith('.service'):
                    base = entry.name[:-len('.service')]
                    if f'{base}.timer' not in desired_files and not (d / f'{base}.timer').exists():
                        removed_units.add(entry.name)

    for u in sorted(removed_units):
        if u not in disable_units:
            disable_units.append(u)

    return SystemdPlan(
        writes=writes,
        removals=removals,
        adopt_dirs=adopt_dirs,
        enable_units=sorted(set(enable_units)),
        disable_units=sorted(set(disable_units)),
        diff_lines=diff_lines,
    )


def apply_systemd(plan: SystemdPlan, backup_units_dir: Path, udir: Path | None = None) -> list[dict]:
    """Apply a SystemdPlan after backing up touched paths. Returns manifest entries for rollback."""
    d = udir or unit_dir()
    d.mkdir(parents=True, exist_ok=True)
    backup_units_dir.mkdir(parents=True, exist_ok=True)
    manifest: list[dict] = []

    # 1. Back up all touched files and adopted override directories
    for dname in plan.adopt_dirs:
        src_dir = d / dname
        if src_dir.exists():
            shutil.copytree(src_dir, backup_units_dir / dname)
            manifest.append({'rel': dname, 'existed': True, 'was_dir': True})

    touched_files = sorted(set(plan.writes.keys()) | set(plan.removals))
    for fname in touched_files:
        fpath = d / fname
        if fpath.exists():
            shutil.copy2(fpath, backup_units_dir / fname)
            manifest.append({'rel': fname, 'existed': True, 'was_dir': False})
        else:
            manifest.append({'rel': fname, 'existed': False, 'was_dir': False})

    # 2. Disable removed/paused units before deleting files
    for uname in plan.disable_units:
        res = run_systemctl(['disable', '--now', uname])
        if res.returncode != 0:
            raise SystemdError(f'systemctl disable --now {uname} failed: {res.stderr.strip()[:200]}')

    # 3. Delete removed managed files (re-verify managed header before unlinking)
    for fname in plan.removals:
        fpath = d / fname
        if fpath.is_file() and parse_managed_header(fpath) is not None:
            fpath.unlink()

    # 4. Remove adopted override directories (already backed up above)
    for dname in plan.adopt_dirs:
        src_dir = d / dname
        if src_dir.is_dir():
            shutil.rmtree(src_dir)

    # 5. Write new/updated unit files
    for fname, content in sorted(plan.writes.items()):
        (d / fname).write_text(content, encoding='utf-8')

    # 6. Single daemon-reload + enable active timers/services
    if plan.has_changes:
        res = run_systemctl(['daemon-reload'])
        if res.returncode != 0:
            raise SystemdError(f'systemctl daemon-reload failed: {res.stderr.strip()[:200]}')
        for uname in plan.enable_units:
            res = run_systemctl(['enable', '--now', uname])
            if res.returncode != 0:
                raise SystemdError(f'systemctl enable --now {uname} failed: {res.stderr.strip()[:200]}')

    return manifest


def restore_systemd_from_backup(
    manifest: list[dict],
    backup_units_dir: Path,
    udir: Path | None = None,
) -> bool:
    """Restore unit files and override folders from a backup manifest. Returns True if any changed."""
    d = udir or unit_dir()
    changed = False
    for entry in manifest:
        rel = entry['rel']
        target = d / rel
        if entry.get('was_dir'):
            src = backup_units_dir / rel
            if target.exists():
                shutil.rmtree(target)
            if src.exists():
                d.mkdir(parents=True, exist_ok=True)
                shutil.copytree(src, target)
                changed = True
        elif entry.get('existed'):
            src = backup_units_dir / rel
            if src.exists():
                d.mkdir(parents=True, exist_ok=True)
                if not target.exists() or target.read_bytes() != src.read_bytes():
                    shutil.copy2(src, target)
                    changed = True
        else:
            if target.exists():
                if rel.endswith('.timer') or rel.endswith('.service'):
                    run_systemctl(['disable', '--now', rel])
                target.unlink()
                changed = True
    if changed:
        run_systemctl(['daemon-reload'])
    return changed
