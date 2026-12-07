"""Parse, expand, and validate #cfn-schedule v1 row files."""
from __future__ import annotations

from dataclasses import dataclass, field
import os
from pathlib import Path
import re
import socket

from when import WhenError, compute_interval_seconds, compute_window_seconds, parse_cron, parse_timer_when

HEADER_RE = re.compile(r'^#cfn-schedule\s+v1\s+source=([a-z0-9-]+)\s*$')
NAME_RE = re.compile(r'^[a-z0-9][a-z0-9_-]{0,63}$')
HOST_NAME_RE = re.compile(r'^[a-z0-9][a-z0-9_-]*$')
VAR_NAME_RE = re.compile(r'^[a-zA-Z0-9_-]+$')
OWNER_RE = re.compile(r'^[a-zA-Z0-9._-]+/(?:s/[a-zA-Z0-9._-]+|p/[a-zA-Z0-9._-]+|me)$')
UNIT_RE = re.compile(r'^[a-zA-Z0-9@._-]+$')

KINDS = ('cron', 'timer', 'service', 'external')
KNOWN_OPTS = frozenset({'managed', 'state', 'key', 'unit', 'wrap'})
WRAPPER_SCRIPTS = frozenset({'run-registered.sh', 'cfn-job-run'})


class RowError(Exception):
    """Raised when a row file or directive fails validation (CLI exit 2)."""


@dataclass
class HostDef:
    name: str
    tag: str
    ssh: str | None = None


@dataclass
class Row:
    name: str
    source: str
    file: str
    line: int
    host: str
    kind: str
    when: str
    raw_command: str
    command: str
    owner: str
    window: str
    window_seconds: int | None
    interval_seconds: int | None
    report: str
    report_kind: str
    report_arg: str
    raw_opts: str
    managed: bool
    paused: bool
    pause_reason: str
    key: str
    unit: str
    wrap: bool
    extra_opts: dict[str, str] = field(default_factory=dict)
    conflict_keys: set[str] = field(default_factory=set)

    def to_export_dict(self) -> dict:
        return {
            'name': self.name,
            'source': self.source,
            'file': self.file,
            'line': self.line,
            'host': self.host,
            'kind': self.kind,
            'when': self.when,
            'command': self.command,
            'raw_command': self.raw_command,
            'owner': self.owner,
            'window': self.window,
            'window_seconds': self.window_seconds,
            'interval_seconds': self.interval_seconds,
            'report': self.report,
            'report_kind': self.report_kind,
            'report_arg': self.report_arg,
            'managed': self.managed,
            'paused': self.paused,
            'pause_reason': self.pause_reason,
            'key': self.key,
            'unit': self.unit,
            'wrap': self.wrap,
            'keys': sorted(self.conflict_keys),
            'extra_opts': dict(self.extra_opts),
        }


@dataclass
class ScheduleData:
    sources: list[tuple[str, str]]
    hosts: dict[str, HostDef]
    rows: list[Row]


def home_for_host(host: str, local_host: str | None = None) -> str:
    override = os.environ.get('CFN_SCHEDULE_HOME', '').strip()
    if override and (local_host is None or host == local_host):
        return override
    if local_host is None or host == local_host:
        return str(Path.home())
    return '$HOME'


def expand_vars(text: str, host: str, file_vars: dict[tuple[str, str], str], home_val: str) -> str:
    """Expand {name} variables for host plus built-in {home}. Never treats shell braces as format strings."""
    out = text
    # Expand user-defined vars first (allowing them to reference {home}), then {home}.
    host_vars = [(k, v) for (h, k), v in file_vars.items() if h == host]
    for _ in range(3):
        changed = False
        for k, v in host_vars:
            token = '{' + k + '}'
            if token in out:
                out = out.replace(token, v)
                changed = True
        if '{home}' in out:
            out = out.replace('{home}', home_val)
            changed = True
        if not changed:
            break
    return out


def expand_path_value(path_text: str, home_val: str) -> str:
    if path_text.startswith('~/'):
        return home_val + path_text[1:]
    if path_text == '~':
        return home_val
    return path_text


def extract_conflict_keys(command: str, explicit_key: str = '') -> set[str]:
    """Conflict keys that identify a cron row in a live crontab line."""
    toks = [t.strip('"\'') for t in re.split(r'\s+', command)]
    names: set[str] = set()
    for t in toks:
        if re.search(r'\.(sh|py|mjs|ts)$', t):
            names.add(Path(t).name)
    for m in re.finditer(r"tools/m2['\"]?\s+(\w+\s+[\w-]+)", command):
        names.add(m.group(1))
    for m in re.finditer(r"(?:^|[\s/'\"])cfn-schedule['\"]?\s+([\w-]+)", command):
        names.add(f'cfn-schedule {m.group(1)}')
    if explicit_key:
        names.add(explicit_key)
    return names - WRAPPER_SCRIPTS


