"""Crontab rendering, block merging, conflict checks, and live crontab I/O."""
from __future__ import annotations

import os
import re
import subprocess

from rows import Row, home_for_host


class CronError(Exception):
    """Unreadable or malformed crontab (exit 4)."""


class CronConflictError(Exception):
    """Live crontab conflict requiring operator action or --adopt (exit 3)."""


def escape_cron_percent(text: str) -> str:
    """Escape bare '%' as '\\%' without double-escaping an already-escaped '\\%'."""
    out: list[str] = []
    bs_count = 0
    for ch in text:
        if ch == '\\':
            bs_count += 1
            out.append(ch)
        elif ch == '%':
            if bs_count % 2 == 0:
                out.append('\\')
            out.append('%')
            bs_count = 0
        else:
            bs_count = 0
            out.append(ch)
    return ''.join(out)


def unescape_cron_percent(text: str) -> str:
    """Inverse of escape_cron_percent for comparing rendered lines to raw commands."""
    return text.replace('\\%', '%')


def shell_single_quote_escape(text: str) -> str:
    return text.replace("'", "'\\''")


def render_cron_row(row: Row, local_host: str) -> str:
    """Render one managed cron row into a single crontab line."""
    if row.wrap:
        home = home_for_host(row.host, local_host=local_host)
        runner = f'{home}/.claude/skills/cfn-schedule/bin/cfn-job-run'
        escaped = shell_single_quote_escape(row.command)
        cmd = f"{runner} {row.name} -- /bin/sh -c '{escaped}'"
    else:
        cmd = row.command
    cmd = escape_cron_percent(cmd)
    line = f'{row.when} {cmd}  # cfn:{row.name}'
    if row.paused:
        return f'#PAUSED {row.pause_reason} {line}'
    return line


def block_markers(source: str) -> tuple[str, str]:
    return f'# BEGIN CFN-SCHEDULE {source}', f'# END CFN-SCHEDULE {source}'


def _foreign_block_indices(lines: list[str], own_begins: set[str]) -> dict[int, str]:
    """Map line index -> foreign block name for lines inside non-owned '# BEGIN X'..'# END X' blocks."""
    idx_map: dict[int, str] = {}
    i = 0
    while i < len(lines):
        m = re.fullmatch(r'# BEGIN (.+)', lines[i])
        if m and lines[i] not in own_begins:
            bname = m.group(1)
            end_marker = f'# END {bname}'
            end_idx = next((j for j in range(i + 1, len(lines)) if lines[j] == end_marker), None)
            if end_idx is not None:
                for k in range(i + 1, end_idx):
                    idx_map[k] = bname
                i = end_idx + 1
                continue
        i += 1
    return idx_map


def _line_matches_row(live_line: str, row: Row) -> str | None:
    """Return the matched conflict key/reason if an active live line matches row, else None."""
    stripped = live_line.strip()
    if not stripped or stripped.startswith('#'):
        return None
    if row.command in stripped or escape_cron_percent(row.command) in stripped:
        return 'command'
    for key in sorted(row.conflict_keys):
        if key in stripped or escape_cron_percent(key) in stripped:
            return key
    return None


