# Review: harness-trim (cfn-plan-review, 2026-12-10)

## Assumptions verified
| # | Assumption | Verify command (executed) | Evidence | Verdict |
|---|---|---|---|---|
| 1 | Worker settings cut real context | claude -p --model haiku --output-format json "reply ok", with and without --strict-mcp-config + disableClaudeAiConnectors + 5 skills off | 53,427 vs 40,111 tokens | VERIFIED |
| 2 | Named test files exist | test -e on each | test-night-mode-inject, test-shell-status, test-rtk-rewrite, test-spawn-depth-guard, run-all.sh MISSING | FAILED, fixed: use test-night-mode.sh, test-spawn-model-choice.sh, test-cfn-agent-status.sh; new files for shell-status and rtk |
| 3 | gg wires the codesearch gate | grep -c codesearch-gate in gg settings.json, settings.local.json, gg project settings | 0 | FAILED, step dropped |
| 4 | gg lacks the role layer | grep -c role-layer gg settings.json | 1 | FAILED, step dropped |
| 5 | rtk on gg | command -v rtk | NO_RTK; rtk-rewrite.sh present | VERIFIED gap |
| 6 | cfn-schedule entry point | ls .claude/skills/cfn-schedule | cli/cfn-schedule (check, inventory, install) | fixed |
| 7 | skillOverrides covers plugin skills | docs | no (enabledPlugins only) | NOTE |

## Blast radius
- Covered: every hook, mailbox CLI, engine rows, the agent catalog and skill visibility.
- Safe: skills that are hidden but still called by scripts (scripts don't use the listing).
- Gaps closed in the plan:
  - Re-announce mail after compaction.
  - Re-emit shell status after 30 minutes.

## Edge cases
- A deduped mail notice disappears after compaction. SessionStart clears the notified state.
- Same session across resume: the state is keyed by session_id, and SessionStart re-fires on resume.
- A worker needs a hidden skill: allowlist plus a slash command still work; script calls are unaffected.

## Alpha readiness
| Area | Status | Notes |
|---|---|---|
| test | PASS | every step names a failing test or a measured check |
| security | N/A | no tables, no handlers; no secrets touched |
| backend | PASS | hooks fail open on errors |
| architect | PASS | undo = revert per-phase commit; settings backed up |
| consistency | PASS | wiki sync commit for readme docs |

## Open items
- DEFERRED: CFN_MODEL_JUSTIFY=warn. Switch to deny if the Opus share does not drop by the next weekly audit.
- DEFERRED: shell-status re-emit interval of 30 minutes.

## Findings
1. GAP (fixed): wrong test paths.
2. GAP (fixed): post-compaction re-announce.
3. GAP (fixed): wiki-owned docs need a sync commit.
4. NOTE: agent archiving also requires zero skill-usage.sqlite rows since Oct 28.
5. NOTE: two gg steps dropped as already done.