def _parse_host_directive(text: str, where: str) -> HostDef:
    parts = text.split()
    if len(parts) < 3:
        raise RowError(f'{where}: @host needs <name> tag=<tag> [ssh=<alias>]')
    hname = parts[1]
    if not HOST_NAME_RE.fullmatch(hname):
        raise RowError(f'{where}: invalid host name {hname!r}')
    tag = None
    ssh = None
    for tok in parts[2:]:
        if '=' not in tok:
            raise RowError(f'{where}: bad @host attribute {tok!r}')
        k, v = tok.split('=', 1)
        if k == 'tag' and v:
            tag = v
        elif k == 'ssh' and v:
            ssh = v
        else:
            raise RowError(f'{where}: unknown or empty @host attribute {tok!r}')
    if not tag:
        raise RowError(f'{where}: @host {hname!r} missing tag=<mailbox HOST_TAG>')
    return HostDef(name=hname, tag=tag, ssh=ssh)


def _parse_var_directive(text: str, where: str, hosts: dict[str, HostDef]) -> tuple[str, str, str]:
    parts = text.split(None, 3)
    if len(parts) < 4:
        raise RowError(f'{where}: @var needs <host> <name> <value>')
    _, hname, vname, vval = parts
    if hname not in hosts:
        raise RowError(f'{where}: @var references undeclared host {hname!r}')
    if not VAR_NAME_RE.fullmatch(vname) or vname == 'home':
        raise RowError(f'{where}: invalid @var name {vname!r}')
    if not vval.strip():
        raise RowError(f'{where}: @var {vname!r} value is empty')
    return hname, vname, vval


def _parse_report(report: str, kind: str, where: str) -> tuple[str, str]:
    if report == 'stamp':
        return 'stamp', ''
    if report == 'active':
        if kind == 'external':
            raise RowError(f'{where}: report=active is not valid for external rows')
        return 'active', ''
    for prefix in ('stamp:', 'file:', 'none:', 'exempt:'):
        if report.startswith(prefix):
            arg = report[len(prefix):].strip()
            if not arg:
                raise RowError(f'{where}: report {prefix[:-1]!r} requires a non-empty value')
            return prefix[:-1], report[len(prefix):]
    raise RowError(f'{where}: unknown report type {report!r}')


def _parse_opts(raw_opts: str, report_kind: str, kind: str, name: str, where: str) -> dict:
    managed = True
    paused = False
    pause_reason = ''
    key = ''
    unit = name
    wrap: bool | None = None
    extra: dict[str, str] = {}

    if raw_opts != '-':
        for item in raw_opts.split(';'):
            if not item or '=' not in item:
                raise RowError(f'{where}: bad opt {item!r} (expected k=v)')
            k, v = item.split('=', 1)
            if k.startswith('x-'):
                extra[k] = v
                continue
            if k not in KNOWN_OPTS:
                raise RowError(f'{where}: unknown opt {k!r}')
            if k == 'managed':
                if v not in ('0', '1'):
                    raise RowError(f'{where}: managed must be 0 or 1, got {v!r}')
                managed = (v == '1')
            elif k == 'state':
                if v == 'active':
                    paused = False
                    pause_reason = ''
                elif v.startswith('paused:'):
                    reason = v[len('paused:'):].strip()
                    if not reason:
                        raise RowError(f'{where}: state=paused:<reason> needs a reason')
                    paused = True
                    pause_reason = reason
                else:
                    raise RowError(f'{where}: invalid state {v!r}')
            elif k == 'key':
                if kind != 'cron':
                    raise RowError(f'{where}: key= opt is valid for cron rows only')
                if not v or v != v.strip():
                    raise RowError(f'{where}: key= must be non-empty without outer whitespace')
                key = v
            elif k == 'unit':
                if not UNIT_RE.fullmatch(v):
                    raise RowError(f'{where}: invalid unit name {v!r}')
                unit = v
            elif k == 'wrap':
                if v not in ('0', '1'):
                    raise RowError(f'{where}: wrap must be 0 or 1, got {v!r}')
                wrap = (v == '1')

    if wrap is None:
        wrap = (report_kind == 'stamp')

    return {
        'managed': managed,
        'paused': paused,
        'pause_reason': pause_reason,
        'key': key,
        'unit': unit,
        'wrap': wrap,
        'extra': extra,
    }


