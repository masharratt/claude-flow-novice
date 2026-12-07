# FEATURE: cfn-tasks — one task ledger and one reconciler for fleets

Status: planned (2026-12-07). Owner: cfn-fixer. MDTWII rollout owner: mdtwii-master.
Evidence for why: ~/.cache/mdtwii-master/ops/REPORT-dropped-tasks-2026-12-07.md (12 PASSed items never landed,
2.5-3.7 days; every tracker closes an item on a message, none on the outcome; about ten watchers mail the busiest session).

## Problem
Task state is split across a plan (Gantt), a start log (lanes.tsv), an end log (landing-journal.tsv), mail threads,
prose handoffs and session context. Watchers infer trouble from proxies (pane idle, mail unanswered) and mail the master.
Each new miss adds a watcher. Nothing owns a task between "passed review" and "on main".

## Principles
1. One record per task. Every other store is an input (evidence) or an output (view), never a second copy of state.
2. Every open stage has an owner and a deadline. A task with no owner or no deadline is itself a breach.
3. Close on proof. Stage moves that claim an outcome (landed, running) need evidence a probe can re-check.
   Mail never moves a stage; a reply at most sets next_check.
4. One reconciler compares the ledger with reality on a timer and walks a fixed escalation ladder.
5. Mechanical steps are automated (dry-run first, per-action switch); judgment goes to a named role; the user gets a digest.
6. Session state is never only in context: handoffs are generated from the ledger.
7. A switched-on feature is a task of kind "watch" with a heartbeat probe; silence is a missed deadline.

## Review changes (2026-12-07, advisor opus)
- Storage outside the repo: one ledger per project per host, ${XDG_STATE_HOME:-~/.local/state}/cfn-tasks/<slug>/ledger.db,
  slug from `git rev-parse --git-common-dir` (all worktrees share it). CFN_TASKS_DB overrides
  (MDTWII: ~/.cache/mdtwii-master/tasks/ledger.db). Other hosts send evidence through probes, never write. No network FS.
- One named writer per stage; Phase B changes start-worker.sh / land-tool.sh to call the CLI. Imports are one-shot
  seeding plus an idempotent upsert keyed by alias, never a recurring copy of another store.
- Land probe is patch-equivalent (git cherry) against a freshly fetched ref, and reports the ref age; a stale ref is a
  probe failure, not a breach.
- New stage rework (passed work that no longer merges cleanly). Detection lands in Phase B (merge-tree probe).
- Snooze cap: a task can be pushed back (next_check) at most 2 times per stage; the 3rd is refused and alerts.
- Alerts grouped per owner per tick: 12 breaches for one owner = 1 mail listing 12.
- A probe skipped K (policy, default 3) ticks in a row on a task becomes a breach on that task.
- Ids normalised (case, fleet/ and land/ prefixes, -s/-S); an unmatched import id goes to a holding list, never a new task;
  an alias mapping to two tasks is refused.
