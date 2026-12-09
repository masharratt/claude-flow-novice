---
name: cfn-tasks
version: 0.5.0
tags: [fleet, tasks, ledger, reconciler]
status: draft
author: CFN Team
description: One task ledger and one reconciler for fleets. Tasks close on proof (sha on main, patch-equivalent), never on a message. A dry-by-default reconciler compares the ledger with probe evidence, auto-moves on proof and walks a deduped escalation ladder with grouped mail. Phase A.
dependencies: [python3, git]
created: 2026-12-07
updated: 2026-12-08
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
"$CT" set B5-S1 --attr candidate=<sha>   # = attrs.candidate=<sha>; what pass:B5-S1 blockers check (newest only)
"$CT" block B5-S3 --by pass:B5-S1 --reason "needs S1 PASS" --until <t>
"$CT" park B5-S2 --reason "..." --until <t>   # blocked and parked both need --reason and --until
"$CT" import --json rows.json --history   # landed/dropped rows, one fetch + one batched land check, verified=0|1
"$CT" held list ; "$CT" held bind <held-id> <task> ; "$CT" held create <held-id> ; "$CT" held drop <held-id> --reason "..."
"$CT" list --batch B5 ; "$CT" list --group art
"$CT" owner rename old-master mdtwii-master   # bulk owner/fallback rename across open tasks, event per field
"$CT" reconcile [--act] [--json] [--quiet]   # dry by default; --quiet = one line per breach + summary
"$CT" discover [--apply] [--source NAME] [--json]   # policy "discover" sources -> import path; dry by default
"$CT" proof add <sha> --kind gate|review --verdict PASS|FAIL --by ID [--tests-json F] [--gate-json F] [--covers SHA]... [--review-file P --round R] [--note T] [--push REMOTE]
"$CT" proof show <sha> [--json] ; "$CT" proof verify <sha> [--json] [--notes-commit X]
"$CT" proof fetch <remote> ; "$CT" proof push <remote> ; "$CT" proof list [--since ISO] [--json]
"$CT" proof import-review <file> [--repo R] [--by ID]
```

## Landing proof
Commit-level gate and review verdicts are stored as add-only JSONL records in git notes under `refs/notes/cfn-proof` (one note per commit sha; caps: 64 KiB and 200 lines per note).
- Record fields (`v: 1`): required `v`, `sha` (40/64 hex matching the note's commit), `tree` (`<sha>^{tree}`, auto-filled), `kind` (`gate` or `review`), `verdict` (`PASS` or `FAIL`), `by` (`[A-Za-z0-9._:@/-]+`), `at` (ISO-8601 UTC `Z`). Optional: `actor` (same resolver as `--actor`), `base`, `note` (<= 500 chars), `sig` (reserved for future signing). `kind=gate` requires `tests` (`{command, passed, failed, skipped, log, log_sha256}`) and `gate` (`{result: pass|fail, run_id, tools_sha}`) and accepts `covers` (list of ancestor shas whose review records count). `kind=review` accepts `review` (`{file, round}`).
- Verdict (`proof verify <sha>`): gathers records on commit T plus review records on every ancestor sha listed in T's newest PASS gate record's `covers`, keeps the newest record per `(kind, by)`, and returns `PASS` when the newest gate is PASS with `gate.result == "pass"` and `tests.failed == 0` (when `require_gate: true`), at least `min_reviews` (default 1) distinct reviewers passed, and no kept review is FAIL. Equal-tree merge rescue (`merge_rescue: true`) also passes a merge commit whose tree equals a non-first parent that passes. Merge landing (`merge_land: true`, server lock only) passes a two-parent merge pushed to a protected ref when its first parent is the ref's old tip, its second parent (the reviewed candidate) passes, and no path differs from both parents, except where it equals git's own clean auto-merge of the two (`git merge-tree --write-tree`); so a land tool that merges the candidate with fresh main writes proof on the candidate only. A hand-resolved conflict or any extra edit in the merge needs proof on the merge itself. Malformed or mismatched (`sha`/`tree`) lines increment `bad_lines` and never grant.
- Policy `"proof"` keys: `notes_ref` (`refs/notes/cfn-proof`), `min_reviews` (1), `require_gate` (true), `require_for_landed` (false; when true, `move ... landed` refuses non-PASS proof), `allow_paths` (`[]`), `allow_paths_max_commits` (16), `remote` (`null`).
- Built-in probes: `git-landed` attaches best-effort `facts.proof` when `landed` is true; `git-landed-proof` requires both `git-landed` and a `PASS` proof verdict (on `refs.sha` or the landing commit on main), reporting `missing=["PASS proof for <sha>"]` otherwise.
- CLI exit codes:
  - `proof add`: 0 ok, 2 bad input / validation error, 3 git error or push failed after retries.
  - `proof show`: 0 found, 1 no note, 2 bad input, 3 git error.
  - `proof verify`: 0 PASS, 1 FAIL or NOPROOF, 2 bad input, 3 git error.
  - `proof fetch` / `proof push`: 0 ok, 2 bad input, 3 git error (`push` fetches, merges via `cat_sort_uniq`, and retries up to 3 times on non-fast-forward).
  - `proof import-review`: 0 ok, 1 not a `PASS|FAIL <sha>` verdict file, 2 bad input, 3 git error.
  - `proof list`: 0 ok, 2 bad input, 3 git error.
- Server receive lock (`server/cfn-proof-receive.py`, `server/cfn-proof-lock.sh`, `server/install-remote.sh`):
  - Installs into a bare repo as `hooks/pre-receive` (chaining any existing hook as `pre-receive.local`), running `python3 -I hooks/cfn-proof/cfn-proof-receive.py` with a standalone copy of `proof_format.py` and a 20 s per-push timeout.
  - Enforces add-only updates (no delete, no non-fast-forward, valid JSONL within 64 KiB / 200 lines) on `refs/notes/cfn-proof` and refuses deletes or unproved pushes to `cfn-proof.protected` (default `refs/heads/main`), reading quarantined objects for `--atomic` pushes.
  - Config (`git config` on the bare repo): `cfn-proof.mode` (`warn` default, `enforce`, `off`), `cfn-proof.protected` (`refs/heads/main`), `cfn-proof.min-reviews` (1), `cfn-proof.require-gate` (true), `cfn-proof.allow-paths` (`planning/fleet-main/roster.tsv`), `cfn-proof.allow-paths-max-commits` (16), `cfn-proof.merge-rescue` (true), `cfn-proof.merge-land` (true).
  - Admin verbs (`cfn-proof-lock.sh <verb> <bare>`): `install`, `uninstall` (restores `.local`), `status`, `mode warn|enforce|off`, `check <sha>`, `off --hours N --reason "..."` (N <= 24, writes `<bare>/cfn-proof/BYPASS`), `on` (removes `BYPASS`). Exit codes: 0 ok, 2 usage, 3 not a bare repo / unwritable hooks / python3 < 3.8.
  - Emergency bypass (server file only, never push options): use `cfn-proof-lock.sh off <bare> --hours N --reason "..."` (auto-expires, logged to `<bare>/cfn-proof/lock.log`), or `mode warn`, or last-resort `mv <bare>/hooks/pre-receive <bare>/hooks/pre-receive.off`. Rollout criterion: 7 days in `warn` mode, then 3 clean days with 0 `WOULD REFUSE` lines before switching to `enforce`.

## Discover
Tasks are never seeded by hand: `discover` reads the policy `"discover"` sources and upserts through the import path (aliases, collisions held, one transaction per row). Example sources (MDTWII review files, handoff READY lines, lanes.tsv starts, fleet/land branches): `templates/policy.discover.example.json`.
- Kinds: `file-glob` (one row per file; `match: {line: N|"any", regex}`, a file whose line does not match is not a row; `id: {from: filename|path|match, regex with (?P<id>)}`), `tsv` (header row; `id: {column}`, optional `where: {col: value}`), `json` (`select: "a.b"` to a list, or an object whose values get `_key`; `id: {field}`), `git-branches` (`remote`, `patterns`; `--apply` fetches each remote once, before any transaction, bounded by policy `fetch_timeout_s` (60); dry never fetches and prints `REFS source=... no fetch (dry) ref_age=<s>|unknown`; stage_since = tip commit date). Branch rows create a missing task at `building` with `refs.sha`/`refs.tip`/`refs.branch`; on an existing task they only record `refs.branch` and `refs.tip`, never a stage or `refs.sha` (`set.stage` other than building is invalid).
- `set`: `stage` (a template, or a map looked up by any group/column value; `stage_key` names the group), `refs.<k>`, `title owner group plan_start plan_end estimate notes`. Templates `{name}` take named groups/columns/fields plus `{path} {name} {mtime}` (`{branch} {sha} {date}` for branches); a missing value is a row error `missing=[...]`.
- `stage_since`: `"mtime"` (default) or a group/column/field name. Relative `glob`/`path` resolve from the repo root.
- `alias_only: true`: enrich known tasks only; unknown ids print `SKIP` and are never created.
- `match.line`: an int >= 1 or `"any"` (reads at most 200 lines). `refs.*` values follow the id name rules (a bad value is a row error).
- Stage rules: forward only, never to landed/dropped (a row error). A lower stage moves a task back (rework) only when the row's sha descends from the task's sha (`git merge-base --is-ancestor` in the repo) or is patch-equal to it; the same sha is held (`stage conflict`), undecidable ancestry (unknown commit) is held (`ancestry unknown`), an unrelated sha changes nothing (`not a descendant`). A row without a sha never lowers a stage. A row carrying an older sha of the task (in ref_history) is stale and changes nothing. Terminal, blocked and parked tasks keep their stage. Several rows for one id in one source: the newest stage_since wins, but rows on that sha that disagree on the stage (PASS and FAIL) are all held (`verdict conflict`).
- Every applied row writes a `discover` event with evidence `{source, path|ref, line}`; all its events have actor `discover:<source>`.
- Output: `ADD|UPDATE|HELD|UNCHANGED|SKIP|ERROR|DEAD` lines, then `sources=N rows=N add=N update=N held=N unchanged=N errors=N skipped=N dead=N`. Exit 2 when a source reads zero rows after a run that had rows (dead; state in `<ledger>.discover.json`, written only by `--apply`). A dead alarm is reported on at most policy `dead_report_runs` (3) runs per drop, then cleared until the source reads rows again; `"allow_empty": true` on a source turns it off. Otherwise 1 on held or errors (an unreadable source or failed fetch is an error, never dead), else 0. Unknown `--source` or an invalid source config exits 2.
- Dry runs the whole pass in one rolled-back transaction (a missing ledger is read as empty, never created).
- Policy `"discover_on_reconcile": true`: `reconcile --act` runs `discover --apply` first under the reconcile lock and prints `DISCOVER <summary>`; a dead source there is a `PROBE-FAIL discover:<name> dead ...` line and reconcile exits 1 at most for it; dry reconcile never discovers.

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
- Conditions: `blocked_by` entries may be `cond:<name>` (must exist). Reconcile probes every condition once per tick (input `[{id: "cond:<name>", name, kind: "condition"}]`, output `{"cond:<name>": {"met": true}}`); a condition without a probe is set by hand. A blocked task whose blockers are all met conditions, landed tasks or proved pass blockers is moved back to the stage it was blocked from (`UNBLOCK` line, event evidence `unblocked_by`; a task created blocked returns to `ready`).
- Pass blockers: `pass:<task>` is met when `<task>`'s `attrs.candidate` (7-40 hex, checked on set) has a landing proof PASS: `proof verify` rules (review PASS + gate PASS per policy `proof`), read from the local notes ref (`proof fetch` brings remote notes in). Only the newest candidate counts; set it again after a FAIL. Unknown task or no candidate: not met (accepted at block time, so rows can import in any order). Evidence: `pass <full sha>`.
- on_ready hook: policy `on_ready: "<command>"`. `reconcile --act` runs it once per task that enters planned or ready from outside them (import or add of an unblocked row, auto-unblock, a manual move; planned <-> ready is not a new entry), in the same tick as the unblock. Stdin: task JSON (`id title group stage owner attrs refs deps plan_start plan_end estimate notes project`, `event_seq`, `entered`, `unblock_evidence`, `attempt`, `ledger`). Deduped on the entry event's seq in `on_ready_runs`, so reruns never fire twice. Exit 0: done (`READY` line, `on_ready` event). Exit 75: `READY-RETRY`, run again next tick, no alert. Other exit, timeout (`on_ready_timeout_s`, 120) or failure to start: `READY-FAIL`, ladder breach `kind=on-ready-failed`, retried after `ladder.l2_after_minutes` doubling per failure (cap 1 day). A run left `running` by a crashed tick counts as a failure (alert, backoff), never an instant re-fire. Output goes to a temp file and the hook runs in its own process group, so a background worker it starts never holds reconcile. Dry: `WOULD-READY` lines only. `on_ready_paused: true` or a file `on_ready.stop` in the ledger directory: nothing fires, one `ON-READY paused|stopped ... due=[...]` line. Enabling it on a ledger that already has planned/ready tasks fires once for each of them (check the dry run first).
- Tables: tasks, events (append-only, triggers enforce), alerts (dedupe + ladder), aliases, held_imports (state held|bound|created|dropped, reason), ref_history, conditions, on_ready_runs (one row per fired entry seq: state running|done|retry|failed). Schema version in `PRAGMA user_version` (3). Write commands (and `reconcile --act`) migrate an older ledger on open, idempotently and safely from two writers at once; read-only commands (list, show, export, held/cond list, dry reconcile) never migrate and exit 2 with "run any write command ... to upgrade"; status/query read an older ledger as is.
- refs.sha must be 7-40 hex; it is checked before any git command sees it.

## Reconcile
1. Runs each open task's stage probe. Probe failure (non-zero, bad JSON, failed fetch, stale ref) is an alert on `probe:<name>`; the task is skipped. `probe_skip_breach_ticks` (3) skips in a row become a breach on the task.
2. `passed|landing` + land probe passes -> auto move to landed, event carries the evidence (method ancestor|cherry|patch-id, ref, ref age).
3. Breaches: deadline/next_check passed, no owner on an SLA stage, blocked without until/blocked_by, blocked on a landed dep, snooze cap hit, on_ready hook failed.
3a. on_ready hook for tasks that entered planned/ready (see Model), before mail goes out.
4. Ladder, deduped per task+stage+kind|owner|deadline: L1 mail owner once; L2 mail fallback after `ladder.l2_after_minutes`. Mail is grouped: one per recipient per tick, only when it has an undelivered breach.
- Mail and dry mail blocks list one group per recipient with the move/snooze hint once per group. With `--act` and mail off, a dry group is printed once and again only when its set changes.
- `--quiet`: only `BREACH <id> stage= owner= age=<h> over_sla=<h> kind= <blocker>` lines plus the summary. Blocker: `blocked_by=[ids]` for blocked tasks, else `waiting_on=<owner role>`; `reason=...` when set.
- Output: `BREACH ... missing=[...] unexpected=[]` lines, `MOVE`, `PROBE-FAIL`, `MAIL` lines, then `tasks=N open=N breaches=N acted=N probe_failures=N`.
- One reconcile at a time (flock on `<ledger>.reconcile.lock`); a second prints `reconcile already running` and exits 0.
- Exit: 0 clean, 1 breaches or probe failures, 2 zero tasks / ledger unreadable / bad policy. Heartbeat written every run.

## Probes
Command protocol: stdin JSON task list, stdout `{task_id: {facts}}`; only `"landed": true` (a JSON bool) counts. Map a name to a command under `probes` in policy; built-in names (`git-landed`, `git-landed-proof`) cannot be overridden. Land probe ref age: 0 after a successful fetch (`fetch: true`; a failed fetch is a probe failure), otherwise from the ref's own reflog. Built-ins: `git-landed` (`"$CT" probe git-landed < tasks.json`) and `git-landed-proof` (`"$CT" probe git-landed-proof < tasks.json`).

## Not in Phase A
Watch tasks, L2 reassignment, action executor, handoff, digest, Gantt rendering (only `export --format gantt` rows), tmux/activity probes, rework detection.

## Tests
`tests/test-cfn-tasks.sh` (AC1-AC10, batch B1: G1-G13, block/park, Gantt, plan-as-queue PQ-A pass blockers and PQ-B on_ready); `tests/test-cfn-tasks-discover.sh` (B2a discover: D1-D13); `tests/test-cfn-proof.sh` (P1-P13); `tests/test-cfn-proof-receive.sh` (R1-R12).
