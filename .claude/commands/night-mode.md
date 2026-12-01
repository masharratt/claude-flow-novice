---
description: "Night mode autonomy flag: turn on/off, show status, print the morning report, or run doctor"
argument-hint: "[on|off|status|report|doctor] [--ack] [--since DATE] [--project P] [--install]"
allowed-tools: ["Bash"]
---

# Night Mode

Run the CLI:

```bash
bash "$HOME/.claude/skills/cfn-night-mode/night-mode.sh" ${ARGUMENTS:-status}
```

No arguments means `status`.

Relay the script's output VERBATIM. It is short by design: for `off` and `report` it is a summary (counts, the important file path, the routine file path, the acknowledge command), never the full row list.

For `off` and `report`, then Read the important file named on the `important (read this):` line and tell the user, in plain English, which items actually need them and why. Jev's cutoff is deliberately generous (score >= 1.0), so judge each flagged item yourself rather than repeating the list. Do not read or relay the routine file unless the user asks; it holds auto-decisions Jev scored low and the commit list. Never retype the report rows into chat: the files are the audit record.

If the script exits non-zero (failed checks, unknown subcommand), still relay its output verbatim before diagnosing.

Notes:

- Subcommands: `on`, `off`, `status` (default), `report [--ack]`, `doctor`.
- `doctor --install` must run once on a fresh machine to register the two hooks in `~/.claude/settings.local.json`. `on` runs doctor verify-only and tells you when registrations are missing.
- Full contract: `.claude/skills/cfn-night-mode/SKILL.md`