def merge_crontab(
    live: str,
    rows: list[Row],
    sources: list[str],
    local_host: str,
    adopt: bool = False,
) -> tuple[str, list[str]]:
    """Render managed blocks into live crontab text.

    Returns (new_crontab_text, adopted_notes).
    Raises CronError on malformed markers, CronConflictError on conflicts.
    """
    lines = live.splitlines()
    managed_by_source: dict[str, list[Row]] = {s: [] for s in sources}
    for r in rows:
        if r.host == local_host and r.kind == 'cron' and r.managed:
            managed_by_source.setdefault(r.source, []).append(r)

    own_ranges: dict[str, tuple[int, int]] = {}
    own_begins: set[str] = set()
    own_line_indices: dict[str, set[int]] = {}

    for src in sources:
        b, e = block_markers(src)
        own_begins.add(b)
        nb, ne = lines.count(b), lines.count(e)
        if nb != ne or nb > 1:
            raise CronError(f'malformed schedule markers for source {src!r} in live crontab')
        if nb == 1:
            bi, ei = lines.index(b), lines.index(e)
            if bi > ei:
                raise CronError(f'reversed schedule markers for source {src!r} in live crontab')
            own_ranges[src] = (bi, ei)
            own_line_indices[src] = set(range(bi, ei + 1))
        else:
            own_line_indices[src] = set()

    all_own_indices: set[int] = set()
    for s_idx in own_line_indices.values():
        all_own_indices.update(s_idx)

    foreign_map = _foreign_block_indices(lines, own_begins)

    adopted_indices: set[int] = set()
    adopted_notes: list[str] = []

    for src in sources:
        for r in managed_by_source.get(src, []):
            my_block = own_line_indices.get(src, set())
            for i, line in enumerate(lines):
                if i in my_block:
                    continue
                hit = _line_matches_row(line, r)
                if not hit:
                    continue
                if i in foreign_map:
                    raise CronConflictError(
                        f'row {r.name} conflicts with line {i + 1} inside foreign block [{foreign_map[i]}] (matched {hit})'
                    )
                if i in all_own_indices:
                    raise CronConflictError(
                        f'row {r.name} conflicts with line {i + 1} in another cfn-schedule block (matched {hit})'
                    )
                if adopt:
                    if i not in adopted_indices:
                        adopted_indices.add(i)
                        adopted_notes.append(f'adopt cron line {i + 1} for row {r.name} (matched {hit})')
                else:
                    raise CronConflictError(
                        f'row {r.name} conflicts with unmarked live crontab line {i + 1} (matched {hit}); re-run with --adopt'
                    )

    def _block_lines(src: str) -> list[str]:
        b, e = block_markers(src)
        rendered = [render_cron_row(r, local_host) for r in managed_by_source.get(src, [])]
        return [b, *rendered, e]

    out_lines: list[str] = []
    replaced_sources: set[str] = set()
    skip_until: int | None = None

    begin_to_src = {block_markers(src)[0]: src for src in sources}

    for i, line in enumerate(lines):
        if skip_until is not None:
            if i <= skip_until:
                continue
            skip_until = None
        if i in adopted_indices:
            continue
        if line in begin_to_src:
            src = begin_to_src[line]
            _, ei = own_ranges[src]
            replaced_sources.add(src)
            if managed_by_source.get(src):
                out_lines.extend(_block_lines(src))
            skip_until = ei
            continue
        out_lines.append(line)

    for src in sources:
        if src in replaced_sources:
            continue
        if managed_by_source.get(src):
            out_lines.extend(_block_lines(src))

    if not out_lines:
        return '', adopted_notes
    return '\n'.join(out_lines) + '\n', adopted_notes


def read_live_crontab() -> str:
    """Read the local user's crontab using CFN_SCHEDULE_CRONTAB_READ or 'crontab -l'."""
    cmd = os.environ.get('CFN_SCHEDULE_CRONTAB_READ', '').strip() or 'crontab -l'
    res = subprocess.run(['bash', '-c', f'LC_ALL=C {cmd}'], text=True, capture_output=True)
    if res.returncode == 0:
        return res.stdout
    if res.returncode == 1 and 'no crontab for ' in res.stderr:
        return ''
    detail = res.stderr.strip()[:200] or f'exit {res.returncode}'
    raise CronError(f'cannot read live crontab: {detail}')


def write_live_crontab(content: str) -> None:
    """Write crontab text using CFN_SCHEDULE_CRONTAB_WRITE or 'crontab -'."""
    cmd = os.environ.get('CFN_SCHEDULE_CRONTAB_WRITE', '').strip() or 'crontab -'
    res = subprocess.run(['bash', '-c', cmd], input=content, text=True, capture_output=True)
    if res.returncode != 0:
        detail = res.stderr.strip()[:200] or f'exit {res.returncode}'
        raise CronError(f'crontab write failed: {detail}')
