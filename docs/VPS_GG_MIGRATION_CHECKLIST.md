# gg VPS move checklist (Contabo `vps` -> new provider)

Started 2026-12-03. The old box (`vps`, tailnet `vps`, Contabo host `vmi3647654`) went silent at
~19:20Z on 2026-12-03: no tailnet, no ping, no ssh, while Contabo showed no alert. Symptoms before
it went quiet (minutes of slower and slower commands) point to a hang, not a network or disk loss.

Never put credentials, IPs or tokens in this file (public repo). Creds for the new box go in the
CFN `.env` under a new `VPS_GG_*` prefix, like `VPS_PERSONAL_*`.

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

- [ ] n8n (`n8n-n8n-1`, `n8n-db-1`, `n8n-caddy-1`, runners, runner relay): database volume,
      encryption key in its env, caddy certs, the public hostname's DNS record.
- [ ] openwa (`openwa-api`): session data so WhatsApp does not need a new QR pairing.
- [ ] gg voice line (`gg-voice-line-kokoro-1`, `-speaches-1`): models and config.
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
