"""Ledger storage: paths, schema, clock, id normalisation, events.

One SQLite file per project per host (WAL). Every write goes through write_tx()
(BEGIN IMMEDIATE + busy_timeout) so concurrent writers serialise instead of losing rows.
"""
import hashlib
import itertools
import json
import os
import re
import shlex
import sqlite3
import subprocess
import time
from contextlib import contextmanager
from datetime import datetime, timezone

import schema
from views import schema_sql

STAGES = ("planned", "ready", "assigned", "building", "review", "passed", "landing",
          "landed", "rework", "blocked", "parked", "dropped")
TERMINAL = ("landed", "dropped")
BUSY_TIMEOUT_MS = 30000
# Ids, aliases and owners end up in command lines and mail; keep them inert.
NAME_RE = re.compile(r"[A-Za-z0-9._:/-]+")



class LedgerError(Exception):
    """Ledger missing or unreadable (exit 2)."""


class Refused(Exception):
    """A write the rules refuse (exit 1). Message carries missing=/unexpected= detail."""


# ------------------------------------------------------------------ clock
def now_epoch():
    """CFN_TASKS_NOW (epoch seconds) pins the ledger clock for replays and tests."""
    pinned = os.environ.get("CFN_TASKS_NOW")
    return int(pinned) if pinned else int(time.time())


