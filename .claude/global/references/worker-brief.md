# Worker brief template

Use this for every spawn or worker lane. A brief this specific is what lets Sonnet do build, research, test and diff-review work safely. Keep it under about 2KB; put long context in a file and give the path.

```
Goal: one sentence, the end state, not the method.
Files: exact paths the worker may read and edit. Nothing else.
Steps: numbered, one action each, in order. Name functions and config keys.
Failing test: the test to write or run first, and the failure it must show before the fix.
Verify command: one command that exits 0 on success, e.g. bash tests/test-x.sh
Out of scope: what the worker must not touch. Extra findings go in the report, not in edits.
Done predicate: a check a stranger could run, e.g. "verify command exits 0 and git diff --numstat lists only the Files above".
Report format: branch, commit sha, files changed, each command run with pass/fail, anything skipped or stubbed.
Why <model>: (only when the model is not Sonnet or Haiku) one line on why a cheaper model is not enough.
You are a leaf agent. Do not spawn subagents; do the work yourself.
```

## Rules
- Goal, Files, Verify command, Done predicate and Report format are required. A brief missing one is not ready to send.
- Failing test is required for code changes. Research and doc briefs write "none" and say what proves the result instead (paths, line numbers, quotes).
- Steps are concrete enough that a worker who has not seen this chat cannot guess wrong. If you cannot write them, the work is planning, not building: do it yourself or use Opus.
- The "Why opus:" or "Why fable:" line must start the line (leading spaces, bold and any case are fine; a mid-line "Why opus:" does not count). `cfn-spawn-depth-guard.sh` rule 4 warns when it is missing (`CFN_MODEL_JUSTIFY=deny` blocks, `=off` silences).

## Which model
- Sonnet: build, research, tests, diff review, given a brief that follows this template.
- Haiku: mechanical edits, lookups, formatting.
- Opus or fable: planning, architecture, plan review, final review of a risky change. Needs a Why line.

## Example
```
Goal: rtk-rewrite hook skips commands that start with "cd /tmp".
Files: .claude/hooks/rtk-rewrite.sh, tests/test-rtk-rewrite.sh
Steps: 1. Add a case to the test. 2. Run it, see it fail. 3. Add the skip in rtk-rewrite.sh. 4. Run the test again.
Failing test: tests/test-rtk-rewrite.sh case "cd tmp skipped" fails with "rewritten".
Verify command: bash tests/test-rtk-rewrite.sh
Out of scope: other hooks, settings.json.
Done predicate: verify command exits 0; git diff --numstat lists only the two Files.
Report format: files changed, command + pass/fail, skipped items.
You are a leaf agent. Do not spawn subagents; do the work yourself.
```