def resolve_source_paths(cli_files: list[str] | None = None) -> list[Path]:
    """Resolve row files from CLI args, CFN_SCHEDULE_FILES, or ~/.config/cfn-schedule/sources."""
    if cli_files:
        paths = [Path(p).expanduser() for p in cli_files if p.strip()]
        if not paths:
            raise RowError('no schedule files provided')
        return paths

    env_files = os.environ.get('CFN_SCHEDULE_FILES', '').strip()
    if env_files:
        paths = [Path(p).expanduser() for p in env_files.split(':') if p.strip()]
        if not paths:
            raise RowError('CFN_SCHEDULE_FILES is empty')
        return paths

    sources_file = Path(os.environ.get('CFN_SCHEDULE_SOURCES') or (Path.home() / '.config/cfn-schedule/sources'))
    if not sources_file.exists():
        raise RowError(f'no schedule sources configured (set CFN_SCHEDULE_FILES or create {sources_file})')
    paths = []
    for line in sources_file.read_text(encoding='utf-8').splitlines():
        s = line.strip()
        if not s or s.startswith('#'):
            continue
        paths.append(Path(s).expanduser())
    if not paths:
        raise RowError(f'{sources_file}: zero source files listed')
    return paths


def _read_mailbox_host_tag() -> str | None:
    env_path = Path(os.environ.get('CFN_SCHEDULE_MAILBOX_ENV') or (Path.home() / '.config/cfn-mailbox/env'))
    if not env_path.is_file():
        return None
    try:
        for line in env_path.read_text(encoding='utf-8', errors='replace').splitlines():
            s = line.strip()
            if s.startswith('MAILBOX_HOST_TAG='):
                val = s.split('=', 1)[1].strip().strip('"\'')
                if val:
                    return val
    except OSError:
        return None
    return None


def resolve_local_host(hosts: dict[str, HostDef]) -> str:
    """Resolve local host name: CFN_SCHEDULE_HOST -> @host matching MAILBOX_HOST_TAG -> hostname -s."""
    env_host = os.environ.get('CFN_SCHEDULE_HOST', '').strip()
    if env_host:
        return env_host
    tag = _read_mailbox_host_tag()
    if tag:
        for h in hosts.values():
            if h.tag == tag:
                return h.name
    return socket.gethostname().split('.')[0]