def iso(epoch):
    return datetime.fromtimestamp(int(epoch), tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_time(value):
    """Epoch seconds (int or digit string) or ISO-8601 -> epoch int."""
    if value is None or value == "":
        return None
    if isinstance(value, (int, float)) or str(value).isdigit():
        return int(value)
    text = str(value).replace("Z", "+00:00")
    dt = datetime.fromisoformat(text)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return int(dt.timestamp())


# ------------------------------------------------------------------ paths
def git(repo, *args, check=True):
    # errors="replace": git output (paths, messages, stderr) is not guaranteed utf-8.
    proc = subprocess.run(["git", "-C", repo, *args], capture_output=True, text=True, encoding="utf-8",
                          errors="replace")
    if check and proc.returncode != 0:
        raise RuntimeError(f"git {' '.join(args)}: {proc.stderr.strip()}")
    return proc


def repo_dir():
    explicit = os.environ.get("CFN_TASKS_REPO")
    if explicit:
        return explicit
    proc = git(os.getcwd(), "rev-parse", "--show-toplevel", check=False)
    return proc.stdout.strip() if proc.returncode == 0 else os.getcwd()


def project_slug(repo):
    """Slug from git-common-dir so every worktree of a repo shares one ledger."""
    proc = git(repo, "rev-parse", "--path-format=absolute", "--git-common-dir", check=False)
    common = proc.stdout.strip() if proc.returncode == 0 else os.path.abspath(repo)
    base = os.path.basename(os.path.dirname(common)) if common.endswith(".git") else os.path.basename(common)
    return f"{base or 'project'}-{hashlib.sha1(common.encode()).hexdigest()[:8]}"


def main_root(repo):
    """The main worktree's root (from git-common-dir), so every linked worktree agrees."""
    proc = git(repo, "rev-parse", "--path-format=absolute", "--git-common-dir", check=False)
    if proc.returncode != 0:
        return os.path.abspath(repo)
    common = proc.stdout.strip()
    return os.path.dirname(common) if os.path.basename(common) == ".git" else common


def resolve_ledger(repo, policy, policy_file):
    """The one ledger path resolver: CFN_TASKS_DB > policy "ledger" key > XDG default.

    Returns (path, rule) so a "ledger not found" can say which rule chose the path.
    """
    explicit = os.environ.get("CFN_TASKS_DB")
    if explicit:
        return os.path.expanduser(explicit), "CFN_TASKS_DB"
    configured = policy.get("ledger")
    if configured:
        path = os.path.expanduser(str(configured))
        if not os.path.isabs(path):
            path = os.path.join(main_root(repo), path)
        return path, f"policy {policy_file} \"ledger\" key"
    state = os.environ.get("XDG_STATE_HOME") or os.path.join(os.path.expanduser("~"), ".local", "state")
    return (os.path.join(state, "cfn-tasks", project_slug(repo), "ledger.db"),
            "XDG default (no CFN_TASKS_DB, no policy \"ledger\" key)")


# ------------------------------------------------------------------ connection
UPGRADE_HINT = "run any write command (e.g. cfn-tasks note <id> <text>) to upgrade it"


def connect(path, create, rule="caller", upgrade=None):
    """Open the ledger. create=False refuses a missing file (readers never create).

    upgrade (default: create) migrates an older schema. Read-only commands pass upgrade=False
    and refuse an older ledger with exit 2 instead of writing to it; status/query read it as is.
    """
    upgrade = create if upgrade is None else upgrade
    if not create and not os.path.exists(path):
        raise LedgerError(f"ledger not found: {path} (chosen by {rule})")
    if create:
        os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    try:
        conn = sqlite3.connect(path, timeout=BUSY_TIMEOUT_MS / 1000, isolation_level=None)
        conn.row_factory = sqlite3.Row
        conn.execute(f"PRAGMA busy_timeout={BUSY_TIMEOUT_MS}")
        conn.execute("PRAGMA journal_mode=WAL")
        if create:
            conn.executescript(schema.TABLES)
        else:
            conn.execute("SELECT count(*) FROM tasks").fetchone()
        if upgrade:
            schema.migrate(conn)
        elif schema.version(conn) < schema.SCHEMA_VERSION:
            raise LedgerError(f"ledger schema v{schema.version(conn)} is older than v{schema.SCHEMA_VERSION}: "
                              f"{path}: {UPGRADE_HINT}")
        if create:
            conn.executescript(schema_sql())
    except sqlite3.DatabaseError as exc:
        raise LedgerError(f"ledger unreadable: {path}: {exc}") from exc
    return conn


_savepoints = itertools.count(1)


@contextmanager
def write_tx(conn):
    """BEGIN IMMEDIATE, or a SAVEPOINT inside an open transaction so callers compose all-or-nothing."""
    if conn.in_transaction:
        name = f"sp{next(_savepoints)}"
        conn.execute(f"SAVEPOINT {name}")
        try:
            yield conn
        except BaseException:
            conn.execute(f"ROLLBACK TO {name}")
            conn.execute(f"RELEASE {name}")
            raise
        conn.execute(f"RELEASE {name}")
        return
    conn.execute("BEGIN IMMEDIATE")
    try:
        yield conn
    except BaseException:
        conn.execute("ROLLBACK")
        raise
    conn.execute("COMMIT")


# ------------------------------------------------------------------ ids
_PREFIXES = ("fleet/", "land/")


def normalise(raw):
    """Case-fold and strip fleet/ and land/ prefixes: B5-s1, fleet/B5-S1, b5-s1 -> b5-s1."""
    value = str(raw).strip().lower()
    stripped = True
    while stripped:
        stripped = False
        for prefix in _PREFIXES:
            if value.startswith(prefix):
                value, stripped = value[len(prefix):], True
    return value


def validate_name(kind, value):
    """Refuse ids/aliases/owners outside [A-Za-z0-9._:/-]+ or starting with '-'."""
    text = "" if value is None else str(value)
    if not NAME_RE.fullmatch(text) or text.startswith("-"):
        raise Refused(f"invalid {kind} unexpected=[{text!r}] allowed=[A-Za-z0-9._:/- , no leading '-']")
    return text


def resolve(conn, raw):
    """Task id for an id or alias, or None."""
    row = conn.execute("SELECT task_id FROM aliases WHERE alias=?", (normalise(raw),)).fetchone()
    return row["task_id"] if row else None


def bind_alias(conn, alias, task_id):
    """Map alias -> task_id; an alias already bound to another task is refused."""
    key = normalise(alias)
    row = conn.execute("SELECT task_id FROM aliases WHERE alias=?", (key,)).fetchone()
    if row and row["task_id"] != task_id:
        raise Refused(f"alias refused: {alias} -> {task_id} unexpected=[{key} already maps to {row['task_id']}]")
    if not row:
        conn.execute("INSERT INTO aliases(alias, task_id) VALUES(?, ?)", (key, task_id))
        return True
    return False


def get_task(conn, raw):
    task_id = resolve(conn, raw)
    row = conn.execute("SELECT * FROM tasks WHERE id=?", (task_id,)).fetchone() if task_id else None
    if row is None:
        raise Refused(f"unknown task missing=[{raw}]")
    return row


WHOAMI_TIMEOUT_S = 5
_actor = {}


def set_actor(name):
    """--actor for this process; validated like an owner."""
    _actor["value"] = validate_name("actor", name)


def _whoami():
    """The mailbox session name (`mailbox.sh whoami` session= line), or None.

    CFN_TASKS_WHOAMI_CMD overrides the command; set it empty to skip the lookup.
    """
    cmd = os.environ.get("CFN_TASKS_WHOAMI_CMD")
    if cmd is None:
        script = os.path.expanduser("~/.claude/skills/cfn-mailbox/mailbox.sh")
        argv = [script, "whoami"] if os.path.exists(script) else []
    else:
        argv = shlex.split(cmd)
    if not argv:
        return None
    try:
        proc = subprocess.run(argv, capture_output=True, text=True, encoding="utf-8", errors="replace",
                              timeout=WHOAMI_TIMEOUT_S)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if proc.returncode != 0:
        return None
    for line in proc.stdout.splitlines():
        value = line[len("session="):].strip() if line.startswith("session=") else ""
        if value and NAME_RE.fullmatch(value) and not value.startswith("-"):
            return value
    return None


@contextmanager
def acting(name):
    """Run writes under another actor (e.g. discover:<source>), then restore the process actor."""
    had, old = "value" in _actor, _actor.get("value")
    _actor["value"] = validate_name("actor", name)
    try:
        yield
    finally:
        if had:
            _actor["value"] = old
        else:
            _actor.pop("value", None)


def actor():
    """--actor > CFN_TASKS_ACTOR > mailbox whoami session > "cli" (resolved once per process)."""
    if "value" not in _actor:
        _actor["value"] = os.environ.get("CFN_TASKS_ACTOR") or _whoami() or "cli"
    return _actor["value"]


def add_event(conn, task_id, at, *, from_stage=None, to_stage=None, field=None, old=None, new=None,
              evidence=None, note=None, who=None):
    conn.execute(
        "INSERT INTO events(task_id, at, actor, from_stage, to_stage, field, old, new, evidence, note)"
        " VALUES(?,?,?,?,?,?,?,?,?,?)",
        (task_id, iso(at), who or actor(), from_stage, to_stage, field,
         None if old is None else str(old), None if new is None else str(new),
         json.dumps(evidence, sort_keys=True) if evidence else None, note))


def task_dict(row):
    data = dict(row)
    data["deps"] = json.loads(data["deps"] or "[]")
    data["refs"] = json.loads(data["refs"] or "{}")
    data["blocked_by"] = json.loads(data.get("blocked_by") or "[]")
    data["attrs"] = json.loads(data.get("attrs") or "{}")
    data["group"] = data.pop("grp", None)
    return data
