---
name: cfn-agent-status
description: Agents report their own state (working, waiting, done, stuck, ended) through session hooks, and the lane's owner gets one deduped mail per change. Covers claude, glm, codex and gemini (agy) lanes. Use to see what lanes are doing (list/show), block until a lane needs you (wait), or sweep for silent lanes (check). Read-only for the reader; no pane typing, no auto-answers.
---

# cfn-agent-status

Lanes report their own state through engine hooks. Whoever started the lane (the owner)
gets the mail; the project master is only the fallback. Spec: user ruling 2026-12-07.

## States

| State | Set when |
|-------|----------|
| working | new turn, tool activity |
| waiting | a question is open (AskUserQuestion, agy ask_question, a question at turn end), a permission prompt, or the turn ended with no marker and no question (detail "turn ended, no question") |
| done | turn ended and the last message has a completion line (READY, HANDOFF, DONE, PASS/FAIL, Verdict: PASS/FAIL), or a handoff file was written this turn |
| stuck | API/usage/content-filter error, StopFailure, agy ERROR/MAX_*, or no hook event for STUCK_AFTER_MIN while working (check) |
| ended | session exit, or its tmux pane is gone (check) |

## Files

- `~/.cache/cfn-agent-status/<session>.json`: v, session, engine, owner, owner_source (env|fallback), state, detail (300 chars), since, updated, host, cwd, tmux {socket, pane} or null, task_id or null, seq; plus bookkeeping (epochs, dedupe keys, turn_handoff). Written tmp+rename under a per-session mkdir lock.
- `events.jsonl`: one line per change (from, state, detail, owner, seq, mail = sent|held|sent-after-hold|dup|suppressed-flap|self|no-address|none). One rotated generation, `events.jsonl.1`, at 5 MB or 7 days.

Session name: MAILBOX_SESSION, else CFN_AGENT_SESSION, else `<engine>-<first 8 of the session id>`.

## Owner and mail

- Spawners set `CFN_LANE_OWNER` (and pass `CFN_TASK_ID` through): `cfn-tmux-agents spawn --owner ADDR` (default: the spawning session's MAILBOX_SESSION), `cfn-fleet spawn` (the master address). A bare name is mailed as `<mailbox owner>/s/<name>`.
- No owner: hooks run only when `CFN_ROLE=worker`; owner falls back to FALLBACK_OWNER or `<project>-master` (owner_source fallback). Neither set: the hook is a no-op, so registering it globally is safe.
- Mail on a change to waiting/stuck (kind ask) or done/ended (kind fyi), sent as the lane (MAILBOX_SESSION) through `$HOME/.claude/skills/cfn-mailbox/mailbox.sh`. Body: session, engine, state, detail, cwd, task, and one answer command (tmux send-keys for a local pane, else a mailbox send). Back to working mails nothing.
- Dedupe: one (session, state, detail) pair never mails twice. Flap guard: at most one mail per FLAP_SECS (60) per session; the skipped one is logged as suppressed-flap.
- Hold: "turn ended, no question" and "handoff file written" are not mailed at once, because about half of those lanes resume by themselves. The `check` sweep (cron, every 5 min) mails them when the lane is still idle after HOLD_MIN (10; policy file, 0 = off); any change of state or detail drops them. Questions, permission prompts, stuck, ended and READY/DONE/PASS/FAIL stay immediate. On a host where `check` has not run for 15 min nothing is held.
- `CFN_TASK_ID` set: `cfn-tasks evidence <id> agent_state=<state>` on every state change (best effort).
- Mail and evidence run in the background; the hook itself writes one file and one line. On UserPromptSubmit, PreToolUse and PostToolUse(Failure) the Claude hook gates inline, then re-runs itself detached (`CFN_AS_DETACHED=1`, `AS_EVENT_EPOCH`) and returns at once, so a slow write never delays a tool call; `as_transition` drops a late detached "working" write that a newer Stop record supersedes. `CFN_AGENT_STATUS_SYNC=1` keeps it inline.

## Hook registration (not installed by this skill)

Claude Code (claude and glm lanes), in `~/.claude/settings.json` `hooks`, appended to each event's list:

```json
"UserPromptSubmit": [{"hooks": [{"type": "command", "command": "bash $HOME/.claude/skills/cfn-agent-status/hooks/claude-hook.sh", "timeout": 2}]}],
"PreToolUse":       [{"matcher": "", "hooks": [{"type": "command", "command": "bash $HOME/.claude/skills/cfn-agent-status/hooks/claude-hook.sh", "timeout": 2}]}],
"Notification":     [{"matcher": "", "hooks": [{"type": "command", "command": "bash $HOME/.claude/skills/cfn-agent-status/hooks/claude-hook.sh", "timeout": 2}]}],
"Stop":             [{"hooks": [{"type": "command", "command": "bash $HOME/.claude/skills/cfn-agent-status/hooks/claude-hook.sh", "timeout": 2}]}],
"StopFailure":      [{"hooks": [{"type": "command", "command": "bash $HOME/.claude/skills/cfn-agent-status/hooks/claude-hook.sh", "timeout": 2}]}],
"SessionEnd":       [{"hooks": [{"type": "command", "command": "bash $HOME/.claude/skills/cfn-agent-status/hooks/claude-hook.sh", "timeout": 2}]}]
```

Codex: no config needed for lanes spawned by cfn-tmux-agents: spawn adds
`-c notify=["bash","<skill>/hooks/codex-notify.sh","--chain","<codex-mail.sh>","<name>"]`, which
replaces codex-mail.sh's notify (codex keeps one) and chains to it. Turn end gives done/waiting/stuck from
last-assistant-message. Start of turn -> working needs codex's own hooks (feature `codex_hooks`, `~/.codex/hooks.json`,
Claude-shaped): register UserPromptSubmit with
`CFN_AGENT_ENGINE=codex bash $HOME/.claude/skills/cfn-agent-status/hooks/claude-hook.sh` (not live-tested; without it a codex lane shows its last turn-end state until the next one).

