#!/usr/bin/env bash
# cfn-codex-patch-delete-guard.sh - Codex PreToolUse (apply_patch).
#
# Codex can delete files with apply_patch ("*** Delete File: x"), a path
# cfn-careful-guard.sh never sees (it judges shell rm). Same rule as that
# guard: a file git can bring back (tracked, no unsaved changes) may go, and a
# file that does not exist has nothing to lose. Anything else is blocked with
# a pointer to the shell: rm there is rewritten by cfn-careful-guard.sh to a
# move into the trash (cfn-trash.sh, kept 7 days).
# Wired from ~/.codex/hooks.json; Claude Code has no apply_patch tool.
# cfn-selftest: not-a-hook registered in ~/.codex/hooks.json (Codex, machine-local), not in Claude settings
# Fail-open: python3 missing or a malformed payload -> exit 0.
set -uo pipefail

INPUT=$(cat)   # always drain the payload first
command -v python3 >/dev/null 2>&1 || exit 0
printf '%s' "$INPUT" | python3 -c '
import json, os, re, subprocess, sys

try:
    d = json.loads(sys.stdin.read())
except Exception:
    sys.exit(0)
if not isinstance(d, dict) or d.get("tool_name") != "apply_patch":
    sys.exit(0)
ti = d.get("tool_input") or {}
patch = (ti.get("command") or ti.get("input") or "") if isinstance(ti, dict) else ""
if not isinstance(patch, str):
    sys.exit(0)
cwd = d.get("cwd") or os.getcwd()

def git(folder, *args):
    try:
        r = subprocess.run(["git", "-C", folder] + list(args), capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return None
    return r

def restorable(path):
    """True when git can bring the file back: tracked and no unsaved changes."""
    folder, name = os.path.split(path)
    tracked = git(folder, "ls-files", "--error-unmatch", "--", name)
    if tracked is None or tracked.returncode != 0:
        return False
    status = git(folder, "status", "--porcelain", "--", name)
    return status is not None and status.returncode == 0 and status.stdout.strip() == ""

unsafe = []
for line in patch.split("\n"):
    m = re.match(r"\*\*\* Delete File: (.+)$", line)
    if not m:
        continue
    rel = m.group(1).strip()
    path = rel if os.path.isabs(rel) else os.path.join(cwd, rel)
    if not os.path.lexists(path):
        continue
    if not restorable(path):
        unsafe.append(rel)

if unsafe:
    sys.stderr.write(
        "BLOCKED: apply_patch would delete %s, which git cannot bring back (untracked, unsaved "
        "changes, or outside a repo).\nDelete it with the shell instead: rm %s moves it to the "
        "trash (cfn-trash.sh, kept 7 days). Never work around this check.\n" % (", ".join(unsafe), unsafe[0]))
    sys.exit(2)
sys.exit(0)
'
