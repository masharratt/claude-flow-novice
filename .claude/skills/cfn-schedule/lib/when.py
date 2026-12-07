"""Cron and systemd timer schedule parsing, duration parsing, and auto-window calculation."""
from __future__ import annotations

from datetime import datetime, timedelta, timezone
import re

DURATION_RE = re.compile(r'^([1-9]\d*)([smhd])$')
UNIT_SECONDS = {'s': 1, 'm': 60, 'h': 3600, 'd': 86400}

MONTH_NAMES = {
    'jan': 1, 'feb': 2, 'mar': 3, 'apr': 4, 'may': 5, 'jun': 6,
    'jul': 7, 'aug': 8, 'sep': 9, 'oct': 10, 'nov': 11, 'dec': 12,
}
DOW_NAMES = {
    'sun': 0, 'mon': 1, 'tue': 2, 'wed': 3, 'thu': 4, 'fri': 5, 'sat': 6,
}

SYSTEMD_SPAN_PART_RE = re.compile(
    r'(\d+(?:\.\d+)?)\s*(usec|us|msec|ms|seconds|second|sec|s|minutes|minute|min|m|hours|hour|hr|h|days|day|d|weeks|week|w)\b',
    re.IGNORECASE,
)
SYSTEMD_SPAN_MULT = {
    'us': 1e-6, 'usec': 1e-6,
    'ms': 1e-3, 'msec': 1e-3,
    's': 1, 'sec': 1, 'second': 1, 'seconds': 1,
    'm': 60, 'min': 60, 'minute': 60, 'minutes': 60,
    'h': 3600, 'hr': 3600, 'hour': 3600, 'hours': 3600,
    'd': 86400, 'day': 86400, 'days': 86400,
    'w': 604800, 'week': 604800, 'weeks': 604800,
}

DAILY_CALENDAR_RE = re.compile(r'^\*-\*-\*\s+(\d{1,2}):(\d{2})(?::(\d{2}))?$')

KNOWN_TIMER_KEYS = frozenset({
    'OnActiveSec',
    'OnBootSec',
    'OnStartupSec',
    'OnUnitActiveSec',
    'OnUnitInactiveSec',
    'OnCalendar',
    'AccuracySec',
    'RandomizedDelaySec',
    'FixedRandomDelay',
    'OnClockChange',
    'OnTimezoneChange',
    'Unit',
    'Persistent',
    'WakeSystem',
    'RemainAfterElapse',
})


class WhenError(ValueError):
    """Raised when a schedule spec or duration cannot be parsed."""


def parse_duration(spec: str) -> int:
    """Parse a positive duration like 90s, 15m, 26h, 8d into seconds."""
    m = DURATION_RE.fullmatch(spec.strip())
    if not m:
        raise WhenError(f'bad duration {spec!r} (expected <int>s|m|h|d)')
    return int(m.group(1)) * UNIT_SECONDS[m.group(2)]


def format_duration(seconds: int | float | None) -> str:
    """Format seconds into a compact human-readable string."""
    if seconds is None:
        return '-'
    sec = int(round(seconds))
    if sec < 0:
        return f'-{format_duration(-sec)}'
    if sec == 0:
        return '0s'
    if sec % 86400 == 0:
        return f'{sec // 86400}d'
    if sec % 3600 == 0:
        return f'{sec // 3600}h'
    if sec % 60 == 0:
        return f'{sec // 60}m'
    if sec >= 3600:
        return f'{sec / 3600:.1f}h'
    if sec >= 60:
        return f'{sec / 60:.1f}m'
    return f'{sec}s'


def parse_systemd_span(spec: str) -> int:
    """Parse a systemd time span (e.g. '2min', '60s', '1h 30min') into integer seconds."""
    text = spec.strip()
    if not text:
        raise WhenError('empty systemd time span')
    if text.isdigit():
        return int(text)
    pos = 0
    total = 0.0
    matched = False
    for m in SYSTEMD_SPAN_PART_RE.finditer(text):
        if text[pos:m.start()].strip():
            raise WhenError(f'invalid systemd time span {spec!r}')
        matched = True
        total += float(m.group(1)) * SYSTEMD_SPAN_MULT[m.group(2).lower()]
        pos = m.end()
    if not matched or text[pos:].strip():
        raise WhenError(f'invalid systemd time span {spec!r}')
    sec = int(round(total))
    if sec <= 0:
        raise WhenError(f'systemd time span must be positive: {spec!r}')
    return sec


