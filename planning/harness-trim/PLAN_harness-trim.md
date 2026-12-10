# Implementation Plan: Harness Context Trim and Governance

## Context
A 30-day scan of gg (gg server, 61 main + 742 helper sessions) and MDTWII (desktop, 901 main + 286 helper sessions) showed:
- Sessions start heavy: gg main about 100K tokens, MDTWII about 62K, helpers 46-77K.
- Repeated hook text is the main waste: mailbox notices (~8M tokens/month in MDTWII), the night-mode reminder on every prompt (~3M), and the MDTWII pre-push notice on every Bash call (13.7K times).
- Workers load about 120 skills, about 50 agent types and every connector, but use about 5 skills, through scripts.
- Governance gaps: the gg server's harness has drifted, retired hooks still fire, mailbox commands are easy to misuse, MDTWII lanes lack CFN_ROLE=worker, and model choice leans Opus.

Michael approved every item and added that Sonnet should be the default for workers, made possible by clearly defined briefs.

Facts this plan relies on:
- `skillOverrides` (on, name-only, user-invocable-only, off) and `disableClaudeAiConnectors` are documented settings.
- Re-attached skills after compaction keep the first 5K tokens each, with a 25K total budget.
- Agent listings have no hide switch. `permissions.deny Agent(x)` may or may not shrink the listing, so Phase 3 tests it.

**Execution rules**
- Each phase runs in its own git worktree, built by a Sonnet worker with a worker brief (goal, files, failing test, verify command, out of scope).
- An Opus reviewer checks each phase.
- Branches fast-forward into main after their tests pass. CI must be green before pushing.
- MDTWII and gg repo changes go to those projects' masters as briefs, because live fleets own those checkouts.

## Phase 1: CFN hook noise
| # | File (full path) | Change (exact: function name, typed signature, or config key) | Produces | Consumes | Failing test | Verify command (exits 0/1) | Done predicate |
|---|---|---|---|---|---|---|---|
| 1 | /home/masha/projects/claude-flow-novice/.claude/hooks/cfn-night-mode-inject.sh | UserPromptSubmit branch emits the reminder only on the first prompt per session_id (state file ~/.cache/cfn-night-mode/ups-<session>); same once-per-session rule for the pending-review reminder; SessionStart unchanged | hooks:night-once | - | new case in tests/test-night-mode.sh "second prompt same session is silent" | bash tests/test-night-mode.sh | test passes, 2nd UPS call prints nothing |
| 2 | /home/masha/projects/claude-flow-novice/.claude/hooks/cfn-shell-status.sh | emit only when the RUNNING set (pid list hash) changed since last emit for this session | hooks:shell-status-delta | - | new tests/test-shell-status.sh "unchanged set is silent", "re-emits after 30 min" | bash tests/test-shell-status.sh | test passes |
| 3 | /home/masha/projects/claude-flow-novice/.claude/hooks/rtk-rewrite.sh | exit 0 unchanged when rtk is not on PATH | hooks:rtk-absent-safe | - | new tests/test-rtk-rewrite.sh "no rtk passes through" | bash tests/test-rtk-rewrite.sh | test passes |

## Phase 2: Mailbox (repo masharratt/cfn-mailbox at .claude/vendor/cfn-mailbox)
| # | File (full path) | Change (exact: function name, typed signature, or config key) | Produces | Consumes | Failing test | Verify command (exits 0/1) | Done predicate |
|---|---|---|---|---|---|---|---|
| 1 | /home/masha/projects/claude-flow-novice/.claude/vendor/cfn-mailbox/hooks/cfn-mailbox-hook.sh | UserPromptSubmit/PostToolUse notice only when the unread-id set changed since last notice (~/.cache/cfn-mailbox/notified-<session>); notice = one header line + bodies of NEW ids only; Stop blocks once per id set; SessionStart (incl. compact) clears the notified state so unread mail is re-announced once after compaction | mailbox:notice-delta | - | tests/test-cfn-mailbox-hooks.sh "same unread set not re-announced", "Stop blocks once" | bash tests/test-cfn-mailbox-hooks.sh | both cases pass, existing cases pass |
| 2 | /home/masha/projects/claude-flow-novice/.claude/vendor/cfn-mailbox/skills/cfn-mailbox/mailbox.sh | kind 'info' accepted as alias of fyi; 'reply' without --reply-to prints the newest unread id as a ready command; ambiguous reply-tracker id error lists candidates | mailbox:cli-forgiving | - | tests/test-cfn-mailbox.sh "info alias", "reply hint" | bash tests/test-cfn-mailbox.sh | passes |
| 3 | /home/masha/projects/claude-flow-novice/.claude/vendor/cfn-mailbox/skills/cfn-mailbox/SKILL.md | cut to <=5,000 chars quick reference; detail moved to skills/cfn-mailbox/REFERENCE.md | mailbox:skill-slim | - | test asserts wc -c SKILL.md <= 5000 | `wc -c < skills/cfn-mailbox/SKILL.md | awk '$1<=5000{exit 0}{exit 1}'` | exits 0 |
| 4 | /home/masha/projects/claude-flow-novice/.claude/vendor/cfn-mailbox (submodule pointer) | bump pointer in CFN after cfn-mailbox main is pushed | mailbox:bumped | mailbox:notice-delta,mailbox:cli-forgiving,mailbox:skill-slim | - | git -C /home/masha/projects/claude-flow-novice submodule status | pointer = cfn-mailbox origin/main |

