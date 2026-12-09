"""Ledger schema and its versioned, idempotent migrations (PRAGMA user_version).

TABLES is the current shape for a new ledger. A ledger written by an older version is
brought up by migrate(): new tables, ADD COLUMN for every missing column, then the views
are rebuilt (they are derived, never data). Every step checks before it changes, so two
writers racing on an old ledger serialise on BEGIN IMMEDIATE and the second is a no-op.
"""
from views import VIEWS

SCHEMA_VERSION = 3

# Tables new since v0 (v1: ref_history, conditions; v3: on_ready_runs), created by migrate() for old ledgers too.
NEW_TABLES = """
CREATE TABLE IF NOT EXISTS ref_history(
  task_id TEXT NOT NULL, key TEXT NOT NULL, value TEXT, at TEXT NOT NULL, actor TEXT);
CREATE INDEX IF NOT EXISTS ref_history_task ON ref_history(task_id, key);
CREATE TABLE IF NOT EXISTS conditions(
  name TEXT PRIMARY KEY, probe TEXT, state TEXT NOT NULL DEFAULT 'unknown', checked_at TEXT);
CREATE TABLE IF NOT EXISTS on_ready_runs(
  seq INTEGER PRIMARY KEY, task_id TEXT NOT NULL, state TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0,
  failures INTEGER NOT NULL DEFAULT 0, first_at TEXT NOT NULL, last_at TEXT NOT NULL, next_at TEXT,
  exit INTEGER, note TEXT);
"""

TABLES = """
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
""" + NEW_TABLES

# (table, column, declaration) added after v0. "grp": "group" is an SQL keyword; task_dict maps it.
ADDED_COLUMNS = (
    ("tasks", "grp", "TEXT"),
    ("tasks", "plan_start", "TEXT"),
    ("tasks", "plan_end", "TEXT"),
    ("tasks", "estimate", "INTEGER"),
    ("tasks", "notes", "TEXT"),
    ("tasks", "attrs", "TEXT NOT NULL DEFAULT '{}'"),
    ("tasks", "blocked_by", "TEXT NOT NULL DEFAULT '[]'"),
    # v2: NULL = landed on proof; 0/1 = an --history row's land check (0 never satisfies a blocker)
    ("tasks", "land_verified", "INTEGER"),
    ("held_imports", "reason", "TEXT"),
    ("held_imports", "state", "TEXT NOT NULL DEFAULT 'held'"),
    ("held_imports", "resolution", "TEXT"),
)


def version(conn):
    return conn.execute("PRAGMA user_version").fetchone()[0]


def migrate(conn):
    """Bring the ledger to SCHEMA_VERSION. Idempotent; a current ledger costs one PRAGMA read."""
    if version(conn) >= SCHEMA_VERSION:
        return False
    conn.execute("BEGIN IMMEDIATE")
    try:
        start = version(conn)
        if start >= SCHEMA_VERSION:
            conn.execute("ROLLBACK")
            return False
        for stmt in filter(str.strip, NEW_TABLES.split(";")):
            conn.execute(stmt)
        for table, column, decl in ADDED_COLUMNS:
            have = {r[1] for r in conn.execute(f"PRAGMA table_info({table})")}
            if column not in have:
                conn.execute(f"ALTER TABLE {table} ADD COLUMN {column} {decl}")
        # v0 merged --blocked-by into deps; a blocked task's deps were its blockers.
        if start < 1:
            conn.execute("UPDATE tasks SET blocked_by=deps WHERE stage='blocked' AND blocked_by='[]'")
        for name, body in VIEWS.items():
            conn.execute(f"DROP VIEW IF EXISTS {name}")
            conn.execute(f"CREATE VIEW {name} AS {body.strip()}")
        conn.execute(f"PRAGMA user_version={SCHEMA_VERSION}")
    except BaseException:
        conn.execute("ROLLBACK")
        raise
    conn.execute("COMMIT")
    return True