def _parse_cron_atom(tok: str, lo: int, hi: int, names: dict[str, int] | None, wrap_seven: bool) -> int:
    key = tok.lower()
    if names and key in names:
        val = names[key]
    else:
        if not tok.isdigit():
            raise WhenError(f'invalid cron token {tok!r}')
        val = int(tok)
    if wrap_seven and val == 7:
        val = 0
    if val < lo or val > hi:
        raise WhenError(f'cron value {tok!r} out of range {lo}..{hi}')
    return val


def _parse_cron_field(field: str, lo: int, hi: int, names: dict[str, int] | None = None, wrap_seven: bool = False) -> tuple[set[int], bool]:
    """Return (allowed_values, is_wildcard) for one 5-field cron component."""
    if not field:
        raise WhenError('empty cron field')
    wildcard = field == '*' or field.startswith('*/')
    out: set[int] = set()
    for part in field.split(','):
        if not part:
            raise WhenError(f'empty list element in cron field {field!r}')
        step = 1
        if '/' in part:
            pieces = part.split('/')
            if len(pieces) != 2 or not pieces[1].isdigit() or int(pieces[1]) <= 0:
                raise WhenError(f'invalid cron step in {part!r}')
            base, step = pieces[0], int(pieces[1])
        else:
            base = part
        if base == '*':
            start, end = lo, hi
        elif '-' in base:
            bounds = base.split('-')
            if len(bounds) != 2:
                raise WhenError(f'invalid cron range {base!r}')
            start = _parse_cron_atom(bounds[0], lo, hi, names, wrap_seven=False)
            end = _parse_cron_atom(bounds[1], lo, hi, names, wrap_seven=False)
            if wrap_seven and end == 7:
                # Allow 5-7 to include Sunday (0)
                for v in range(start, 7, step):
                    out.add(v % 7)
                if (7 - start) % step == 0:
                    out.add(0)
                continue
            if start > end:
                raise WhenError(f'reversed cron range {base!r}')
        else:
            start = _parse_cron_atom(base, lo, hi, names, wrap_seven=wrap_seven)
            if '/' in part:
                end = hi
            else:
                out.add(start)
                continue
        for v in range(start, end + 1, step):
            out.add(0 if (wrap_seven and v == 7) else v)
    if not out:
        raise WhenError(f'cron field matched no values: {field!r}')
    return out, wildcard


def parse_cron(spec: str) -> dict:
    """Validate and parse a 5-field cron expression."""
    parts = spec.split()
    if len(parts) != 5:
        raise WhenError(f'cron spec needs 5 fields, got {len(parts)}: {spec!r}')
    minutes, _ = _parse_cron_field(parts[0], 0, 59)
    hours, _ = _parse_cron_field(parts[1], 0, 23)
    doms, dom_wild = _parse_cron_field(parts[2], 1, 31)
    months, _ = _parse_cron_field(parts[3], 1, 12, names=MONTH_NAMES)
    dows, dow_wild = _parse_cron_field(parts[4], 0, 7, names=DOW_NAMES, wrap_seven=True)
    return {
        'minutes': sorted(minutes),
        'hours': sorted(hours),
        'doms': doms,
        'dom_wild': dom_wild,
        'months': months,
        'dows': dows,
        'dow_wild': dow_wild,
    }


def _day_matches(parsed: dict, dt: datetime) -> bool:
    if dt.month not in parsed['months']:
        return False
    dom_ok = dt.day in parsed['doms']
    # Python weekday(): Mon=0..Sun=6; cron dow: Sun=0, Mon=1..Sat=6
    cron_dow = (dt.weekday() + 1) % 7
    dow_ok = cron_dow in parsed['dows']
    if parsed['dom_wild'] and parsed['dow_wild']:
        return True
    if parsed['dom_wild']:
        return dow_ok
    if parsed['dow_wild']:
        return dom_ok
    return dom_ok or dow_ok


