"""Candidate discovery, safety checks, deletion, and audit logging for cfn-folders."""
import errno
import fcntl
import json
import os
import subprocess
import tempfile

from config import (
    PATH_GUARD_SH,
    RM_TARGET_CHECK,
    SAFE_RM,
    BadLabelError,
    NoLabelError,
    current_host,
    dry_until_passed,
    iso,
    now_epoch,
    parse_iso_strict_z,
    state_dir,
)
from kinds import CLASSES
from record import (
    RECORD_FILE,
    label_path_for,
    prune_index,
    read_index_entries,
    read_record_with_bytes,
)

TEST_HOOK_PRE_DELETE = "CFN_FOLDERS_TEST_HOOK_PRE_DELETE"


def _walk_root(dir_path, depth, max_depth, labelled, unlabeled):
    """Recursively discover labelled and topmost unlabeled directories up to max_depth."""
    if depth >= max_depth:
        return False
    has_labelled = False
    pending_unlabeled = []
    try:
        entries = sorted(os.scandir(dir_path), key=lambda e: e.name)
    except OSError:
        return False

    for entry in entries:
        path = entry.path
        if entry.is_symlink():
            if os.path.isdir(path) and os.path.exists(label_path_for(path)):
                labelled.append(path)
                has_labelled = True
            continue
        if not entry.is_dir(follow_symlinks=False):
            continue
        if os.path.exists(label_path_for(path)):
            labelled.append(path)
            has_labelled = True
            continue
        child_has_labelled = _walk_root(path, depth + 1, max_depth, labelled, unlabeled)
        if child_has_labelled:
            has_labelled = True
        else:
            pending_unlabeled.append(path)

    if has_labelled or depth == 0:
        unlabeled.extend(pending_unlabeled)
    return has_labelled


def scan_roots_tree(roots, scan_depth):
    """Return (labelled_paths, unlabeled_paths) found under roots within scan_depth."""
    labelled = []
    unlabeled = []
    seen_roots = set()
    for root in roots:
        if not root or not os.path.isdir(root):
            continue
        real_root = os.path.realpath(root)
        if real_root in seen_roots:
            continue
        seen_roots.add(real_root)
        _walk_root(real_root, 0, scan_depth, labelled, unlabeled)
    return labelled, unlabeled