- SLAs apply from `passed` onward in Phase A (planned/ready rows carry no deadline until the owning project opts in).
- The reconciler writes its own heartbeat file (for the project's dead-man check).
- Phase B names the alert sources it retires before switching mail on.

## Model
Stages (closed vocabulary, project policy may disable some, never add free text):
  planned -> ready -> assigned -> building -> review -> passed -> landing -> landed
  side states: blocked (reason, until, blocked_by task ids), parked (reason, until), dropped (reason, by whom)
  watch tasks: watching (never terminal; breach = heartbeat older than max_age or rate below min_rate)
Terminal: landed, dropped. Moving to landed requires the land probe to pass at move time.

Tables (SQLite, WAL, one file per project, default <project>/.cfn-tasks/ledger.db, override CFN_TASKS_DB):
- tasks(id PK text, project, title, kind task|watch, stage, owner, fallback, stage_since, deadline_at, next_check_at,
        reason, until_at, deps json, refs json {branch, sha, pass_file, lane, gantt_row, brief}, created_at, updated_at)
- events(seq, task_id, at, actor, from_stage, to_stage, field, old, new, evidence json, note)   -- append-only
- alerts(task_id, stage, level, key, first_at, last_at, count, delivered_to)                  -- dedupe + ladder
- aliases(alias PK, task_id)    -- B5-s1 / fleet/B5-S1 / b5-s1 all map to one id

Policy file (project, JSON, <project>/.cfn-tasks/policy.json): per stage {sla_minutes, owner_role, fallback_role,
probe, action, action_mode off|dry|act}; roles map to mailbox addresses; ladder timings; digest address and time;
probes map name -> command. Limits are named keys, never literals in code.

## Probes (evidence adapters)
A probe is a command: stdin = JSON list of tasks it covers, stdout = JSON {task_id: {facts}}. Exit non-zero or bad JSON
= probe failure, recorded as an alert on the probe itself (never as "no evidence"). Built-in probes:
- git-landed: refs.sha (or branch tip) is an ancestor of the main ref (configurable remote/branch).
- git-activity: last commit time on refs.branch.
- tmux-live: refs.lane session exists on any configured socket; pane state working|idle|prompt.
- file-fresh: path mtime age and optional line-count rate (watch tasks).
Projects add their own (MDTWII: PASS verdict files, server slot queue, landing journal, Gantt import).

## Reconciler: cfn-tasks reconcile [--act] [--json]
For each open task:
1. Run its stage probe(s). Probe failure -> alert on probe, skip task this tick.
2. Forward-only auto moves on proof: e.g. landing + git-landed -> landed; passed + in landing queue -> landing;
   assigned + tmux-live working -> building. Every auto move writes an event with the evidence.
3. Deadline check: now > deadline_at (or next_check_at) -> ladder step, one per tick per task, deduped in alerts:
   L0 action (policy action for this stage, if action_mode act; dry logs only) ->
   L1 mail owner role (ask, task id + stage + evidence + the one CLI line to resolve) ->
   L2 reassign to fallback role, mail both ->
   L3 add to the daily digest for the user.
   The ladder resets only when the stage, owner or deadline changes.
4. Structural breaches: open task with no owner, blocked with no until or no blocked_by, dep landed but task still
   blocked on it, watch task stale. Same ladder.
Output: one line per breach + a summary line "tasks=N open=N breaches=N acted=N probe_failures=N";
exit 0 clean, 1 breaches, 2 read zero tasks or ledger unreadable.

## CLI (single writer; everything else reads)
add, move <id> <stage> [--evidence k=v] [--reason], assign <id> <role|addr> [--deadline], block/park <id> --reason --until,
note, show, list [--stage --owner --breach], import (from TSV/JSON: Gantt rows), export --format json|tsv (views: Gantt),
handoff <role> (markdown of everything the role owns, for session rollover), watch add <name> --probe file-fresh ...,
reconcile, digest. Concurrency: SQLite busy_timeout + BEGIN IMMEDIATE per write.

## What stays out
- No new mail transport: cfn-mailbox carries notifications; mail never changes state.
- No pane typing: waking a lane uses the project's existing tool through a policy action.
- No auto-merge, push, deploy or delete. Actions are commands the project whitelists in policy; executor refuses others.

## Rollout
Phase A (CFN, cut): ledger + aliases, CLI (add, move, assign, note, snooze, show, list, import --json, export --json), git-land probe, reconcile (dry default, grouped L1 mail when policy enables it), heartbeat. Out of Phase A: watch tasks (freshness.tsv covers them), L2 reassign, action executor, handoff, Gantt view, tmux/activity probes.
Phase B (MDTWII, master owns): import Gantt rows + lanes.tsv + landing-journal + PASS files; MDTWII probes;
   24 h dry-run beside existing tools; compare its breaches with the 12-item audit (must flag all 12).
Phase C (master owns): switch on mail and selected actions; Gantt renders from export; master decides which tools
   to retire or adapt (flow_ready_mail, idle-lane alerts, gantt slip, dep-autostart WAIT mail, master-wake probes).
Phase D: cfn-fleet roster reads/writes the ledger (status column becomes a view).

## Acceptance (Phase A)
- AC1 replay: a fixture of the 12 audit items (synthetic ids) with sha not on main and stage passed/landing past SLA
  produces 12 breaches; with shas on main produces 12 auto moves to landed and 0 breaches.
- AC2 a reply (note/event without evidence) never closes or moves a task.
- AC3 move to landed without passing land probe is refused (exit non-zero, names the failed check).
- AC4 ladder: L1 once, not every tick; L2 after the policy delay; resets on stage change.
- AC5 probe failure alerts on the probe and leaves the task untouched.
- AC6 rebased/squashed landing (patch-equivalent, different sha) counts as landed; stale fetched ref = probe failure.
- AC7 zero tasks read -> exit 2; summary line always printed.
- AC8 snooze cap: 3rd snooze in one stage refused; alias resolving to two tasks refused; unmatched import id held.
- AC9 grouped alert: N breaches for one owner give one mail per tick and none the next tick unless the set changes.
- AC10 concurrent writers (two processes, 50 writes each) lose nothing.
