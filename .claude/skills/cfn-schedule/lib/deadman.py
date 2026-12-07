"""Dead-man evaluation, state tracking, sleep/downtime recovery, and grouped mail alerts."""
from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import shlex
import subprocess
import tempfile
import time

from rows import Row
from systemd import run_systemctl
from when import WhenError, format_duration, parse_duration

ALARM_STATES = frozenset({'LATE', 'FAILING', 'STUCK', 'NEVER'})
DEADMAN_JOB_NAME = 'cfn-schedule-deadman'


def state_dir() -> Path:
    override = os.environ.get('CFN_SCHEDULE_STATE', '').strip()
    if override:
        return Path(override)
    xdg = os.environ.get('XDG_STATE_HOME', '').strip()
    base = Path(xdg) if xdg else (Path.home() / '.local/state')
    return base / 'cfn-schedule'


def ensure_state_dirs(sdir: Path) -> None:
    for p in (sdir, sdir / 'stamps', sdir / 'backups'):
        p.mkdir(parents=True, exist_ok=True)
        try:
            os.chmod(p, 0o700)
        except OSError:
            pass


def now_epoch() -> int:
    raw = os.environ.get('CFN_SCHEDULE_NOW', '').strip()
    if raw:
        return int(raw)
    return int(time.time())


def remail_seconds() -> int:
    raw = os.environ.get('CFN_SCHEDULE_REMAIL', '').strip() or '6h'
    try:
        return parse_duration(raw)
    except WhenError:
        return 6 * 3600


def atomic_write_json(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f'.{path.name}.', dir=str(path.parent))
    try:
        os.chmod(tmp_name, 0o600)
        with os.fdopen(fd, 'w', encoding='utf-8') as fh:
            json.dump(data, fh, indent=2, sort_keys=True)
            fh.write('\n')
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def read_json_file(path: Path, default: dict) -> dict:
    if not path.is_file():
        return dict(default)
    try:
        val = json.loads(path.read_text(encoding='utf-8'))
        return val if isinstance(val, dict) else dict(default)
    except (OSError, json.JSONDecodeError):
        return dict(default)


