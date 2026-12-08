---
name: cfn-folders
version: 0.1.0
tags: [disk, cleanup, folders, labels, safety]
status: draft
author: CFN Team
description: Explicit folder owner labels (.cfn-folder.json) and a dry-by-default cleaner that deletes only expired labelled folders approved by cfn-careful and path-guard through safe-bin/rm. Unlabeled folders are never deleted.
dependencies: [python3, bash, du]
created: 2026-12-07
updated: 2026-12-07
complexity: Medium
keywords: [folders, labels, owner, ttl, clean, disk, scratch, build]
---

# Skill: cfn-folders

## Purpose
Write down folder ownership and lifetime when a folder is created instead of letting cleanup scripts guess. Each labelled folder carries `<folder>/.cfn-folder.json` (covering that folder only, never inherited). The cleaner never bypasses `cfn-careful` or `path-guard.sh`, always deletes via `.claude/cfn-scripts/safe-bin/rm`, and never deletes unlabeled folders.

## Built-in Classes
| class | removable | default ttl |
|---|---|---|
| scratch | yes | 2d |
| build | yes | 7d |
| trial | yes | 14d |
| permanent | no | none |

Drop-in kinds live in `templates/kinds.json` and `${CFN_FOLDERS_KINDS_DIR:-~/.config/cfn/folder-kinds.d}/*.json`. A kind may only set `class`, `ttl`, and `about`; it cannot invent classes or give `permanent` a ttl. First definition wins in sorted file order; broken files or invalid kinds are skipped with a warning.

## Inputs and State
- Config: `${CFN_FOLDERS_CONFIG:-~/.config/cfn/folders.json}`, merged over `templates/folders.json`. Default mode is `dry` with a `dry_until` end date.
- Per-machine state: `${CFN_FOLDERS_STATE:-${XDG_STATE_HOME:-~/.local/state}/cfn-folders}/` holding `index.jsonl`, `clean.jsonl`, `clean.lock`, and `heartbeat`.
- Host: `CFN_FOLDERS_HOST`, else `hostname -s`. Cleaner only touches records for its own host.
- Clock: `CFN_FOLDERS_NOW` (epoch seconds) pins UTC clock for tests.
- Names (`owner`, `kind`, `actor`): must match `[A-Za-z0-9._:/-]+` with no leading `-`.
- Test hook: `CFN_FOLDERS_TEST_HOOK_PRE_DELETE` runs between check and delete in act mode to verify TOCTOU `changed` detection.

## Usage
```bash
CF="$HOME/.claude/skills/cfn-folders/cli/cfn-folders"
"$CF" create /path/to/dir --owner mdtwii:lane-1 --class build [--ttl 3d | --expires ISO] [--note "..."] [--actor A]
"$CF" create /path/to/dir --owner mdtwii:lane-1 --kind tmp-build
"$CF" label /path/to/existing --owner mdtwii:lane-1 --class scratch --adopt [--force-owner]
"$CF" show /path/to/dir [--json]
"$CF" extend /path/to/dir (--ttl 5d | --expires ISO) [--actor A]
"$CF" release /path/to/dir [--actor A]
"$CF" list [--expired] [--owner O] [--class C] [--json]
"$CF" unlabeled [--root R] [--min-age 7d] [--json]
"$CF" clean [--act] [--root R] [--limit N] [--json]
"$CF" kinds [--json]
"$CF" where [--json]
```

## Exit Codes
- `0`: ok (dry clean always returns 0 unless the run itself fails)
- `1`: runtime or config error
- `2`: usage error (bad args, unknown kind, permanent with ttl)
- `3`: refused (owner mismatch, permanent extend/release, shorten expiry, existing non-empty folder without `--adopt`)
- `4`: no label
- `5`: bad label (unreadable or invalid JSON/schema)
- `6`: `clean --act` finished, but at least one delete failed or was refused by `safe-bin/rm`
- `7`: another cleaner holds `clean.lock`

## Safety Contract
1. Unlabeled folders are never candidates for deletion; they appear only in `unlabeled` and `keep unlabeled`.
2. `clean --act` only deletes when config `mode` is `live`. While `mode` is `dry`, it prints `MODE dry (config); not deleting` and logs `would-delete`. Once `dry_until` has passed while `mode` is still `dry`, it prints `WARN dry run ended <date>: go live or retire`.
3. Every candidate must pass: valid label, matching host, unmoved realpath, not a symlink, removable class, expired, no permanent descendant (`holds-permanent`), not in use by `/proc/*/cwd`, `rm-target-check.py` exact `allow` verdict (a `trash` verdict is kept as `careful:trash`), `path-guard.sh`, and byte-identical label re-read right before `safe-bin/rm -rf -- <path>`.

## Tests
`tests/test-cfn-folders.sh`
