# Codex Delegation

Load this before any Codex call. Codex is available ONLY in projects whose own CLAUDE.md
contains a literal `codex=true` line. In every other project, never call codex.

Subscription-billed: keep `OPENAI_API_KEY` unset, or calls silently bill the API instead.

Codex runs through the `codex exec` CLI (driven by the `codex-exec` skill). The
`codex mcp-server` entry point was removed in codex-cli 0.156.1; never reference
`mcp__codex__*` tools.

## What to delegate

- Read-heavy sweeps: grep forests, log dumps, schema dumps.
- Mechanical implementation of a plan part that is already fully specified.
- Second-opinion review of a diff.

Never delegate: planning, decisions, anything touching credentials.

## Call shape

- Always pass `-C <abs repo path>` (working directory) and `-s read-only` for research
  and review or `-s workspace-write` for implementation. `codex exec` is
  non-interactive by design, so there is no approval prompt to suppress.
- Bound what enters your context: `-o <file>` writes only the agent's final message to
  a file. Read that file; do not parse raw stdout (it echoes the whole session). Add
  `--json` when you need the full JSONL event stream, or `--output-schema <file>` when
  the final answer must be structured.
- Bound every prompt's reply too ("under N words", "path:line list only"). Max reasoning
  effort makes the answer better, not shorter, so the bound stays regardless of effort.
- Follow-ups go through `codex exec resume <session-id> "<prompt>"` (or `--last` to
  resume the newest recorded session), so the accumulated context stays on the Codex side.
- Parallel fan-out: exec is just processes. Run N background `codex exec` jobs with one
  `-o` file each; nothing serializes them.
- Verify it actually ran: `/codex-hud:usage-today` deltas, or `pstree -p <claude-pid>`
  showing a codex child.

## Which model, and at what effort

Use only these four slugs (user, 2026-12-09): `gpt-6.2-astra`, `gpt-6.2-sol`,
`gpt-6.1-terra`, `gpt-6-luna`. Anything else (`gpt-5.5-codex`, `gpt-6.2-terra`, older
`gpt-6-sol`) was refused on 2026-12-09 with "not supported when using Codex with a ChatGPT
account". Fleet and tmux lane start scripts must pass one of these four.

