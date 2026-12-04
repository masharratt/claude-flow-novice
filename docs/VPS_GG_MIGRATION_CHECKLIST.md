# gg VPS move checklist (Contabo `vps` -> new provider)

Started 2026-12-03. The old box (`vps`, tailnet `vps`, Contabo host `vmi3647654`) went silent at
~19:20Z on 2026-12-03: no tailnet, no ping, no ssh, while Contabo showed no alert. Symptoms before
it went quiet (minutes of slower and slower commands) point to a hang, not a network or disk loss.

Never put credentials, IPs or tokens in this file (public repo). Creds for the new box go in the
CFN `.env` under a new `VPS_GG_*` prefix, like `VPS_PERSONAL_*`.

## Target layout (decided 2026-12-03, provider still open)

Measured on the old box: Claude sessions use 0-4% of a core and 0.4-1.2 GB each; the load came
from local Supabase stacks (9-11 containers each, all day), parallel pre-push checks, test runs
and the code-search indexer. So the dev box is sized for memory, and heavy runs go elsewhere.

| Box | Size | Runs | Est. cost |
|---|---|---|---|
| n8n box | 2-4 vCPU, 4-8 GB | n8n + its Postgres, caddy, openwa, voice line | ~$10-30/mo (small plans not yet priced) |
| Dev box | 8 dedicated vCPU, 32 GB (e.g. Hetzner CCX33, US West) | gg-desk, lanes, main Supabase stack | ~$175/mo incl. ~200 GB volume |
| Burst | resize dev box to 16 vCPU / 64 GB (CPU+RAM only, so it can shrink back) | heavy parallel weeks | ~EUR 0.38/h while resized |
| CI | GitHub-hosted runners | full test suite, typecheck, build on push/PR | see below |

Rules for the dev box:
- [ ] At most 2 Supabase stacks at once (main + one lane); lane stacks with `[analytics] enabled = false`.
- [ ] Pre-push gates run only fast checks (lint of changed files, unit tests); the full suite runs
      on GitHub. Cap concurrent pre-push runs across lanes.
- [ ] Code search stays off.

### CI on GitHub (checked 2026-12-03)

- gg-all-projects already has CI (`ci.yml`, `curve26.yml`, `pr-checks.yml`, `uptime.yml`), but
  it is barely used: 73 runs and ~29 billable minutes from 2026-11-13 to 2026-12-03 (most jobs
  skip). The real testing happened in local pre-push gates on the VPS.
- Price: Linux 2-core hosted runner $0.006/min since the 2026-01-01 cut; private repos get the
  plan's free quota first (Free 2,000 min/mo, Pro 3,000; gg-michael's plan not visible to us).
- Estimate (unmeasured: time one full suite on a runner first): 10 pushes/day x 15 min = ~4,500
  min/mo, ~$15/mo after the free quota; even 3x that is under $60/mo.
- Catch: `test:db` needs a database. Run Supabase/Postgres in the job (Docker service) or keep the
  DB suite on the dev box. Integration tests need their secrets added as repo secrets.
- Catch: feedback is slower (minutes per push). Lanes should push and keep working, not wait.
- Alternative: a self-hosted runner on the burst-sized dev box (no per-minute fee today; GitHub
  postponed its planned $0.002/min self-hosted charge).
- [ ] Time one full `pnpm test` + typecheck + build on a GitHub runner; record minutes here.
- [ ] Move the full suite into `ci.yml` on push to lane branches; trim the pre-push gate.
- Self-hosted runner on the dev box: dropped. It is not throwaway, so code it runs would persist
  there and see everything on the box (GitHub advises against it for untrusted code).

### Security: the dev box is the blast zone (required before go-live, decided 2026-12-03)

Goal: if malicious code runs (a bad npm package, a poisoned dependency, generated code), it lands
on the dev box and stops there, never reaching Michael's computers, live services or his accounts.

- [ ] **1. Dev box cannot reach personal devices.** Tailscale ACL: tag the dev box (`tag:dev`),
      allow desktop/laptop -> `tag:dev` (ssh, dev ports), and no rule from `tag:dev` to personal
      devices or to the n8n box except what n8n needs to call (if anything). Test from the dev box:
      ssh/ping to the desktop must fail. Also check `vps_personal` gets the same treatment.
- [ ] **2. No production secrets on the dev box.** Production credentials live on the n8n box or in
      deploy-platform settings (Vercel/Fly/Supabase). Dev `.env` files hold test or scoped,
      low-privilege keys only. Inventory every `.env` copied in section 4 against this rule.
- [ ] **3. Narrow GitHub access.** The dev box pushes with per-repo deploy keys (write) or a
      fine-grained token limited to the gg repos, never a key for the whole account.
- [ ] **4. Locked-down CI.** Every workflow sets `permissions: contents: read` unless a job needs
      more; test jobs get test-only secrets; third-party actions pinned by commit; no
      `pull_request_target` on untrusted code.
- [ ] **5. n8n on its own box** (see layout), holding the live workflow credentials; the dev box
      gets no ssh or database access to it.
- [ ] Also: the mailbox login on the dev box is its own host login (already the pattern), and the
      Claude/Codex logins there are treated as exposed if the box is ever compromised.

## Off-site backups in place (2026-12-03)

- Disk copy of the old box: `~/backups/vps-gg-2026-12-04/` on the desktop (settings, keys, env files,
  n8n pg_dumpall + volumes, openwa data, compose dirs, chat logs, local-only branches bundle,
  uncommitted lane files, unpushed-work list). Holds every secret the box had; desktop only.