def cron_max_gap_seconds(spec: str, start_epoch: int | None = None) -> int:
    """Return the largest gap (seconds) between consecutive cron fire times over an 8-day span."""
    parsed = parse_cron(spec)
    # Use a fixed deterministic UTC Monday reference if start_epoch is not given,
    # or the supplied start_epoch. Scanning 8 days from the first fire time covers
    # any weekly pattern cleanly regardless of starting day-of-week.
    if start_epoch is None:
        base = datetime(2025, 12, 1, 0, 0, tzinfo=timezone.utc)
    else:
        base = datetime.fromtimestamp(start_epoch, tz=timezone.utc).replace(second=0, microsecond=0)

    fires: list[datetime] = []
    first_fire: datetime | None = None
    horizon_days = 366

    day_dt = base.replace(hour=0, minute=0)
    for offset in range(horizon_days):
        cur_day = day_dt + timedelta(days=offset)
        if not _day_matches(parsed, cur_day):
            continue
        for h in parsed['hours']:
            for m in parsed['minutes']:
                cand = cur_day.replace(hour=h, minute=m)
                if cand < base:
                    continue
                if first_fire is None:
                    first_fire = cand
                fires.append(cand)
                if first_fire is not None and len(fires) >= 2 and (cand - first_fire) >= timedelta(days=8):
                    break
            else:
                continue
            break
        if first_fire is not None and len(fires) >= 2 and (fires[-1] - first_fire) >= timedelta(days=8):
            break

    if len(fires) < 2:
        raise WhenError(f'cron spec fires fewer than twice in 366 days: {spec!r}')

    max_gap = 0
    for i in range(1, len(fires)):
        gap = int((fires[i] - fires[i - 1]).total_seconds())
        if gap > max_gap:
            max_gap = gap
    return max_gap


def parse_timer_when(spec: str) -> list[tuple[str, str]]:
    """Parse timer `when` column (`Key=Val;Key=Val`) into an ordered list of (key, value) pairs."""
    if not spec or spec == '-':
        raise WhenError('timer when cannot be empty or "-"')
    pairs: list[tuple[str, str]] = []
    has_trigger = False
    for raw in spec.split(';'):
        item = raw.strip()
        if not item or '=' not in item:
            raise WhenError(f'timer when item must be Key=Value: {raw!r}')
        key, val = item.split('=', 1)
        key = key.strip()
        val = val.strip()
        if not key or not val:
            raise WhenError(f'timer when item has empty key or value: {raw!r}')
        if key not in KNOWN_TIMER_KEYS:
            raise WhenError(f'unknown [Timer] key {key!r}')
        if key.startswith('On'):
            has_trigger = True
        if key in ('OnBootSec', 'OnStartupSec', 'OnActiveSec', 'OnUnitActiveSec', 'OnUnitInactiveSec', 'AccuracySec', 'RandomizedDelaySec'):
            parse_systemd_span(val)
        pairs.append((key, val))
    if not has_trigger:
        raise WhenError(f'timer when needs at least one On...= trigger: {spec!r}')
    return pairs


def timer_interval_seconds(spec: str) -> int:
    """Return the recurring interval in seconds for supported timer specs, else raise WhenError."""
    pairs = parse_timer_when(spec)
    by_key: dict[str, list[str]] = {}
    for k, v in pairs:
        by_key.setdefault(k, []).append(v)

    for key in ('OnUnitActiveSec', 'OnUnitInactiveSec', 'OnActiveSec'):
        if key in by_key:
            return max(parse_systemd_span(v) for v in by_key[key])

    if 'OnCalendar' in by_key:
        intervals: list[int] = []
        for cal in by_key['OnCalendar']:
            low = cal.strip().lower()
            if low == 'minutely':
                intervals.append(60)
            elif low == 'hourly':
                intervals.append(3600)
            elif low == 'daily':
                intervals.append(86400)
            elif low == 'weekly':
                intervals.append(7 * 86400)
            else:
                m = DAILY_CALENDAR_RE.fullmatch(cal.strip())
                if m:
                    hh, mm = int(m.group(1)), int(m.group(2))
                    ss = int(m.group(3)) if m.group(3) is not None else 0
                    if 0 <= hh <= 23 and 0 <= mm <= 59 and 0 <= ss <= 59:
                        intervals.append(86400)
                        continue
                raise WhenError(f'OnCalendar={cal!r} cannot use window=auto; set an explicit window')
        return max(intervals)

    raise WhenError(f'timer spec {spec!r} has no recurring interval for window=auto')


def grace_for_gap(gap_seconds: int) -> int:
    """Grace = max(5m, 10% of the gap)."""
    return max(300, int(round(gap_seconds * 0.10)))


def compute_interval_seconds(kind: str, when: str, now_epoch: int | None = None) -> int:
    """Compute the base recurrence interval (without grace) for cron or timer rows."""
    if kind == 'cron':
        return cron_max_gap_seconds(when, start_epoch=now_epoch)
    if kind == 'timer':
        return timer_interval_seconds(when)
    raise WhenError(f'kind={kind!r} does not support auto interval')


def compute_window_seconds(kind: str, when: str, window_spec: str, now_epoch: int | None = None) -> int | None:
    """Compute the allowed window in seconds, or None when window_spec is '-'."""
    if window_spec == '-':
        return None
    if window_spec == 'auto':
        gap = compute_interval_seconds(kind, when, now_epoch=now_epoch)
        return gap + grace_for_gap(gap)
    return parse_duration(window_spec)