Each has a role, split by task shape (user, 2026-09-03: "when using codex, use luna max for
most requests, sol high for problem solving"). Live slugs per `~/.codex/models_cache.json`
(checked 2026-11-17, codex-cli 0.170.0): `gpt-6-luna`, `gpt-6.2-sol`, `gpt-6.2-astra`, `gpt-6.1-terra`.
Both 6.2 slugs answered a live `codex exec` on the ChatGPT subscription 2026-11-17.

- **Most requests: `gpt-6-luna` at `model_reasoning_effort: "max"`.** Read-heavy sweeps,
  mechanical implementation of a specified plan, second-opinion review.
- **Problem solving: `gpt-6.2-sol` at `model_reasoning_effort: "high"`.** Root-cause hunts,
  a failure nobody has explained yet, a design fork with no obvious answer.
- **Mid-tier: `gpt-6.1-terra`, roughly Claude Sonnet level (user, 2026-11-18).** Routine
  coding and checks where Codex is wanted but luna max is more than the job needs; the
  Codex counterpart of a `sonnet` subagent. Its effort defaults to `low` (ladder low to
  `ultra`), so always set `model_reasoning_effort`. Live-tested 2026-11-18.
- **Complex tasks: `gpt-6.2-astra` (user, 2026-12-09).** Planning and carrying out a
  complex, changing project, or an open-ended problem that needs trade-offs weighed and
  assumptions tested. Use `medium` for complex projects, `xhigh` for open-ended problems.

OpenAI's own guide (pasted by the user, 2026-12-09; "Extra high" is `xhigh`):

| Model and effort | Fits |
| --- | --- |
| `gpt-6-luna` low | Small edits and field extraction when the expected result is clear |
| `gpt-6-luna` xhigh | Finding updates across apps, prioritising follow-ups, problems with clear constraints |
| `gpt-6.1-terra` medium | Desktop apps, record updates, focused fixes you can verify |
| `gpt-6.2-sol` medium | Bugs and features in an existing codebase, drafting documents for review |
| `gpt-6.2-sol` xhigh | Multistep tasks that need testing and revision along the way |
| `gpt-6.2-astra` low | Turning a clear brief into polished, ready-to-use work |
| `gpt-6.2-astra` medium | Planning and carrying out complex projects, adjusting as new information comes in |
| `gpt-6.2-astra` xhigh | Open-ended problems that need trade-offs weighed and assumptions tested |

Set both fields on every call. Both gpt-6 models default to `medium` and support the full
ladder (low, medium, high, xhigh, max per the cache file), so leaving effort unset
silently downgrades a delegation meant for hard work. `max` is a real level, not a
synonym the CLI ignores.

CLI form:

```bash
codex exec -m gpt-6-luna -c model_reasoning_effort="max" \
  --sandbox read-only -C <abs repo path> -o /tmp/codex-answer.md "<prompt>"
```

Flags verified against codex-cli 0.156.1 `--help` on 2026-09-24. `--strict-config`
accepted `model_reasoning_effort` and reported `reasoning effort: max` in the session
header (measured 2026-09-02).

## Two model-id traps

**gpt-6-* models need codex-cli 0.156+.** On 0.153.4, `-m gpt-6-luna` warns "Model metadata ... not found" then 400s with "not supported when using Codex with a ChatGPT account", the same misleading refusal as a short name. Measured 2026-09-24: `npx -y @openai/codex@0.156.1 exec -m gpt-6-luna` works. Fleet runs can point the per-run engines.env codex bin at a wrapper that execs that npx line instead of upgrading the global install. Global install upgraded to 0.156.1 on 2026-09-24, so the wrapper is no longer needed on this machine.

Measured 2026-09-04.

**The raw platform API does not take `max`.** `/v1/chat/completions` rejects
`reasoning_effort: "max"` (measured 2026-09 on the older `gpt-5.6-luna`, not re-checked on
`gpt-6-luna`) with `unsupported_value` ("Supported values are:
'none', 'low', 'medium', 'high', and 'xhigh'"). Codex's `max` maps to `xhigh` on the raw
API.

**A short model name gives a misleading refusal.** Always use the full slug. `luna` alone
404s on the platform API, and through the Codex CLI the same short name answers HTTP 400
`The 'luna' model is not supported when using Codex with a ChatGPT account`. That reads as
a subscription-tier refusal and is not one: it is the generic unknown-or-unentitled-slug
message, and the retired `gpt-5.2-codex` draws the identical line. Never conclude from it
that a model is unavailable to the account. Misread that way on 2026-09-04, and two audits
ran on the default model as a result. Check `~/.codex/models_cache.json` for the live slug
list before substituting anything.

## Scripted-agent pitfalls
- Bound individual command time separately from the agent's total task time. Long queue waits can outlive a tool command; verify the job itself completed, not a wrapper's detached done marker.
- The recorded harness cut commands near 196 seconds; treat that as version-specific diagnosis, not a permanent Codex limit. Read current local CLI help before relying on timeout/resume flags.
- For the observed resume interface, run from the intended session folder and set sandbox mode explicitly; do not assume initial-call -C/-s options exist on resume.
- With claude -p, pass prompts on stdin when --allowedTools accepts a list, or that list may consume the positional prompt. User settings/hooks can steer a scripted trial; record inherited settings and authorized billing mode.
- Run fair agent trials in the daytime when inherited night-mode hooks steer a scripted trial. Do not use a bare/API-key workaround to suppress hooks: it changes billing, and dropping user settings also drops the Bash sandbox. Preserve the authorized billing mode and required sandbox/authority boundaries.
