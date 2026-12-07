"""Ledger storage: paths, schema, clock, id normalisation, events.

One SQLite file per project per host (WAL). Every write goes through write_tx()
(BEGIN IMMEDIATE + busy_timeout) so concurrent writers serialise instead of losing rows.
"""
import hashlib
import json
import os
import re
import sqlite3
import subprocess
import time
from contextlib import contextmanager
from datetime import datetime, timezone

from views import schema_sql

STAGES = ("planned", "ready", "assigned", "building", "review", "passed", "landing",
          "landed", "rework", "blocked", "parked", "dropped")
TERMINAL = ("landed", "dropped")
BUSY_TIMEOUT_MS = 30000
# Ids, aliases and owners end up in command lines and mail; keep them inert.
NAME_RE = re.compile(r"[A-Za-z0-9._:/-]+")

SCHEMA = """
CREATE TABLE IF NOT EXISTS tasks(
  id TEXT PRIMARY KEY, project TEXT, title TEXT, kind TEXT NOT NULL DEFAULT 'task',
  stage TEXT NOT NULL, owner TEXT, fallback TEXT, stage_since TEXT NOT NULL,
  deadline_at TEXT, next_check_at TEXT, reason TEXT, until_at TEXT,
  deps TEXT NOT NULL DEFAULT '[]', refs TEXT NOT NULL DEFAULT '{}',
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS events(
  seq INTEGER PRIMARY KEY AUTOINCREMENT, task_id TEXT NOT NULL, at TEXT NOT NULL, actor TEXT,
  from_stage TEXT, to_stage TEXT, field TEXT, old TEXT, new TEXT, evidence TEXT, note TEXT);
CREATE TABLE IF NOT EXISTS alerts(
  task_id TEXT NOT NULL, stage TEXT NOT NULL, level INTEGER NOT NULL, key TEXT NOT NULL,
  first_at TEXT NOT NULL, last_at TEXT NOT NULL, count INTEGER NOT NULL DEFAULT 1,
  delivered_to TEXT NOT NULL DEFAULT '[]', PRIMARY KEY(task_id, stage, key));
CREATE TABLE IF NOT EXISTS aliases(alias TEXT PRIMARY KEY, task_id TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS held_imports(
  import_id TEXT PRIMARY KEY, source TEXT, first_at TEXT NOT NULL, last_at TEXT NOT NULL,
  payload TEXT NOT NULL);
CREATE TRIGGER IF NOT EXISTS events_append_only_u BEFORE UPDATE ON events
  BEGIN SELECT RAISE(ABORT, 'events are append-only'); END;
CREATE TRIGGER IF NOT EXISTS events_append_only_d BEFORE DELETE ON events
  BEGIN SELECT RAISE(ABORT, 'events are append-only'); END;
"""

SCHEMA += schema_sql()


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
def connect(path, create, rule="caller"):
    """Open the ledger. create=False refuses a missing file (readers never create)."""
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
            conn.executescript(SCHEMA)
        else:
            conn.execute("SELECT count(*) FROM tasks").fetchone()
    except sqlite3.DatabaseError as exc:
        raise LedgerError(f"ledger unreadable: {path}: {exc}") from exc
    return conn


@contextmanager
def write_tx(conn):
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


def actor():
    return os.environ.get("CFN_TASKS_ACTOR") or os.environ.get("MAILBOX_SESSION") or os.environ.get("USER") or "cli"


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
    return data
