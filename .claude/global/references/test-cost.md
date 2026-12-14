# Test Cost: Time, CPU, Memory and Disk

Load when writing tests, reviewing tests, or when a suite gets slower. Rule: `~/.claude/rules/code-quality.md` (Checks, Tests and Scripted Edits).

## Why
- MDTWII 2026-12: Rust tests rebuilt a whole scenario (map, campaign, battle) in every test instead of once per binary. Three slow binaries cost about 10,000 CPU-seconds per gate. Deleting tests would have saved almost nothing; sharing the setup did.
- Fixing speed after the fact means a dedicated speed round per slow binary. Designing for it at the first build costs minutes.

## Share expensive setup
| Stack | Build once | Per test |
|---|---|---|
| Rust | `static FIXTURE: OnceLock<T>` (or `LazyLock`) per test binary | `.clone()` when the test mutates; borrow when it reads |
| Python / pytest | `@pytest.fixture(scope="module")` or `"session"` | function-scoped fixture that copies, only if mutated |
| JS / vitest, jest | `beforeAll` | `structuredClone` in `beforeEach` only if mutated |
| Bash tests | build fixture dir once at the top of the file | `cp -r` into a per-case temp dir only if the case writes |
| Database | one schema + seed per run, each test in a rolled-back transaction | rows scoped to test-created ids (see test-db-safety.md) |

Do not share when: the test changes the fixture in place and cannot clone it cheaply, the test proves a cold-start or setup path, or order-dependence would hide a bug. Then rebuild, and keep that setup as small as possible.

## Keep inputs small
- Smallest map, turn count, row count or seed set that still proves the property.
- One seed per behaviour; a second seed needs a different branch to justify it.
- Property and golden tests: pin the case count; never grow it to "be safe".

## Report the slowest tests every run
| Stack | Flag |
|---|---|
| Rust (nextest) | `cargo nextest run --slow-timeout 30s` marks SLOW; `--final-status-level slow` lists them |
| Rust (cargo test) | wall time per binary from the `Running ...` / `finished in` lines; `cargo test -- -Z unstable-options --report-time` on nightly |
| pytest | `--durations=10` |
| vitest | `--reporter=verbose` plus `slowTestThreshold` in config |
| jest | `--verbose`; slow tests flagged over `slowTestThreshold` |
| Bash | `time` each case, or `SECONDS` before/after, print the top 5 |
The test report lists the top 5. A new or changed test in that list, or over 60 s, gets one line saying why it cannot be smaller.

## Memory and disk
- One build target per checkout or lane; never a shared cargo target across concurrent lanes, never per-test compiles.
- Tests write only under their own temp dir and remove it (guarded rm: check the variable is set and under /tmp).
- Large generated fixtures (renders, saves, captures) are built once, cached under a gitignored path, and keyed by input hash.
- Parallelism: cap test threads to the host budget (WSL desktop: memory monitor kills runaway runners).

## Reviewers
- Ask of every new test: does it redo expensive setup another test already built? Is the input the smallest that proves it? Did it land in the slowest-5?
- Flag as WARNING with the fix (share via OnceLock / module fixture / beforeAll), never as a reason to drop the check.
