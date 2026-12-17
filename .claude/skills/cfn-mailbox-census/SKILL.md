---
name: cfn-mailbox-census
description: Measure who is calling the hosted mail Redis (Upstash), how often and how much they download, with per-day call, cost and bandwidth estimates; plus which lanes mailed whom and which lanes own themselves. Use when Upstash usage or the bill jumps, to check that a mail fix worked, or to watch mail traffic for an hour.
---

# cfn-mailbox-census

Answers "why did Upstash usage go up?" in one command, by watching the redis-cli
processes the mailbox starts on this machine and naming the script behind each one.

## Usage

```bash
CEN=$HOME/.claude/skills/cfn-mailbox-census/census.sh
"$CEN" sample            # 60 s sample: calls/min, KB/min, calls/day, $/month, GB/day, top callers
"$CEN" sample 30 --json  # raw census for scripts
"$CEN" watch --every 600 --count 7 --log /tmp/census.log   # an hour, one line per 10 min
"$CEN" lanes --hours 8   # lane owners and mail outcomes; SELF = lane owns itself
```

For an hour-long watch, start it in the background and end the turn; read the log after.

## Outputs

- `sample`: totals, estimates and the 15 heaviest callers (`calls net_KB caller | command key`).
  When the top caller downloads over 512 KB, its full parent chain is printed: that is
  the script to fix.
- `watch`: one line per sample: Pacific time, calls/min, net KB/min, top 3 callers.
- `lanes`: event count, mail outcomes (`sent`, `dup`, `self`, `no-address`, ...), each
  lane with its owner.
- Exit codes: 0 ok, 2 nothing observed (no calls, no events file or no events in the
  window; the population is named), 64 usage.

## How it measures

- `lib/trace.py` scans `/proc` every 15 ms for new `redis-cli` processes, reads each
  one's command and parent chain, and its `rchar` (bytes read) until it exits.
- Every call reads ~210 KB of libraries and certificates at start-up. Net download
  subtracts the smallest call in the sample per call, so it is the reply size.
- Callers: `watcher` (mailbox-watch.sh), `hook:` (cfn-mailbox-hook), `mailbox.sh <cmd>`,
  else the first named script in the chain.
- Only this machine: run it on each server (ssh) for a full picture.

## Inputs

- `CFN_CENSUS_PRICE_PER_100K`: USD per 100,000 commands (default 0.20, Upstash pay-as-you-go).
- `CFN_CENSUS_EVENTS`: cfn-agent-status events file (default `~/.cache/cfn-agent-status/events.jsonl`).
- `CFN_CENSUS_CLI_MATCH`: regex; count only redis-cli calls whose command line matches (tests).

## Limits

- Calls shorter than one scan (15 ms) are missed; Upstash round trips are longer.
- Linux procfs only (WSL2, the servers). Not macOS.
- Read-only: needs no Redis credentials and changes nothing.

## Tests

`tests/test-cfn-mailbox-census.sh` (fake redis-cli, no network).