- Nightly repo backup: `.claude/cfn-scripts/repo-backup/gg-repo-backup.sh`, desktop cron 02:17,
  gg-all-projects (all branches) as one bundle to Google Drive through rclone crypt
  (`gg-backup-crypt:gg-repo-backups`, Drive login scope drive.file), 30 days kept. Unlock phrase
  must live in 1Password. Restore: `rclone copy gg-backup-crypt:gg-repo-backups/<file> .` then
  `git clone <file>`. If the desktop stops being on overnight, move the job to the gg box.

## 0. Get at the old disk (blocks sections 3-5)

- [ ] Contabo panel: open the VNC console, note what the screen shows (OOM, kernel panic, login).
- [ ] Ask Contabo whether a snapshot or backup of this VPS exists. Take one now if the panel allows.
- [ ] Restart from the panel. If it boots: copy over tailscale (section 3).
- [ ] If it does not boot: Contabo rescue system, mount the disk read-only, copy from there.
- [ ] Do not cancel or reinstall the Contabo VPS until section 6 is signed off.

Note: the desktop cannot ssh public IPs on port 22 (Windows rule `cfn-ssh-egress-block`), so copy
via tailscale, or pull from the new box / `vps_personal`.

## 1. New box: base setup (does not need the old disk)

Same recipe as `vps_personal` (2026-11-05):

- [ ] Ubuntu 24.04, user `michael`, key-only ssh, root login off, ufw deny-in, fail2ban,
      unattended-upgrades.
- [ ] tailscale up; pick the tailnet name. Reusing `vps` means renaming or removing the dead node
      first, then the `Host vps` ssh alias keeps working.
- [ ] Desktop: new key in `~/.ssh/`, `Host` entry in `~/.ssh/config`.
- [ ] Toolchain: nvm + node, pnpm, cargo, rootless docker (the old box ran rootless:
      `DOCKER_HOST=unix:///run/user/<uid>/docker.sock`), jq, redis-cli (TLS), tmux, socat, claude,
      codex.
- [ ] If IPv6 egress is flaky, prefer IPv4 in `/etc/gai.conf` (vps_personal needed it).

## 2. New box: shared setup from GitHub (does not need the old disk)

- [ ] Clone CFN to `~/Projects/claude-flow-novice-src` with submodules
      (`.claude/vendor/cfn-mailbox`).
- [ ] `.claude/cfn-scripts/link-global-config.sh` then `--check`: links skills, hooks, agents,
      global CLAUDE.md, references, statusline.
- [ ] Mailbox: run `install.sh`, create a new mailbox login for this host (admin, desktop
      `~/.config/cfn-mailbox/admin.env`), write `~/.config/cfn-mailbox/env` mode 600, check
      `claude plugin list` shows `cfn-mailbox-listener` loaded.
- [ ] Clone `gg-all-projects` and the other gg repos the lanes used.
- [ ] Night-mode push allow list `.claude/night-mode-push-allow` per project, if used there.

## 3. Copy from the old disk: machine settings

- [ ] `~/.claude/settings.json` and `settings.local.json`. Diff against the desktop copy. Move the
      API key that sat in plain text there into a safer place instead of copying it as is.
- [ ] `~/.claude/projects/` (chat logs, only if old sessions should be resumable; large).
- [ ] `~/.config/cfn-mailbox/` (do not reuse the old login; make a new one, section 2).
- [ ] `crontab -l` (code-search lines were already disabled 2026-12-01; keep them off).
- [ ] `~/.config/systemd/user/` units and timers, `~/.tmux.conf`, `~/.bashrc` / `~/.profile`
      additions, `~/.gitconfig`, `~/.ssh/config` + deploy keys (GitHub keys: re-add on GitHub).
- [ ] `~/bin`, `~/.local/bin` scripts not in any repo (for example `mdtwii-cache-clean.sh`).
- [ ] Codex config `~/.codex/` (re-login is cleaner than copying tokens).

## 4. Copy from the old disk: project secrets and unpushed work

- [ ] Every project `.env` / `.env.local` (gg-all-projects and each service below).
- [ ] For each repo and each lane worktree: `git status` and `git log @{u}..` to list unpushed
      commits and uncommitted files. Push what is wanted from the old box, or copy the worktree.
- [ ] `~/fleet-repos/` and lane worktrees; lane briefs and handoff files in fleet run dirs.

## 5. Copy from the old disk: running services and their data

Each: stop on the old box first if it is up, copy the data volume, start on the new box, check it.

- [ ] n8n, to its own small box (`n8n-n8n-1`, `n8n-db-1`, `n8n-caddy-1`, runners, runner relay): database volume,
      encryption key in its env, caddy certs, the public hostname's DNS record.
- [ ] openwa (`openwa-api`), on the n8n box: session data so WhatsApp does not need a new QR pairing.
- [ ] gg voice line, on the n8n box (`gg-voice-line-kokoro-1`, `-speaches-1`): models and config.
- [ ] Local curve26 Supabase (main stack): only if its data matters; lane copies (s1-s6) and
      scratch databases can be rebuilt. Keep `[analytics] enabled = false` on lane copies.
- [ ] dispatch-runner (`scripts/dispatch-runner/follow.ts`) and any other long-running node process
      that was started by hand: note how it was launched.
- [ ] Anything that pointed at the old box (webhooks, DNS, tunnel, n8n callbacks): repoint.

## 6. Cut over and sign off

- [ ] Each service checked on the new box (n8n workflow runs, WhatsApp sends, voice line answers).
- [ ] gg-desk and lanes started on the new box; mail wakes an idle lane.
- [ ] Load guard in place from day one: cap lane database copies and concurrent push checks.
- [ ] CFN memory and references updated with the new host name.
- [ ] Only then: cancel the Contabo VPS (Michael's call).
