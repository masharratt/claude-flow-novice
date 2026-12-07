---
name: cfn-tasks
version: 0.1.0
tags: [fleet, tasks, ledger, reconciler]
status: draft
author: CFN Team
description: One task ledger and one reconciler for fleets. Tasks close on proof (sha on main, patch-equivalent), never on a message. A dry-by-default reconciler compares the ledger with probe evidence, auto-moves on proof and walks a deduped escalation ladder with grouped mail. Phase A.
dependencies: [python3, git]
created: 2026-12-07
updated: 2026-12-07
complexity: Medium
keywords: [task, ledger, landed, reconcile, sla, escalation, fleet]
triggers: [dropped-task, passed-not-landed, task-ledger]
---

# Skill: cfn-tasks

## Purpose
One record per task, closed on proof. Spec: `docs/FEATURE_cfn-tasks.md` (Phase A, cut).

## Inputs
- Ledger path, one resolver for every command: `CFN_TASKS_DB` > policy `"ledger"` key (`~` expanded; relative = from the main worktree root) > `${XDG_STATE_HOME:-~/.local/state}/cfn-tasks/<slug>/ledger.db`, slug from `git rev-parse --git-common-dir`. "ledger not found" names the rule that chose the path; `"$CT" where` prints path and rule. Never on a network FS.
- `CFN_TASKS_POLICY`: policy file. Default `<main worktree root>/.cfn-tasks/policy.json` (from the git common dir, so linked worktrees agree), merged over `templates/policy.json`.
- `CFN_TASKS_REPO`: repo for git probes (default: cwd toplevel).
- `CFN_TASKS_MAIL_CMD`: mail command prefix; args `--kind ask -- <addr> <text>` are appended. Default `$HOME/.claude/skills/cfn-mailbox/mailbox.sh send`. Used only with `reconcile --act` and `mail.enabled: true`; otherwise mail is printed (`MAIL dry ...`).
- `CFN_TASKS_HEARTBEAT`: reconciler heartbeat file (default: next to the ledger, or `heartbeat_file` in policy).
- `CFN_TASKS_NOW`: pin the ledger clock (epoch seconds) for replays and tests. Git ref age always uses the wall clock.
- `CFN_TASKS_TEST_HOOK_PRE_AUTOLAND`: tests only; a command run between the probe snapshot and the auto-land write (race test).
- Ids, aliases and owners must match `[A-Za-z0-9._:/-]+` with no leading `-`.

## Usage
```bash
CT="$HOME/.claude/skills/cfn-tasks/cli/cfn-tasks"
"$CT" add B5-S1 --title "..." --stage passed --sha <sha> --alias fleet/b5-s1
"$CT" move B5-S1 landed            # refused unless the land probe passes now
"$CT" assign B5-S1 landing --deadline 2026-12-08T12:00:00Z
"$CT" note B5-S1 "queued behind nightly"   # never moves or closes
"$CT" snooze B5-S1 --minutes 120 --reason "..."   # max 2 per stage, 3rd refused + alert
"$CT" show B5-S1 ; "$CT" list --breach
"$CT" import --json rows.json --seed   # one-shot seeding; without --seed: upsert by alias, unknown ids held
"$CT" import --json rows.json --seed --since-now   # allow records with no evidence time (warned)
"$CT" export --json
"$CT" owner rename old-master mdtwii-master   # bulk owner/fallback rename across open tasks, event per field
"$CT" reconcile [--act] [--json] [--quiet]   # dry by default; --quiet = one line per breach + summary
```

## Import evidence time
Each seeded record needs `stage_since` (ISO or epoch) or `stage_since_from: {"file": "<path>"}` (that file's mtime at import time; relative paths resolve from the JSON file's directory; a missing file refuses the record). A record with neither is refused unless `--since-now` is passed, which seeds it at now and prints a `WARN` line: seeding at now hid every breach in the MDTWII dry trial.

## Asking the ledger
Read-only: `status` and `query` open the ledger with SQLite `mode=ro` and `PRAGMA query_only`. Built-in views (also created in the schema, so `sqlite3 -readonly` works too): `v_open` (id, title, stage, owner, deadline, overdue_minutes, waiting_on, last_evidence), `v_overdue`, `v_by_owner`, `v_waiting_on` (blocked task, blocker id, blocker stage), `v_recent` (events in the last 24 h). Views use the wall clock; `status` uses the ledger clock. Saved queries live in policy `"queries": {"name": "SELECT ..."}`; anything but one SELECT/WITH statement is refused.
```bash
"$CT" status                                  # counts per stage + overdue list
"$CT" status --owner mdtwii-master            # ... plus my open tasks
"$CT" status --stage blocked --json           # one stage, machine-readable
"$CT" query v_overdue --tsv                   # what is late, by how many minutes
"$CT" query v_waiting_on                      # what each blocked task waits on
"$CT" query my-saved-query --json             # a team's saved SELECT from policy.json
```

## Model
- Stages: planned ready assigned building review passed landing landed rework blocked parked dropped. Terminal: landed, dropped.
- Ids normalised (case, `fleet/` and `land/` prefixes); an alias bound to a second task is refused.
- SLA, owner_role, fallback_role and probe per stage come from policy; Phase A sets SLAs from `passed` onward only.
- Tables: tasks, events (append-only, triggers enforce), alerts (dedupe + ladder), aliases, held_imports.

## Reconcile
1. Runs each open task's stage probe. Probe failure (non-zero, bad JSON, failed fetch, stale ref) is an alert on `probe:<name>`; the task is skipped. `probe_skip_breach_ticks` (3) skips in a row become a breach on the task.
2. `passed|landing` + land probe passes -> auto move to landed, event carries the evidence (method ancestor|cherry|patch-id, ref, ref age).
3. Breaches: deadline/next_check passed, no owner on an SLA stage, blocked without until/blocked_by, blocked on a landed dep, snooze cap hit.
4. Ladder, deduped per task+stage+kind|owner|deadline: L1 mail owner once; L2 mail fallback after `ladder.l2_after_minutes`. Mail is grouped: one per recipient per tick, only when it has an undelivered breach.
- Mail and dry mail blocks list one group per recipient with the move/snooze hint once per group. With `--act` and mail off, a dry group is printed once and again only when its set changes.
- `--quiet`: only `BREACH <id> stage= owner= age=<h> over_sla=<h> kind= <blocker>` lines plus the summary. Blocker: `blocked_by=[ids]` for blocked tasks, else `waiting_on=<owner role>`; `reason=...` when set.
- Output: `BREACH ... missing=[...] unexpected=[]` lines, `MOVE`, `PROBE-FAIL`, `MAIL` lines, then `tasks=N open=N breaches=N acted=N probe_failures=N`.
- One reconcile at a time (flock on `<ledger>.reconcile.lock`); a second prints `reconcile already running` and exits 0.
- Exit: 0 clean, 1 breaches or probe failures, 2 zero tasks / ledger unreadable / bad policy. Heartbeat written every run.

## Probes
Command protocol: stdin JSON task list, stdout `{task_id: {facts}}`; only `"landed": true` (a JSON bool) counts. Map a name to a command under `probes` in policy; built-in names (`git-landed`) cannot be overridden. Land probe ref age: 0 after a successful fetch (`fetch: true`; a failed fetch is a probe failure), otherwise from the ref's own reflog. Built-in: `git-landed` (`"$CT" probe git-landed < tasks.json`).

## Not in Phase A
Watch tasks, L2 reassignment, action executor, handoff, digest, Gantt view, tmux/activity probes, rework detection.

## Tests
`tests/test-cfn-tasks.sh` (AC1-AC10).
