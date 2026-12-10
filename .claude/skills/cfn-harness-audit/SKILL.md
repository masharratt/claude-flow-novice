---
name: cfn-harness-audit
description: Weekly audit of where Claude Code context and tokens go (first-turn context, hook injections, skill and agent use, tool errors, guard hits per project) plus a host drift check (checkout behind origin, CLAUDE.md symlink, dead or retired hooks, rtk on PATH). Use when auditing harness weight or checking that a host matches main.
---

# cfn-harness-audit

## Run
```bash
S=$HOME/.claude/skills/cfn-harness-audit
python3 -I $S/audit.py [--since YYYY-MM-DD] [--group-env VAR] [--json]
bash $S/drift.sh [--repo DIR] [--host SSH_ALIAS]
bash $S/weekly.sh     # audit + drift, mailed to the CFN master
```

- audit.py reads `~/.claude/projects` (`CFN_AUDIT_ROOT` overrides). `--group-env VAR` folds every project into the group named by env var VAR. Exit 2 when no session file matched.
- drift.sh prints `missing=[...] unexpected=[...]`. Exit 0 clean, 1 any missing, 2 settings.json unreadable. `--host` runs it over ssh.
- Weekly Monday 07:00 rows (desktop, vps) live in `.claude/cfn-schedule/desk.tsv`; not installed by this skill.

## Test
`bash .claude/skills/cfn-harness-audit/tests/test-harness-audit.sh`