## Phase 3: Worker lane context diet
| # | File (full path) | Change (exact: function name, typed signature, or config key) | Produces | Consumes | Failing test | Verify command (exits 0/1) | Done predicate |
|---|---|---|---|---|---|---|---|
| 1 | /home/masha/projects/claude-flow-novice/.claude/cfn-config/worker-settings.json | new: skillOverrides "off" for every skill except allowlist (cfn-mailbox, cfn-tmux-agents, cfn-vps, decision-log, cfn-tasks, cfn-agent-status, cfn-careful); disableClaudeAiConnectors true; permissions.deny Agent(<unused types>) kept only if step 3 shows the listing shrinks | worker:settings | - | tests/test-worker-settings.sh (json valid, allowlist present) | bash tests/test-worker-settings.sh | passes |
| 2 | /home/masha/projects/claude-flow-novice/.claude/cfn-config/engines.env and .claude/skills/cfn-fleet/templates/engines.env | claude-sub and claude-haiku rows add --settings $HOME/.claude/cfn-config/worker-settings.json --strict-mcp-config | worker:engine-rows | worker:settings | tests/test-agents.sh engines row asserts flags | bash .claude/skills/cfn-tmux-agents/tests/test-agents.sh | new asserts pass, no new failures vs baseline |
| 3 | /tmp measurement only | fresh claude -p --output-format json "reply ok" with and without the worker flags; record first-turn input+cache tokens | worker:measured | worker:engine-rows | - | `test $(cat /tmp/worker-ctx-saving) -ge 10000` | saving >= 10K tokens |

