---
name: cfn-tasks
version: 0.2.0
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
- Policy file, first wins: `CFN_TASKS_POLICY` > `git config cfn-tasks.policy` > `<main worktree root>/.cfn-tasks/policy.json` (from the git common dir, so linked worktrees agree); merged over `templates/policy.json`. A policy may be just `{"extends": "<path>"}` (`~` expanded, relative = from that file): the target loads first, this file's keys overlay it. `where` prints the file, the rule and the extends chain.
- Actor (`events.actor`, `ref_history.actor`): `--actor` on any write verb (or before the verb) > `CFN_TASKS_ACTOR` > the `session=` line of `mailbox.sh whoami` (`CFN_TASKS_WHOAMI_CMD` overrides; empty skips) > `cli`.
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
"$CT" export --json ; "$CT" export --format gantt   # gantt: {id,title,group,stage,owner,plan_start,plan_end,estimate,deps,notes,attrs,overdue_min} by group/plan_start
"$CT" add B5-S2 --title "..." --group art --plan-start 2026-12-08 --plan-end 2026-12-10 --estimate 240 --notes "..." --attrs '{"tile":"t3"}' --ref batch=B5
"$CT" set B5-S2 estimate=300 attrs.tile=t4 --ref lane=lane-2   # planning fields + refs, event per changed field
"$CT" evidence B5-S2 build=green log=ci-123   # evidence-only event, never moves or closes
"$CT" cond add assets --probe assets-probe ; "$CT" cond set manual-ok met ; "$CT" cond list
"$CT" block B5-S2 --by cond:assets,B5-S1 --reason "..." --until <t>   # on a blocked task: replaces blocked_by in place
"$CT" park B5-S2 --reason "..." --until <t>   # blocked and parked both need --reason and --until
"$CT" import --json rows.json --history   # landed/dropped rows, one fetch + one batched land check, verified=0|1
"$CT" held list ; "$CT" held bind <held-id> <task> ; "$CT" held create <held-id> ; "$CT" held drop <held-id> --reason "..."
"$CT" list --batch B5 ; "$CT" list --group art
"$CT" owner rename old-master mdtwii-master   # bulk owner/fallback rename across open tasks, event per field
"$CT" reconcile [--act] [--json] [--quiet]   # dry by default; --quiet = one line per breach + summary
```

## Import evidence time
Each seeded record needs `stage_since` (ISO or epoch) or `stage_since_from: {"file": "<path>"}` (that file's mtime at import time; relative paths resolve from the JSON file's directory; a missing file refuses the record). A record with neither is refused unless `--since-now` is passed, which seeds it at now and prints a `WARN` line: seeding at now hid every breach in the MDTWII dry trial.

## Import modes
- Upsert (no flag): updates only what a record carries: title, aliases, deps, refs, planning fields, owner, stage, blocked_by (event per changed field). A blocked task keeps its stage and blockers unless the record sets them. Unknown ids are held (reason `unknown id`).
- Collisions: rows whose id/aliases normalise to one key within the import, or that hit two existing tasks, are held with reason `collision`. Every import prints `missing=[held] unexpected=[refused] collisions=[...]` and exits 1 on any refusal or collision. Two rows resolving to the same existing task are a collision too. A refused upsert row writes nothing (one transaction per row). Held rows sharing a raw id keep separate payloads (`<id>:dup<n>`); `held create` follows the import evidence-time rule (`--since-now` to use now).
- `--history`: terminal rows only (others refused). Created with evidence `{evidence_source, verified}`; verified=1 only when the one batched land check finds the sha on main. A row stored landed with verified=0 never satisfies a blocker or a dep (no auto-unblock, no dep-landed breach). Rows without a sha are stored verified=0, never refused; a failed fetch stores all verified=0 with a WARN.
- Records may carry `group plan_start plan_end estimate notes attrs blocked_by`.

## Asking the ledger
Read-only: `status` and `query` open the ledger with SQLite `mode=ro` and `PRAGMA query_only`. Built-in views (also created in the schema, so `sqlite3 -readonly` works too): `v_open` (id, title, stage, owner, deadline, overdue_minutes, waiting_on, last_evidence), `v_overdue`, `v_by_owner`, `v_waiting_on` (blocked task, blocker id, blocker stage: task stage or condition state), `v_recent` (events in the last 24 h, with actor). Views use the wall clock; `status` uses the ledger clock. Saved queries live in policy `"queries": {"name": "SELECT ..."}`; anything but one SELECT/WITH statement is refused.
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
- SLA, owner_role, fallback_role and probe per stage come from policy. The template lists every stage; only `passed` onward carry defaults, the rest are null (no deadline). `review` also takes `sla_start` (deadline on entry) and `sla_verdict` (deadline from an `evidence <id> review_started=...` event). blocked/parked use `--until` as the deadline.
- `probe_overrides`: `[{"match": {"group"|"kind": v}, "stage": s, "probe": p}]`, first match wins, for the reconciler and for `move landed`. Built-in probe names still cannot be redefined.
- Planning fields: group, plan_start, plan_end, estimate (minutes), notes, attrs (JSON object; `attrs.<k>=v` sets one key).
- Refs: `--ref k=v` on add/move/set; `tasks.refs` is the latest value per key, `ref_history` keeps every value (a task can have many lanes over time). `refs.batch` groups tasks (`list --batch`); probes receive whole task rows (refs, group, attrs).
- Conditions: `blocked_by` entries may be `cond:<name>` (must exist). Reconcile probes every condition once per tick (input `[{id: "cond:<name>", name, kind: "condition"}]`, output `{"cond:<name>": {"met": true}}`); a condition without a probe is set by hand. A blocked task whose blockers are all met conditions or landed tasks is moved back to the stage it was blocked from (`UNBLOCK` line, event evidence `unblocked_by`).
- Tables: tasks, events (append-only, triggers enforce), alerts (dedupe + ladder), aliases, held_imports (state held|bound|created|dropped, reason), ref_history, conditions. Schema version in `PRAGMA user_version` (2). Write commands (and `reconcile --act`) migrate an older ledger on open, idempotently and safely from two writers at once; read-only commands (list, show, export, held/cond list, dry reconcile) never migrate and exit 2 with "run any write command ... to upgrade"; status/query read an older ledger as is.
- refs.sha must be 7-40 hex; it is checked before any git command sees it.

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
Watch tasks, L2 reassignment, action executor, handoff, digest, Gantt rendering (only `export --format gantt` rows), tmux/activity probes, rework detection.

## Tests
`tests/test-cfn-tasks.sh` (AC1-AC10, batch B1: G1-G13, block/park, Gantt).
