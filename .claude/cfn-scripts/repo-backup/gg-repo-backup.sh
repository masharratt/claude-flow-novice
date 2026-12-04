#!/usr/bin/env bash
# gg-repo-backup.sh: nightly off-site backup of one git repo to an encrypted rclone remote.
#
# Keeps a local mirror (git clone --mirror), refreshes it, writes one bundle file with every
# branch and tag, uploads it as <name>-<YYYY-MM-DD>.bundle, and deletes uploads older than the
# retention. The remote is an rclone "crypt" remote over Google Drive (drive.file scope), so the
# files in Drive are encrypted and the Drive login can only see files rclone made.
#
# Env (all have defaults):
#   REPO_URL        git@github-work:gg-michael/gg-all-projects.git
#   REPO_NAME       gg-all-projects
#   MIRROR_DIR      ~/backups/repo-mirrors/<name>.git
#   REMOTE          gg-backup-crypt:gg-repo-backups      (rclone remote:path)
#   KEEP_DAYS       30
#   BACKUP_LOG      ~/.local/state/gg-repo-backup/backup.log
# Exit: 0 ok, 1 a step failed (named in the log), 2 bundle empty or unreadable.
set -uo pipefail
# shellcheck source=../lib/safe-rm.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../lib/safe-rm.sh" || exit 1  # cfn_safe_rm_tmp

REPO_URL="${REPO_URL:-git@github-work:gg-michael/gg-all-projects.git}"
REPO_NAME="${REPO_NAME:-gg-all-projects}"
MIRROR_DIR="${MIRROR_DIR:-$HOME/backups/repo-mirrors/$REPO_NAME.git}"
REMOTE="${REMOTE:-gg-backup-crypt:gg-repo-backups}"
KEEP_DAYS="${KEEP_DAYS:-30}"
BACKUP_LOG="${BACKUP_LOG:-$HOME/.local/state/gg-repo-backup/backup.log}"
DAY="${BACKUP_DAY:-$(date +%F)}"

mkdir -p "$(dirname "$BACKUP_LOG")" "$(dirname "$MIRROR_DIR")"
log() { printf '%s %s %s\n' "$(date -u +%FT%TZ)" "$REPO_NAME" "$*" >> "$BACKUP_LOG"; }
fail() { log "FAIL step=$1 ${2:-}"; echo "gg-repo-backup: $1 failed${2:+: $2}" >&2; exit "${3:-1}"; }

# 1. mirror: clone once, then fetch every ref (pruned) each night
if [ -d "$MIRROR_DIR" ]; then
  git -C "$MIRROR_DIR" remote update --prune >/dev/null 2>&1 || fail fetch "$REPO_URL"
else
  git clone --mirror --quiet "$REPO_URL" "$MIRROR_DIR" 2>/dev/null || fail clone "$REPO_URL"
fi

# 2. bundle every ref into one file, and check it before upload
tmp="$(mktemp -d)" || exit 1; trap 'cfn_safe_rm_tmp "$tmp"' EXIT
bundle="$tmp/$REPO_NAME-$DAY.bundle"
git -C "$MIRROR_DIR" bundle create "$bundle" --all >/dev/null 2>&1 || fail bundle
refs="$(git bundle list-heads "$bundle" 2>/dev/null | wc -l)"
if [ "$refs" -eq 0 ] || ! git bundle verify "$bundle" >/dev/null 2>&1; then fail verify "refs=$refs" 2; fi

# 3. upload, then drop uploads past the retention
rclone copy "$bundle" "$REMOTE" --quiet 2>"$tmp/err" || fail upload "$(head -c 300 "$tmp/err")"
rclone delete "$REMOTE" --min-age "$((KEEP_DAYS + 1))d" --include "$REPO_NAME-*.bundle" --quiet 2>"$tmp/err" \
  || fail prune "$(head -c 300 "$tmp/err")"

log "ok refs=$refs bytes=$(wc -c < "$bundle") remote=$REMOTE/$(basename "$bundle")"
exit 0
