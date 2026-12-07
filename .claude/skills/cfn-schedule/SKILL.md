---
name: cfn-schedule
version: 0.1.0
tags: [fleet, schedule, cron, systemd, deadman]
status: draft
author: CFN Team
description: Declarative scheduled-jobs registry, dry-by-default crontab and systemd user-unit installer with backup/rollback, live inventory check, flock run wrapper, and grouped dead-man alerting.
dependencies: [python3, bash, flock]
created: 2026-12-07
updated: 2026-12-07
complexity: Medium
keywords: [schedule, cron, crontab, systemd, timer, deadman, heartbeat, rollback]
triggers: [scheduled-jobs, cron-drift, silent-cron-failure]
---

# Skill: cfn-schedule

## Purpose
Own the `#cfn-schedule v1` row format, local crontab/systemd installer with backups and rollback, live inventory comparison, flock run wrapper (`cfn-job-run`), and grouped dead-man alarm engine.

## Inputs
- Row source files (first non-empty wins):
  - `--file <path>` (repeatable CLI flag)
  - `CFN_SCHEDULE_FILES`: colon-separated list of `.tsv` row files
  - `~/.config/cfn-schedule/sources` (or `CFN_SCHEDULE_SOURCES`): one path per line (`#` comments and blank lines skipped)
- Local host resolution (first non-empty wins):
  - `CFN_SCHEDULE_HOST`
  - `@host` whose `tag` equals `MAILBOX_HOST_TAG` in `~/.config/cfn-mailbox/env` (`CFN_SCHEDULE_MAILBOX_ENV` overrides)
  - `hostname -s`
- State directory: `CFN_SCHEDULE_STATE`, default `${XDG_STATE_HOME:-~/.local/state}/cfn-schedule` (mode `0700`; state JSON files mode `0600`).
- Alerting and clock environment:
  - `CFN_SCHEDULE_MAIL_CMD`: default `$HOME/.claude/skills/cfn-mailbox/mailbox.sh send` (appends `<to> --kind ask|fyi "<text>"`)
  - `CFN_SCHEDULE_REMAIL`: re-mail interval for persistent alarms, default `6h`
  - `CFN_SCHEDULE_NOW`: pin epoch seconds for tests and replays
- Test and isolation overrides:
  - `CFN_SCHEDULE_CRONTAB_READ` (default `crontab -l`)
  - `CFN_SCHEDULE_CRONTAB_WRITE` (default `crontab -`)
  - `CFN_SCHEDULE_UNIT_DIR` (default `~/.config/systemd/user`)
  - `CFN_SCHEDULE_SYSTEMCTL` (default `systemctl --user`)
  - `CFN_SCHEDULE_HOME` (override `{home}` expansion for local host)

## Outputs
- stdout: command output (check counts, inventory table / draft rows, unified diffs, status table / JSON, deadman report / dry mail lines, exported JSON)
- stderr: structured diagnostics (`file:line (name): why` on parse/validation errors)
- exit codes:
  - `check`: `0` ok, `2` invalid
  - `inventory`: `0` all match, `1` any `UNLISTED` or `MISSING`, `2` invalid rows, `4` live state unreadable
  - `install`: dry `0` no change / `1` changes pending; `--apply` `0` applied; both: `2` invalid, `3` conflict, `4` unreadable, `5` write failed (rolled back), `6` live crontab changed while rendering (retry)
  - `rollback`: dry `0` matches backup / `1` pending; `--apply` `0` restored; `2` no such backup, `4` unreadable, `5` write failed
  - `status`: `0` all OK, `1` any `LATE`/`FAILING`/`STUCK`/`NEVER`, `2` invalid
  - `deadman`: `0` clean, `1` alarms found, `2` invalid, `7` mail send failed (alarm not marked sent so next run retries)
  - `export --json`: `0` ok, `2` invalid

## Usage
```bash
CS="$HOME/.claude/skills/cfn-schedule/cli/cfn-schedule"
"$CS" check
"$CS" inventory [--emit-rows]
"$CS" install [--apply] [--adopt]
"$CS" rollback [--to <ts>] [--apply]
"$CS" status [--json] [--host <host>]
"$CS" deadman [--act] [--quiet]
"$CS" export --json

# Run wrapper used by wrap=1 rows:
"$HOME/.claude/skills/cfn-schedule/bin/cfn-job-run" <name> -- <command> [args...]
```

Note: reading or writing the live crontab (`inventory`, `install`, `rollback`) requires an unsandboxed shell when the sandbox blocks `crontab -l`.

## Format (`#cfn-schedule v1`)
- Header: `#cfn-schedule v1 source=<id>` (`<id>` matches `[a-z0-9-]+`). Each source owns its own `# BEGIN CFN-SCHEDULE <source>` / `# END CFN-SCHEDULE <source>` crontab block.
- Directives: `@host <name> tag=<tag> [ssh=<alias>]` and `@var <host> <name> <value>` (`{home}` is built in).
- 9 tab-separated columns (extra columns refused):
  `name`, `host`, `kind` (`cron|timer|service|external`), `when`, `command`, `owner` (`<o>/s/<x>|<o>/p/<x>|<o>/me`), `window` (`<n>s|m|h|d|auto|-`), `report` (`stamp|stamp:<path>|file:<path>|active|none:<why>|exempt:<why>`), `opts` (`-` or `k=v;k=v`: `managed=0|1`, `state=paused:<reason>`, `key=<text>`, `unit=<name>`, `wrap=0|1`, `x-*`).
- Sample file: `templates/jobs.sample.tsv`. Desktop non-MDTWII rows: `.claude/cfn-schedule/desk.tsv`.

## Dead-Man Watchdog
- `deadman` always writes its own stamp to `$STATE/stamps/cfn-schedule-deadman.json` (and `.ok`).
- Machine-down guard: if the previous dead-man stamp is older than `3x` its interval, clocks shift forward by the gap, one `fyi` is sent to the `cfn-schedule-deadman` owner, and `LATE` alarms are suppressed for that run.
- Mail bodies never include command text.
- `bin/cfn-schedule-sessionstart-check` (SessionStart hook command) checks `$STATE/stamps/cfn-schedule-deadman.ok` and warns if it exists and is older than 15 minutes. Register it under `SessionStart` in `~/.claude/settings.json` during rollout.

## Dependencies
- Python 3 standard library only (`lib/*.py`)
- Bash and `flock` (`cli/cfn-schedule`, `bin/cfn-job-run`)
- `cfn-mailbox` only when `deadman --act` sends mail

## Tests
`tests/test-cfn-schedule.sh` (F1-F2, A1, I1-I7, W1, D1-D6, H1).