Gemini (agy 1.5.25 hooks.json; measured live 2026-12-07 with a workspace `.agents/hooks.json`). Global root
`~/.gemini/config/hooks.json` (from the agy docs; the live check used the workspace file):

```json
{"cfn-agent-status": {
  "SessionStart":  [{"type": "command", "command": "bash ~/.claude/skills/cfn-agent-status/hooks/agy-hook.sh", "timeout": 5}],
  "PreInvocation": [{"type": "command", "command": "bash ~/.claude/skills/cfn-agent-status/hooks/agy-hook.sh", "timeout": 5}],
  "PreToolUse":    [{"matcher": "*", "hooks": [{"type": "command", "command": "bash ~/.claude/skills/cfn-agent-status/hooks/agy-hook.sh", "timeout": 5}]}],
  "Stop":          [{"type": "command", "command": "bash ~/.claude/skills/cfn-agent-status/hooks/agy-hook.sh", "timeout": 5}]
}}
```

agy reads hook stdout as a decision: `{}` from a PreToolUse hook denies the tool; empty output fails open.
agy-hook.sh never writes stdout. agy has no permission-prompt or session-end event: those surface as
stuck-by-silence and dead-pane ended through `check`.

Stuck sweep (cron, every 5 minutes):

```
*/5 * * * * bash $HOME/.claude/skills/cfn-agent-status/cli/cfn-agent-status check >/dev/null 2>&1
```

## Reader

```bash
CAS="$HOME/.claude/skills/cfn-agent-status/cli/cfn-agent-status"
"$CAS" list [--owner X] [--state waiting,stuck] [--json]
"$CAS" show <session>
"$CAS" wait <session> --until waiting,done --timeout 600
"$CAS" check [--stuck-after MIN]
```

Exit codes: 0 ok, 2 usage, 3 list matched nothing, 4 unknown session, 5 wait timed out, 6 jq missing or status dir not writable.

## Policy

`~/.config/cfn-agent-status/policy.env` (KEY=VALUE, parsed, never sourced): DONE_RE, HANDOFF_RE, ERROR_RE
(grep -E), STUCK_AFTER_MIN (30), FLAP_SECS (60), FALLBACK_OWNER, EVENTS_MAX_BYTES (5242880), EVENTS_MAX_DAYS (7).

## Test overrides

CFN_AGENT_STATUS_DIR, CFN_AGENT_STATUS_NOW, CFN_AGENT_STATUS_MAILBOX, CFN_AGENT_STATUS_TASKS,
CFN_AGENT_STATUS_MAIL_OWNER, CFN_AGENT_STATUS_SYNC=1, CFN_AGENT_STATUS_POLICY, CFN_AGENT_STATUS_EVENTS_MAX_BYTES,
CFN_AGENT_STATUS_POLL. Suite: `tests/test-cfn-agent-status.sh`.

## Out of scope

No pane typing, no auto-answering, no new mail transport.
