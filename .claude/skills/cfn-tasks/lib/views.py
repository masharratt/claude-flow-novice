"""Read-only status views, created with the schema and run by `cfn-tasks query`.

One definition per view: ledger.SCHEMA creates them, queries.py runs the same SELECT
text, so a ledger last written by an older version still answers every view.
Times inside views use SQLite's wall clock ('now'), not CFN_TASKS_NOW.
"""

_NOW = "CAST(strftime('%s','now') AS INTEGER)"
_OPEN = "t.stage NOT IN ('landed','dropped')"

VIEWS = {
    "v_open": f"""
SELECT t.id, t.title, t.stage, t.owner, t.deadline_at,
       CASE WHEN t.deadline_at IS NULL THEN NULL
            ELSE MAX(0, ({_NOW} - CAST(strftime('%s', t.deadline_at) AS INTEGER)) / 60) END AS overdue_minutes,
       CASE WHEN t.stage = 'blocked' THEN t.blocked_by ELSE t.owner END AS waiting_on,
       (SELECT e.evidence FROM events e WHERE e.task_id = t.id AND e.evidence IS NOT NULL
        ORDER BY e.seq DESC LIMIT 1) AS last_evidence
FROM tasks t WHERE {_OPEN} ORDER BY t.id""",
    "v_overdue": """
SELECT * FROM (SELECT t.id, t.title, t.stage, t.owner, t.deadline_at,
       ((CAST(strftime('%s','now') AS INTEGER) - CAST(strftime('%s', t.deadline_at) AS INTEGER)) / 60) AS overdue_minutes,
       CASE WHEN t.stage = 'blocked' THEN t.blocked_by ELSE t.owner END AS waiting_on
FROM tasks t WHERE t.stage NOT IN ('landed','dropped') AND t.deadline_at IS NOT NULL)
WHERE overdue_minutes > 0 ORDER BY overdue_minutes DESC""",
    "v_by_owner": f"""
SELECT coalesce(t.owner, '-') AS owner, t.stage, count(*) AS tasks
FROM tasks t WHERE {_OPEN} GROUP BY coalesce(t.owner, '-'), t.stage ORDER BY 1, 2""",
    "v_waiting_on": """
SELECT t.id, j.value AS blocked_by, coalesce(d.stage, c.state, 'unknown') AS blocker_stage, t.reason, t.until_at
FROM tasks t, json_each(t.blocked_by) j LEFT JOIN tasks d ON d.id = j.value
     LEFT JOIN conditions c ON 'cond:' || c.name = j.value
WHERE t.stage = 'blocked' ORDER BY t.id, j.value""",
    "v_recent": """
SELECT e.seq, e.task_id, e.at, e.actor, e.field, e.from_stage, e.to_stage, e.old, e.new, e.note
FROM events e WHERE e.at >= strftime('%Y-%m-%dT%H:%M:%SZ', 'now', '-1 day') ORDER BY e.seq""",
}


def schema_sql():
    return "\n".join(f"CREATE VIEW IF NOT EXISTS {name} AS {body.strip()};" for name, body in VIEWS.items())