def load_files(paths: list[Path], now_epoch: int | None = None) -> ScheduleData:
    """Load and validate one or more #cfn-schedule v1 row files."""
    sources: list[tuple[str, str]] = []
    seen_sources: dict[str, str] = {}
    all_hosts: dict[str, HostDef] = {}
    seen_names: dict[str, str] = {}
    all_rows: list[Row] = []

    for path in paths:
        if not path.is_file():
            raise RowError(f'{path}: file not found')
        try:
            text = path.read_text(encoding='utf-8')
        except OSError as exc:
            raise RowError(f'{path}: cannot read file: {exc}') from exc

        source_id: str | None = None
        file_hosts: dict[str, HostDef] = {}
        file_vars: dict[tuple[str, str], str] = {}
        file_rows = 0

        for lineno, raw_line in enumerate(text.splitlines(), 1):
            stripped = raw_line.strip()
            if not stripped:
                continue
            where = f'{path}:{lineno}'

            if source_id is None:
                if raw_line.startswith('#cfn-schedule'):
                    m = HEADER_RE.match(raw_line)
                    if not m:
                        raise RowError(f'{where}: invalid header (want "#cfn-schedule v1 source=<id>")')
                    source_id = m.group(1)
                    if source_id in seen_sources:
                        raise RowError(f'{where}: duplicate source {source_id!r} (already in {seen_sources[source_id]})')
                    seen_sources[source_id] = str(path)
                    sources.append((source_id, str(path)))
                    continue
                if raw_line.startswith('#'):
                    continue
                raise RowError(f'{where}: missing "#cfn-schedule v1 source=<id>" header before content')

            if raw_line.startswith('#'):
                continue

            if raw_line.startswith('@host'):
                hdef = _parse_host_directive(stripped, where)
                if hdef.name in all_hosts:
                    prev = all_hosts[hdef.name]
                    if prev.tag != hdef.tag or prev.ssh != hdef.ssh:
                        raise RowError(f'{where}: conflicting @host definition for {hdef.name!r}')
                all_hosts[hdef.name] = hdef
                file_hosts[hdef.name] = hdef
                continue

            if raw_line.startswith('@var'):
                hname, vname, vval = _parse_var_directive(stripped, where, file_hosts)
                file_vars[(hname, vname)] = vval
                continue

            if raw_line.startswith('@'):
                raise RowError(f'{where}: unknown directive {stripped.split()[0]!r}')

            fields = raw_line.split('\t')
            if len(fields) != 9:
                raise RowError(f'{where}: want 9 tab-separated columns, got {len(fields)}')

            name, host, kind, when, raw_cmd, owner, window_spec, report, raw_opts = fields
            rwhere = f'{path}:{lineno} ({name or "?"})'

            if not NAME_RE.fullmatch(name):
                raise RowError(f'{rwhere}: invalid row name {name!r}')
            if name in seen_names:
                raise RowError(f'{rwhere}: duplicate row name (already defined at {seen_names[name]})')
            seen_names[name] = f'{path}:{lineno}'

            if host not in file_hosts and host not in all_hosts:
                raise RowError(f'{rwhere}: undeclared host {host!r}')
            if kind not in KINDS:
                raise RowError(f'{rwhere}: unknown kind {kind!r} (expected one of {KINDS})')

            if kind == 'cron':
                try:
                    parse_cron(when)
                except WhenError as exc:
                    raise RowError(f'{rwhere}: {exc}') from exc
            elif kind == 'timer':
                try:
                    parse_timer_when(when)
                except WhenError as exc:
                    raise RowError(f'{rwhere}: {exc}') from exc
            else:
                if when != '-':
                    raise RowError(f'{rwhere}: kind={kind} requires when="-", got {when!r}')

            if not raw_cmd.strip():
                raise RowError(f'{rwhere}: command cannot be empty')
            if not OWNER_RE.fullmatch(owner):
                raise RowError(f'{rwhere}: invalid owner address {owner!r}')

            report_kind, report_raw_arg = _parse_report(report, kind, rwhere)
            opts = _parse_opts(raw_opts, report_kind, kind, name, rwhere)

            if window_spec == '-':
                if not opts['paused'] and report_kind not in ('exempt', 'none'):
                    raise RowError(f'{rwhere}: window="-" is allowed only for exempt, none, or paused rows')
                window_seconds = None
            else:
                try:
                    window_seconds = compute_window_seconds(kind, when, window_spec, now_epoch=now_epoch)
                except WhenError as exc:
                    raise RowError(f'{rwhere}: {exc}') from exc

            interval_seconds: int | None = None
            if kind in ('cron', 'timer'):
                try:
                    interval_seconds = compute_interval_seconds(kind, when, now_epoch=now_epoch)
                except WhenError:
                    interval_seconds = None

            # Expand variables using local home when host matches, or home_for_host.
            h_home = home_for_host(host, local_host=resolve_local_host(all_hosts))
            expanded_cmd = expand_vars(raw_cmd, host, file_vars, h_home)
            expanded_key = expand_vars(opts['key'], host, file_vars, h_home) if opts['key'] else ''
            if expanded_key and expanded_key not in expanded_cmd:
                raise RowError(f'{rwhere}: key {opts["key"]!r} is not part of the expanded command')

            expanded_report_arg = report_raw_arg
            if report_kind in ('stamp', 'file') and report_raw_arg:
                expanded_report_arg = expand_path_value(
                    expand_vars(report_raw_arg, host, file_vars, h_home),
                    h_home,
                )

            conflict_keys: set[str] = set()
            if kind == 'cron':
                conflict_keys = extract_conflict_keys(expanded_cmd, explicit_key=expanded_key)
                if not conflict_keys:
                    raise RowError(
                        f'{rwhere}: cron row has no conflict key (needs a script path, tools/m2 verb, or key= opt)'
                    )

            all_rows.append(
                Row(
                    name=name,
                    source=source_id,
                    file=str(path),
                    line=lineno,
                    host=host,
                    kind=kind,
                    when=when,
                    raw_command=raw_cmd,
                    command=expanded_cmd,
                    owner=owner,
                    window=window_spec,
                    window_seconds=window_seconds,
                    interval_seconds=interval_seconds,
                    report=report,
                    report_kind=report_kind,
                    report_arg=expanded_report_arg,
                    raw_opts=raw_opts,
                    managed=opts['managed'],
                    paused=opts['paused'],
                    pause_reason=opts['pause_reason'],
                    key=expanded_key,
                    unit=opts['unit'],
                    wrap=opts['wrap'],
                    extra_opts=opts['extra'],
                    conflict_keys=conflict_keys,
                )
            )
            file_rows += 1

        if source_id is None:
            raise RowError(f'{path}:1: missing "#cfn-schedule v1 source=<id>" header')
        if file_rows == 0:
            raise RowError(f'{path}: zero rows read')

    return ScheduleData(sources=sources, hosts=all_hosts, rows=all_rows)