def format_iso(ts: int | None) -> str:
    if ts is None:
        return '-'
    return datetime.fromtimestamp(ts, tz=timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def record_first_seen(rows: list[Row], local_host: str, now: int, sdir: Path | None = None) -> None:
    sd = sdir or state_dir()
    ensure_state_dirs(sd)
    p = sd / 'first_seen.json'
    seen = read_json_file(p, {})
    changed = False
    for r in rows:
        if r.host == local_host and r.name not in seen:
            seen[r.name] = now
            changed = True
    if changed:
        atomic_write_json(p, seen)


def write_deadman_stamp(sdir: Path, now: int, exit_code: int) -> None:
    """Write cfn-schedule-deadman's own stamp and touch .ok on check completion."""
    ensure_state_dirs(sdir)
    stamps = sdir / 'stamps'
    stamp_path = stamps / f'{DEADMAN_JOB_NAME}.json'
    ok_path = stamps / f'{DEADMAN_JOB_NAME}.ok'
    # Exit 0 or 1 means deadman itself completed successfully (1 = alarms found).
    stamp_exit = 0 if exit_code in (0, 1) else exit_code
    atomic_write_json(stamp_path, {
        'start': now,
        'end': now,
        'exit': stamp_exit,
        'commit': 'unknown',
    })
    if stamp_exit == 0:
        ok_path.touch(exist_ok=True)
        try:
            os.chmod(ok_path, 0o600)
        except OSError:
            pass
        if os.environ.get('CFN_SCHEDULE_NOW', '').strip():
            os.utime(ok_path, (now, now))


def _read_prev_deadman_ts(sdir: Path) -> int | None:
    stamps = sdir / 'stamps'
    jpath = stamps / f'{DEADMAN_JOB_NAME}.json'
    if jpath.is_file():
        data = read_json_file(jpath, {})
        end = data.get('end')
        if isinstance(end, (int, float)):
            return int(end)
    ok_path = stamps / f'{DEADMAN_JOB_NAME}.ok'
    if ok_path.is_file():
        try:
            return int(ok_path.stat().st_mtime)
        except OSError:
            return None
    return None


@dataclass
class JobStatus:
    name: str
    host: str
    kind: str
    owner: str
    state: str
    last_ok: int | None
    age_seconds: int | None
    window_seconds: int | None
    report: str
    detail: str = ''

    def to_dict(self) -> dict:
        return {
            'name': self.name,
            'host': self.host,
            'kind': self.kind,
            'owner': self.owner,
            'state': self.state,
            'last_ok': self.last_ok,
            'last_ok_iso': format_iso(self.last_ok),
            'age_seconds': self.age_seconds,
            'age': format_duration(self.age_seconds),
            'window_seconds': self.window_seconds,
            'window': format_duration(self.window_seconds),
            'report': self.report,
            'detail': self.detail,
        }


def _apply_clock_shift(ts: int, clock_shift: dict | None) -> int:
    if not clock_shift:
        return ts
    resume_at = clock_shift.get('resume_at')
    gap = clock_shift.get('gap')
    if isinstance(resume_at, (int, float)) and isinstance(gap, (int, float)) and gap > 0:
        if ts <= resume_at:
            return int(ts + gap)
    return ts


def _eval_watched_row(
    row: Row,
    now: int,
    sdir: Path,
    first_seen: dict,
    active_seen: dict,
    clock_shift: dict | None,
) -> tuple[JobStatus, bool]:
    """Evaluate one watched row. Returns (JobStatus, active_seen_mutated)."""
    wsec = row.window_seconds or 0
    active_mutated = False

    def _never_or_ok() -> JobStatus:
        fs = first_seen.get(row.name, now)
        if not isinstance(fs, (int, float)):
            fs = now
        eff_fs = _apply_clock_shift(int(fs), clock_shift)
        age = max(0, now - eff_fs)
        if age > wsec:
            return JobStatus(row.name, row.host, row.kind, row.owner, 'NEVER', None, age, wsec, row.report, 'no success recorded')
        return JobStatus(row.name, row.host, row.kind, row.owner, 'OK', None, age, wsec, row.report, 'awaiting first run')

    if row.report_kind == 'stamp' and not row.report_arg:
        stamps = sdir / 'stamps'
        jpath = stamps / f'{row.name}.json'
        ok_path = stamps / f'{row.name}.ok'
        stamp = read_json_file(jpath, {}) if jpath.is_file() else None
        ok_mtime: int | None = None
        if ok_path.is_file():
            try:
                ok_mtime = int(ok_path.stat().st_mtime)
            except OSError:
                ok_mtime = None

        if stamp is not None:
            start = stamp.get('start')
            end = stamp.get('end')
            exit_code = stamp.get('exit')
            if end is None and isinstance(start, (int, float)):
                run_age = max(0, now - int(start))
                if run_age > wsec:
                    return JobStatus(row.name, row.host, row.kind, row.owner, 'STUCK', ok_mtime, run_age, wsec, row.report, 'run still in progress past window'), False
            if exit_code is not None and exit_code != 0:
                ref = int(end) if isinstance(end, (int, float)) else (int(start) if isinstance(start, (int, float)) else now)
                age = max(0, now - ref)
                return JobStatus(row.name, row.host, row.kind, row.owner, 'FAILING', ok_mtime, age, wsec, row.report, f'exit={exit_code}'), False
            if ok_mtime is None and exit_code == 0 and isinstance(end, (int, float)):
                ok_mtime = int(end)

        if ok_mtime is not None:
            eff_ok = _apply_clock_shift(ok_mtime, clock_shift)
            age = max(0, now - eff_ok)
            state = 'LATE' if age > wsec else 'OK'
            return JobStatus(row.name, row.host, row.kind, row.owner, state, ok_mtime, age, wsec, row.report), False

        if stamp is not None and stamp.get('end') is None and isinstance(stamp.get('start'), (int, float)):
            run_age = max(0, now - int(stamp['start']))
            return JobStatus(row.name, row.host, row.kind, row.owner, 'OK', None, run_age, wsec, row.report, 'running'), False

        return _never_or_ok(), False

    if row.report_kind == 'stamp' and row.report_arg:
        jpath = Path(row.report_arg)
        if not jpath.is_file():
            return _never_or_ok(), False
        stamp = read_json_file(jpath, {})
        start = stamp.get('start')
        end = stamp.get('end')
        exit_code = stamp.get('exit')
        if end is None and isinstance(start, (int, float)):
            run_age = max(0, now - int(start))
            if run_age > wsec:
                return JobStatus(row.name, row.host, row.kind, row.owner, 'STUCK', None, run_age, wsec, row.report, 'run still in progress past window'), False
            return JobStatus(row.name, row.host, row.kind, row.owner, 'OK', None, run_age, wsec, row.report, 'running'), False
        if exit_code is not None and exit_code != 0:
            ref = int(end) if isinstance(end, (int, float)) else (int(start) if isinstance(start, (int, float)) else now)
            return JobStatus(row.name, row.host, row.kind, row.owner, 'FAILING', None, max(0, now - ref), wsec, row.report, f'exit={exit_code}'), False
        if exit_code == 0 and isinstance(end, (int, float)):
            last_ok = int(end)
            eff_ok = _apply_clock_shift(last_ok, clock_shift)
            age = max(0, now - eff_ok)
            state = 'LATE' if age > wsec else 'OK'
            return JobStatus(row.name, row.host, row.kind, row.owner, state, last_ok, age, wsec, row.report), False
        return _never_or_ok(), False

    if row.report_kind == 'file':
        fpath = Path(row.report_arg)
        if not fpath.is_file():
            return _never_or_ok(), False
        try:
            mtime = int(fpath.stat().st_mtime)
        except OSError:
            return _never_or_ok(), False
        eff_ok = _apply_clock_shift(mtime, clock_shift)
        age = max(0, now - eff_ok)
        state = 'LATE' if age > wsec else 'OK'
        return JobStatus(row.name, row.host, row.kind, row.owner, state, mtime, age, wsec, row.report), False

    if row.report_kind == 'active':
        suffix = 'timer' if row.kind == 'timer' else 'service'
        unit_name = f'{row.unit}.{suffix}'
        res = run_systemctl(['is-active', unit_name])
        out = res.stdout.strip()
        if res.returncode == 0 and out == 'active':
            active_seen[row.name] = now
            active_mutated = True
            return JobStatus(row.name, row.host, row.kind, row.owner, 'OK', now, 0, wsec, row.report, 'active'), active_mutated
        prev = active_seen.get(row.name)
        last_ok = int(prev) if isinstance(prev, (int, float)) else None
        if out in ('activating', 'reloading') and last_ok is not None:
            eff_ok = _apply_clock_shift(last_ok, clock_shift)
            age = max(0, now - eff_ok)
            state = 'LATE' if age > wsec else 'OK'
            return JobStatus(row.name, row.host, row.kind, row.owner, state, last_ok, age, wsec, row.report, out), False
        age = max(0, now - last_ok) if last_ok is not None else 0
        detail = out or f'is-active exit {res.returncode}'
        return JobStatus(row.name, row.host, row.kind, row.owner, 'FAILING', last_ok, age, wsec, row.report, detail), False

    return JobStatus(row.name, row.host, row.kind, row.owner, 'UNWATCHED', None, None, None, row.report), False


def evaluate_statuses(
    rows: list[Row],
    target_host: str,
    local_host: str,
    now: int,
    sdir: Path | None = None,
    is_deadman_run: bool = False,
    clock_shift: dict | None = None,
) -> list[JobStatus]:
    """Evaluate status for all rows on target_host."""
    sd = sdir or state_dir()
    first_seen = read_json_file(sd / 'first_seen.json', {})
    active_seen = read_json_file(sd / 'active_seen.json', {})
    if clock_shift is None:
        dm_state = read_json_file(sd / 'deadman.json', {})
        clock_shift = dm_state.get('clock_shift') if isinstance(dm_state.get('clock_shift'), dict) else None

    statuses: list[JobStatus] = []
    active_changed = False
    first_seen_changed = False

    for r in rows:
        if r.host != target_host:
            continue
        if r.paused:
            statuses.append(JobStatus(r.name, r.host, r.kind, r.owner, 'PAUSED', None, None, r.window_seconds, r.report, r.pause_reason))
            continue
        if r.report_kind == 'exempt':
            statuses.append(JobStatus(r.name, r.host, r.kind, r.owner, 'EXEMPT', None, None, r.window_seconds, r.report, r.report_arg))
            continue
        if r.report_kind == 'none':
            statuses.append(JobStatus(r.name, r.host, r.kind, r.owner, 'UNWATCHED', None, None, r.window_seconds, r.report, r.report_arg))
            continue
        if target_host != local_host:
            statuses.append(JobStatus(r.name, r.host, r.kind, r.owner, 'UNWATCHED', None, None, r.window_seconds, r.report, f'run on {r.host}'))
            continue

        if is_deadman_run and r.name == DEADMAN_JOB_NAME:
            statuses.append(JobStatus(r.name, r.host, r.kind, r.owner, 'OK', now, 0, r.window_seconds, r.report, 'running'))
            continue

        if r.name not in first_seen:
            first_seen[r.name] = now
            first_seen_changed = True

        st, act_mut = _eval_watched_row(r, now, sd, first_seen, active_seen, clock_shift)
        if act_mut:
            active_changed = True
        statuses.append(st)

    if active_changed and target_host == local_host:
        ensure_state_dirs(sd)
        atomic_write_json(sd / 'active_seen.json', active_seen)
    if first_seen_changed and is_deadman_run and target_host == local_host:
        ensure_state_dirs(sd)
        atomic_write_json(sd / 'first_seen.json', first_seen)

    return statuses


def _send_mail(owner: str, kind: str, body: str) -> tuple[bool, str]:
    raw_cmd = os.environ.get('CFN_SCHEDULE_MAIL_CMD', '').strip()
    if raw_cmd:
        argv = shlex.split(raw_cmd)
    else:
        argv = [str(Path.home() / '.claude/skills/cfn-mailbox/mailbox.sh'), 'send']
    argv.extend([owner, '--kind', kind, body])
    try:
        res = subprocess.run(argv, text=True, capture_output=True)
    except OSError as exc:
        return False, str(exc)
    if res.returncode != 0:
        err = res.stderr.strip() or res.stdout.strip() or f'exit {res.returncode}'
        return False, err[:200]
    return True, ''


def _format_alarm_body(local_host: str, items: list[JobStatus]) -> str:
    """Format grouped alarm mail body. Never includes command text."""
    lines = [f'cfn-schedule alarm on {local_host} ({len(items)} job(s)):']
    for st in sorted(items, key=lambda x: x.name):
        lines.append(
            f'- {st.name}: {st.state} age={format_duration(st.age_seconds)} window={format_duration(st.window_seconds)}'
        )
    return '\n'.join(lines)


def _format_recovery_body(local_host: str, items: list[JobStatus]) -> str:
    lines = [f'cfn-schedule recovered on {local_host} ({len(items)} job(s)):']
    for st in sorted(items, key=lambda x: x.name):
        lines.append(f'- {st.name}: OK (last_ok={format_iso(st.last_ok)})')
    return '\n'.join(lines)


def run_deadman(
    rows: list[Row],
    local_host: str,
    act: bool = False,
    quiet: bool = False,
    sdir: Path | None = None,
) -> tuple[int, list[str]]:
    """Run dead-man evaluation and alerting. Always writes deadman's own stamp.

    Returns (exit_code, output_lines).
    """
    sd = sdir or state_dir()
    ensure_state_dirs(sd)
    now = now_epoch()
    remail_sec = remail_seconds()
    dm_state_path = sd / 'deadman.json'
    dm_state = read_json_file(dm_state_path, {'alarms': {}, 'clock_shift': None})
    alarms_state: dict = dm_state.get('alarms') if isinstance(dm_state.get('alarms'), dict) else {}
    clock_shift: dict | None = dm_state.get('clock_shift') if isinstance(dm_state.get('clock_shift'), dict) else None

    # Detect sleep / downtime from deadman's own previous stamp.
    dm_row = next((r for r in rows if r.host == local_host and r.name == DEADMAN_JOB_NAME), None)
    dm_interval = (dm_row.interval_seconds if dm_row and dm_row.interval_seconds else 300)
    prev_dm_ts = _read_prev_deadman_ts(sd)
    machine_down = False
    down_gap = 0
    if prev_dm_ts is not None and (now - prev_dm_ts) > 3 * dm_interval:
        machine_down = True
        down_gap = now - prev_dm_ts
        clock_shift = {'resume_at': now, 'gap': down_gap}
        if act:
            dm_state['clock_shift'] = clock_shift

    statuses = evaluate_statuses(
        rows,
        target_host=local_host,
        local_host=local_host,
        now=now,
        sdir=sd,
        is_deadman_run=True,
        clock_shift=clock_shift,
    )

    out_lines: list[str] = []
    mail_failed = False

    if not quiet:
        for st in statuses:
            out_lines.append(
                f'{st.name}\t{st.state}\tlast_ok={format_iso(st.last_ok)}\tage={format_duration(st.age_seconds)}\twindow={format_duration(st.window_seconds)}'
            )
    else:
        for st in statuses:
            if st.state in ALARM_STATES:
                out_lines.append(
                    f'{st.name}\t{st.state}\tlast_ok={format_iso(st.last_ok)}\tage={format_duration(st.age_seconds)}\twindow={format_duration(st.window_seconds)}'
                )

    if machine_down:
        dm_owner = dm_row.owner if dm_row else (rows[0].owner if rows else 'michael/me')
        watched_count = sum(1 for st in statuses if st.state not in ('PAUSED', 'EXEMPT', 'UNWATCHED'))
        fyi_text = (
            f'cfn-schedule on {local_host}: machine resumed after {format_duration(down_gap)} downtime; '
            f'restarted clocks for {watched_count} watched job(s); suppressing LATE mails this run.'
        )
        if act:
            ok, err = _send_mail(dm_owner, 'fyi', fyi_text)
            if ok:
                out_lines.append(f'MAIL sent {dm_owner} fyi downtime={format_duration(down_gap)}')
            else:
                mail_failed = True
                out_lines.append(f'MAIL FAIL {dm_owner} fyi {err}')
        else:
            out_lines.append(f'MAIL dry {dm_owner} fyi {fyi_text}')

    # Determine due alarms (suppress LATE mails when machine_down triggered this run).
    due_by_owner: dict[str, list[JobStatus]] = {}
    alarm_statuses = [st for st in statuses if st.state in ALARM_STATES]
    for st in alarm_statuses:
        if machine_down and st.state == 'LATE':
            continue
        prev = alarms_state.get(st.name)
        should_mail = False
        if not isinstance(prev, dict):
            should_mail = True
        elif prev.get('state') != st.state:
            should_mail = True
        elif (now - int(prev.get('last_mailed_at', 0))) >= remail_sec:
            should_mail = True
        if should_mail:
            due_by_owner.setdefault(st.owner, []).append(st)

    for owner, items in sorted(due_by_owner.items()):
        body = _format_alarm_body(local_host, items)
        if act:
            ok, err = _send_mail(owner, 'ask', body)
            if ok:
                names = ','.join(x.name for x in items)
                out_lines.append(f'MAIL sent {owner} ask jobs={names}')
                for st in items:
                    prev = alarms_state.get(st.name)
                    first_at = prev.get('first_alarm_at', now) if isinstance(prev, dict) else now
                    alarms_state[st.name] = {
                        'state': st.state,
                        'owner': st.owner,
                        'first_alarm_at': first_at,
                        'last_mailed_at': now,
                    }
            else:
                mail_failed = True
                out_lines.append(f'MAIL FAIL {owner} ask {err}')
        else:
            out_lines.append(f'MAIL dry {owner} ask {body.replace(chr(10), " | ")}')

    # Recovery mails for jobs previously alarmed that are now OK.
    by_name = {st.name: st for st in statuses}
    recovered_by_owner: dict[str, list[JobStatus]] = {}
    to_clear_silently: list[str] = []

    for job_name, rec in list(alarms_state.items()):
        st = by_name.get(job_name)
        if st is None or st.state in ('PAUSED', 'EXEMPT', 'UNWATCHED'):
            to_clear_silently.append(job_name)
        elif st.state == 'OK':
            recovered_by_owner.setdefault(st.owner, []).append(st)

    for job_name in to_clear_silently:
        alarms_state.pop(job_name, None)

    for owner, items in sorted(recovered_by_owner.items()):
        body = _format_recovery_body(local_host, items)
        if act:
            ok, err = _send_mail(owner, 'fyi', body)
            if ok:
                names = ','.join(x.name for x in items)
                out_lines.append(f'MAIL sent {owner} fyi recovered={names}')
                for st in items:
                    alarms_state.pop(st.name, None)
            else:
                mail_failed = True
                out_lines.append(f'MAIL FAIL {owner} fyi {err}')
        else:
            out_lines.append(f'MAIL dry {owner} fyi {body.replace(chr(10), " | ")}')

    if act:
        dm_state['alarms'] = alarms_state
        atomic_write_json(dm_state_path, dm_state)

    if mail_failed:
        rc = 7
    elif alarm_statuses:
        rc = 1
    else:
        rc = 0

    write_deadman_stamp(sd, now, rc)
    return rc, out_lines