## Phase 4: Catalog pruning
| # | File (full path) | Change (exact: function name, typed signature, or config key) | Produces | Consumes | Failing test | Verify command (exits 0/1) | Done predicate |
|---|---|---|---|---|---|---|---|
| 1 | /home/masha/projects/claude-flow-novice/.claude/agents/cfn-dev-team/** -> .claude/agents-archive/ | git mv each agent type with 0 spawns in transcripts (desktop + gg, 30 days) AND 0 agent: rows in ~/.claude/cfn-data/skill-usage.sqlite skill_usage (since 10-28) AND no git grep caller (open plans count as callers); list written to the commit body | catalog:agents-archived | - | - | `bash tests/test-agents-referenced.sh` (new: every subagent_type named in repo files exists) | passes |
| 2 | /home/masha/.claude/settings.json (user scope, backup first) | skillOverrides "user-invocable-only" for skills with 0 model invocations whose callers are slash commands or scripts only; megaplan phase skills excluded (Skill-tool callers) | catalog:skills-hidden | - | - | `jq -e '.skillOverrides|length>0' ~/.claude/settings.json` | exits 0, slash commands still listed |
| 3 | /home/masha/.claude/projects/-home-masha-projects-MDTWII/memory/MEMORY.md | handled in Phase 8 brief (MDTWII master owns it) | - | - | - | - | - |

## Phase 5: Sonnet-first model policy
| # | File (full path) | Change (exact: function name, typed signature, or config key) | Produces | Consumes | Failing test | Verify command (exits 0/1) | Done predicate |
|---|---|---|---|---|---|---|---|
| 1 | /home/masha/projects/claude-flow-novice/.claude/global/references/worker-brief.md | new template: goal, files, steps, failing test, verify command, out of scope, done predicate, "Why <model>:" line for non-Sonnet | policy:brief-template | - | - | test -s .claude/global/references/worker-brief.md | exists |
| 2 | /home/masha/projects/claude-flow-novice/.claude/global/layers/main-chat.md | Agent Usage: Sonnet default for build, research, test and diff review given a worker brief; Opus only for planning, architecture, plan review, final review of risky changes; Haiku mechanical; link worker-brief.md | policy:layer | policy:brief-template | - | grep -q worker-brief.md .claude/global/layers/main-chat.md | exits 0 |
| 3 | /home/masha/projects/claude-flow-novice/.claude/hooks/cfn-spawn-depth-guard.sh | rule 4: model opus/fable without a "Why <model>:" line in the prompt -> warn (CFN_MODEL_JUSTIFY=warn default, deny optional); also confirm REPL-dispatched Agent calls hit the guard | policy:guard | - | new cases in tests/test-spawn-model-choice.sh "opus without why warns", "sonnet passes" | bash tests/test-spawn-model-choice.sh | passes |

## Phase 6: Harness audit, host drift, lane closing
| # | File (full path) | Change (exact: function name, typed signature, or config key) | Produces | Consumes | Failing test | Verify command (exits 0/1) | Done predicate |
|---|---|---|---|---|---|---|---|
| 1 | /home/masha/projects/claude-flow-novice/.claude/skills/cfn-harness-audit/{SKILL.md,audit.py,drift.sh} | audit.py = scan used today (per-project injector sizes, skill/agent use incl. path calls, top tool errors, guard hits, model mix; --host ssh alias); drift.sh = checkout behind origin, ~/.claude/CLAUDE.md is a symlink, every registered hook file exists and is not marked retired, rtk present when rtk hook wired; prints missing=[...] unexpected=[...] | audit:skill | - | tests/test-harness-audit.sh on fixture jsonl + fake host dir | bash .claude/skills/cfn-harness-audit/tests/test-harness-audit.sh | passes, exit 2 on zero rows |
| 2 | /home/masha/projects/claude-flow-novice/.claude/skills/cfn-schedule registry entry | weekly Monday run, desktop + vps, mails the report to the CFN master | audit:scheduled | audit:skill | - | .claude/skills/cfn-schedule/cli/cfn-schedule check | entry listed, dry-run ok |
| 3 | /home/masha/projects/claude-flow-novice/.claude/skills/cfn-agent-status/lib/status.sh | check sweep: lane in state done or waiting > 30 min -> one deduped mail to owner "close or answer"; waiting lanes include their question text | status:close-nudge | - | new case in tests/test-cfn-agent-status.sh "done lane nudged once" | bash tests/test-cfn-agent-status.sh | passes |

## Phase 7: gg server repair (ops over ssh, after Phases 1-6 are on origin/main)
| # | File (full path) | Change (exact: function name, typed signature, or config key) | Produces | Consumes | Failing test | Verify command (exits 0/1) | Done predicate |
|---|---|---|---|---|---|---|---|
| 1 | vps:~/Projects/claude-flow-novice-src | git pull --ff-only (stash nothing; stop and report if not ff) | gg:synced | hooks:night-once,mailbox:bumped,worker:engine-rows,policy:guard,audit:skill | - | ssh vps git -C ~/Projects/claude-flow-novice-src status -sb | not behind |
| 2 | vps:~/.claude/CLAUDE.md, vps:~/.claude/settings.json | back up CLAUDE.md; replace with symlink via link-global-config.sh (codesearch gate already unwired and role layer already wired there: verified); rtk binary missing there, covered by Phase 1 step 3 | gg:wired | gg:synced | - | ssh vps bash ~/Projects/claude-flow-novice-src/.claude/skills/cfn-harness-audit/drift.sh | missing=[] unexpected=[] |

## Phase 8: Briefs to MDTWII master and gg-desk (mail, no direct edits)
| # | File (full path) | Change (exact: function name, typed signature, or config key) | Produces | Consumes | Failing test | Verify command (exits 0/1) | Done predicate |
|---|---|---|---|---|---|---|---|
| 1 | /mnt/wsl/art/trials/harness-trim-2026-12-10/BRIEF_MDTWII.md | landing-gate.sh notice only when the Bash command contains "git push"; planning/fleet-main/engines.env claude rows add CFN_ROLE=worker + worker-settings flags; builders default claude-sub (Sonnet) with worker briefs, Opus for plan/review; MEMORY.md index cut to <=8K chars | brief:mdtwii | worker:engine-rows,policy:brief-template | - | test -s /mnt/wsl/art/trials/harness-trim-2026-12-10/BRIEF_MDTWII.md | mailed, reply received |
| 2 | vps:/tmp/harness-trim/BRIEF_GG.md | same Sonnet-first + worker-brief rule for gg-desk spawns; adopt worker-settings for gg lanes | brief:gg | gg:wired | - | test -s brief | mailed |

## Success Criteria
- `bash tests/test-night-mode.sh && bash tests/test-shell-status.sh && bash tests/test-rtk-rewrite.sh && bash tests/test-spawn-model-choice.sh && bash tests/test-cfn-agent-status.sh` exit 0
- `bash .claude/vendor/cfn-mailbox/tests/run-all.sh` exit 0
- Worker first-turn context drops by >= 10K tokens (Phase 3 step 3 file)
- `bash .claude/skills/cfn-harness-audit/tests/test-harness-audit.sh` exit 0
- `ssh vps bash ~/Projects/claude-flow-novice-src/.claude/skills/cfn-harness-audit/drift.sh` prints missing=[] unexpected=[]
- The test scripts CI runs (.github/workflows/ci.yml) plus every touched test, output teed to /tmp/test-claude-flow-novice-<epoch>.txt, show no new failures vs a baseline run taken before Phase 1; CI green on main before push
- `bash $HOME/.claude/skills/cfn-wiki/...` wiki sync regenerates readme/feature-status.md and readme/state-machines.md in one follow-up commit after all phases land (wiki owns the readme surface)
- Follow-up audit run 7 days after landing shows mailbox + night-mode injected characters down >= 70% for MDTWII

## Risks
- Live lanes read ~/.claude/skills and hooks directly, so changes are built in worktrees and fast-forwarded only after tests pass.
- Hiding a skill the model needs breaks that flow quietly, so the hidden list excludes anything called through the Skill tool.