def dir_size_bytes(path, timeout=10):
    """Measure folder size in bytes using du -sb with a timeout."""
    try:
        proc = subprocess.run(
            ["du", "-sb", "--", path],
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return 0
    if proc.returncode != 0 or not proc.stdout.strip():
        return 0
    try:
        return int(proc.stdout.split()[0])
    except (ValueError, IndexError):
        return 0


def holds_permanent(real_cand):
    """Return True if any descendant folder below real_cand has a permanent label."""
    for dirpath, _dirnames, filenames in os.walk(real_cand, followlinks=False):
        if dirpath == real_cand:
            continue
        if RECORD_FILE not in filenames:
            continue
        lpath = os.path.join(dirpath, RECORD_FILE)
        try:
            with open(lpath, encoding="utf-8") as fh:
                data = json.load(fh)
        except (OSError, ValueError):
            continue
        if isinstance(data, dict) and data.get("class") == "permanent":
            return True
    return False


def is_in_use(real_cand):
    """Check /proc/*/cwd for any process inside real_cand.

    Returns (in_use: bool, proc_missing: bool).
    """
    if not os.path.isdir("/proc"):
        return False, True
    prefix = real_cand.rstrip("/") + "/"
    try:
        entries = os.listdir("/proc")
    except OSError:
        return False, True
    for name in entries:
        if not name.isdigit():
            continue
        try:
            cwd = os.path.realpath(os.readlink(f"/proc/{name}/cwd"))
        except OSError:
            continue
        if cwd == real_cand or cwd.startswith(prefix):
            return True, False
    return False, False


def check_careful(real_cand):
    """Consult rm-target-check.py. Only an exact 'allow' verdict passes."""
    quoted = "'" + real_cand.replace("'", "'\"'\"'") + "'"
    payload = {
        "tool_name": "Bash",
        "tool_input": {"command": f"rm -rf -- {quoted}"},
        "cwd": "/",
    }
    try:
        proc = subprocess.run(
            ["python3", "-I", RM_TARGET_CHECK],
            input=json.dumps(payload),
            capture_output=True,
            text=True,
            timeout=4,
            check=False,
        )
    except subprocess.TimeoutExpired:
        return False, "careful:timeout"
    except OSError:
        return False, "careful:error"
    if proc.returncode != 0:
        return False, "careful:error"
    lines = proc.stdout.splitlines()
    verdict = lines[0].strip() if lines else ""
    if verdict == "allow":
        return True, ""
    return False, f"careful:{verdict or 'empty'}"


def check_path_guard(real_cand):
    """Consult path-guard.sh cfn_path_guard_check."""
    cmd = (
        'source "$1"; cfn_path_guard_init; '
        'cfn_path_guard_check "$2" || { printf "%s\\n" "$CFN_PG_WHY"; exit 1; }'
    )
    try:
        proc = subprocess.run(
            ["bash", "-c", cmd, "_", PATH_GUARD_SH, real_cand],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except subprocess.TimeoutExpired:
        return False, "path-guard:timeout"
    except OSError:
        return False, "path-guard:error"
    if proc.returncode == 0:
        return True, ""
    detail = (proc.stdout.strip() or proc.stderr.strip() or "refused").splitlines()[0]
    return False, f"path-guard:{detail}"


def _path_under_any(path, prefixes):
    norm = os.path.normpath(os.path.abspath(path))
    for pre in prefixes:
        if norm == pre or norm.startswith(pre + "/"):
            return True
    return False


def _write_heartbeat(sdir, payload):
    target = os.path.join(sdir, "heartbeat")
    fd = None
    tmp_path = None
    try:
        fd, tmp_path = tempfile.mkstemp(prefix=".heartbeat.tmp.", dir=sdir)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fd = None
            fh.write(json.dumps(payload) + "\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp_path, target)
        tmp_path = None
    finally:
        if fd is not None:
            try:
                os.close(fd)
            except OSError:
                pass
        if tmp_path is not None:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


def run_clean(cfg, act=False, root_overrides=None, limit=None):
    """Run one clean pass. Returns (exit_code, messages, decisions, summary)."""
    sdir = state_dir()
    os.makedirs(sdir, exist_ok=True)
    lock_path = os.path.join(sdir, "clean.lock")

    lock_fh = open(lock_path, "a+", encoding="utf-8")
    try:
        try:
            fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as exc:
            if exc.errno in (errno.EACCES, errno.EAGAIN):
                return 7, ["LOCK clean already running"], [], None
            raise

        now = now_epoch()
        ts = iso(now)
        host = current_host()
        messages = []

        if cfg["mode"] == "dry":
            effective_mode = "dry"
            if act:
                messages.append("MODE dry (config); not deleting")
            passed, until_str = dry_until_passed(cfg, now)
            if passed:
                messages.append(f"WARN dry run ended {until_str}: go live or retire")
        else:
            effective_mode = "act" if act else "dry"

        roots = [os.path.expanduser(r) for r in root_overrides] if root_overrides else list(cfg["scan_roots"])
        scan_labelled, scan_unlabeled = scan_roots_tree(roots, cfg["scan_depth"])

        idx_paths = [e["path"] for e in read_index_entries()]
        if root_overrides:
            root_prefixes = set()
            for r in roots:
                root_prefixes.add(os.path.normpath(os.path.abspath(r)))
                root_prefixes.add(os.path.realpath(r))
            idx_paths = [p for p in idx_paths if _path_under_any(p, root_prefixes)]

        candidate_map = {}
        for raw_path in idx_paths + scan_labelled:
            norm = os.path.normpath(os.path.abspath(raw_path))
            if norm not in candidate_map and os.path.lexists(norm):
                candidate_map[norm] = norm

        candidates = sorted(candidate_map.values(), key=lambda p: (len(p.split("/")), p))

        decisions = []
        logged_paths = set()
        candidates_count = 0
        delete_count = 0
        keep_count = 0
        total_bytes = 0
        had_delete_error = False
        warned_no_proc = False

        def record_decision(path, decision, reason, nbytes):
            nonlocal delete_count, keep_count, total_bytes
            logged_paths.add(path)
            decisions.append({
                "ts": ts,
                "path": path,
                "decision": decision,
                "reason": reason,
                "bytes": nbytes,
                "mode": effective_mode,
            })
            if decision in ("delete", "would-delete"):
                delete_count += 1
                total_bytes += nbytes
            else:
                keep_count += 1

        for cand in candidates:
            if not os.path.lexists(cand):
                continue
            candidates_count += 1

            # 1. unlabeled, bad-label
            try:
                rec, raw_bytes = read_record_with_bytes(cand)
            except NoLabelError:
                record_decision(cand, "keep", "unlabeled", 0)
                continue
            except BadLabelError:
                record_decision(cand, "keep", "bad-label", 0)
                continue

            # 2. other-host, moved
            if rec["host"] != host:
                record_decision(cand, "keep", "other-host", 0)
                continue
            real_cand = os.path.realpath(cand)
            if rec["path"] != real_cand:
                record_decision(cand, "keep", "moved", 0)
                continue

            # 3. symlink
            if os.path.islink(cand.rstrip("/")):
                record_decision(cand, "keep", "symlink", 0)
                continue

            # 4. permanent, class-not-removable
            cls = rec["class"]
            if cls == "permanent":
                record_decision(cand, "keep", "permanent", 0)
                continue
            cls_info = CLASSES.get(cls)
            if not cls_info or not cls_info.get("removable", False):
                record_decision(cand, "keep", "class-not-removable", 0)
                continue

            # 5. not-expired
            exp_ts = parse_iso_strict_z(rec["expires"])
            if exp_ts > now:
                record_decision(cand, "keep", "not-expired", 0)
                continue

            # 6. holds-permanent
            if holds_permanent(real_cand):
                record_decision(cand, "keep", "holds-permanent", 0)
                continue

            # 7. in-use
            busy, no_proc = is_in_use(real_cand)
            if no_proc and not warned_no_proc:
                messages.append("WARN /proc not available; skipping in-use check")
                warned_no_proc = True
            if busy:
                record_decision(cand, "keep", "in-use", 0)
                continue

            # 8. careful:<rule>
            ok_careful, careful_reason = check_careful(real_cand)
            if not ok_careful:
                record_decision(cand, "keep", careful_reason, 0)
                continue

            # 9. path-guard:<why>
            ok_pg, pg_reason = check_path_guard(real_cand)
            if not ok_pg:
                record_decision(cand, "keep", pg_reason, 0)
                continue

            if limit is not None and delete_count >= limit:
                record_decision(cand, "keep", "limit", 0)
                continue

            if effective_mode == "dry":
                size = dir_size_bytes(real_cand)
                record_decision(cand, "would-delete", "expired", size)
                continue

            # Act mode: test hook, TOCTOU re-read, safe-bin/rm
            hook = os.environ.get(TEST_HOOK_PRE_DELETE)
            if hook:
                hook_env = dict(os.environ)
                hook_env["CFN_FOLDERS_TARGET"] = real_cand
                subprocess.run(
                    ["bash", "-c", hook],
                    check=False,
                    capture_output=True,
                    env=hook_env,
                )

            if os.path.islink(cand.rstrip("/")) or os.path.realpath(cand) != real_cand:
                record_decision(cand, "keep", "changed", 0)
                continue
            try:
                with open(label_path_for(real_cand), "rb") as fh:
                    recheck_bytes = fh.read()
            except OSError:
                record_decision(cand, "keep", "changed", 0)
                continue
            if recheck_bytes != raw_bytes:
                record_decision(cand, "keep", "changed", 0)
                continue

            size = dir_size_bytes(real_cand)
            try:
                proc = subprocess.run(
                    [SAFE_RM, "-rf", "--", real_cand],
                    capture_output=True,
                    text=True,
                    check=False,
                )
            except OSError as exc:
                had_delete_error = True
                messages.append(f"ERROR rm failed for {real_cand}: {exc}")
                record_decision(cand, "keep", "rm-failed:exec", 0)
                continue

            if proc.returncode != 0:
                had_delete_error = True
                err_msg = (proc.stderr or proc.stdout or "").strip()
                messages.append(f"ERROR rm refused/failed ({proc.returncode}) for {real_cand}: {err_msg}")
                record_decision(cand, "keep", f"rm-failed:{proc.returncode}", 0)
                continue

            record_decision(cand, "delete", "expired", size)

        # Unlabeled folders under scan_roots are never candidates; log keep unlabeled.
        for u_path in sorted(scan_unlabeled):
            u_norm = os.path.normpath(os.path.abspath(u_path))
            if u_norm in logged_paths or not os.path.lexists(u_norm):
                continue
            record_decision(u_norm, "keep", "unlabeled", 0)

        clean_log = os.path.join(sdir, "clean.jsonl")
        with open(clean_log, "a", encoding="utf-8") as fh:
            for item in decisions:
                fh.write(json.dumps(item) + "\n")

        if effective_mode == "act":
            prune_index()

        exit_code = 6 if had_delete_error else 0
        summary = {
            "mode": effective_mode,
            "candidates": candidates_count,
            "delete": delete_count,
            "keep": keep_count,
            "bytes": total_bytes,
        }
        _write_heartbeat(sdir, {"ts": ts, **summary, "exit": exit_code})
        return exit_code, messages, decisions, summary
    finally:
        try:
            fcntl.flock(lock_fh.fileno(), fcntl.LOCK_UN)
        except OSError:
            pass
        lock_fh.close()
