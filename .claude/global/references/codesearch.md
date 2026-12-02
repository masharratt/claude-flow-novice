# CodeSearch (retired)

Retired 2026-12-01: code search was unused and its indexing loaded the work server. Nothing loads
this page any more; the "CodeSearch first" rule is gone from `~/.claude/CLAUDE.md` (v2.32.0).

What is switched off, and how to turn each back on:

| Piece | State | Turn back on |
|-------|-------|--------------|
| Hourly `codesearch-refresh` on vps and vps_personal | commented out in `crontab` | un-comment the line (backups in `~/crontab.bak-*`) |
| `cfn-codesearch-gate.sh` (PreToolUse) | unregistered from `~/.claude/settings.json` on all machines | restore from `settings.json.bak-*` |
| `cfn-SessionStart-cfn-build-codesearch.sh` | unregistered from desktop settings | restore from `settings.json.bak-*` |
| vps_personal `refresh-mdtwii.sh` (every 30 min, MDTWII) | commented out in `crontab` | un-comment the line (backups in `~/crontab.bak-*`) |
| `cfn-post-commit-codesearch-index.sh` (called by ~28 repos' post-commit) | exits at once | `CFN_CODESEARCH_ON_COMMIT=1` |


Use Grep for names and strings, Glob for file names.
