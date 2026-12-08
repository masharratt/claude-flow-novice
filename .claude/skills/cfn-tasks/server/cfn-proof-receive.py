#!/usr/bin/env python3
"""Server pre-receive hook for CFN landing proof records.

Invoked via: python3 -I hooks/cfn-proof/cfn-proof-receive.py
Imports only proof_format from its own directory; never runs code from the pushed tree;
never touches the network; keeps GIT_DIR and GIT_QUARANTINE_PATH intact.
"""
from datetime import datetime, timezone
import json
import os
import signal
import sys
import time

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))

import proof_format as pf  # noqa: E402

PUSH_TIMEOUT_S = 20.0


class _HookTimeout(Exception):
    pass


def _alarm_handler(_signum, _frame):
    raise _HookTimeout("pre-receive exceeded 20s timeout")


def _now_iso():
    return datetime.now(tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _sanitize_tsv(value):
    return " ".join(str(value or "").replace("\t", " ").splitlines()).strip()


def _bare_dir(deadline):
    proc = pf.git_run(None, ["rev-parse", "--git-dir"], deadline=deadline)
    if proc.returncode != 0:
        raise pf.ProofGitError("could not determine git dir")
    return os.path.abspath(proc.stdout.strip())


def _read_bypass(bare_dir):
    path = os.path.join(bare_dir, "cfn-proof", "BYPASS")
    if not os.path.isfile(path):
        return None
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict):
        return None
    until_epoch = data.get("until_epoch")
    if not isinstance(until_epoch, (int, float)) or isinstance(until_epoch, bool):
        return None
    if time.time() >= float(until_epoch):
        return None
    reason = str(data.get("reason") or "unspecified")
    until_s = str(data.get("until") or datetime.fromtimestamp(int(until_epoch), tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
    return reason, until_s


def _log_event(bare_dir, ref, old, new, result, reasons, mode, bypass_s):
    log_dir = os.path.join(bare_dir, "cfn-proof")
    log_path = os.path.join(log_dir, "lock.log")
    row = "\t".join((
        _now_iso(),
        _sanitize_tsv(ref),
        _sanitize_tsv(old),
        _sanitize_tsv(new),
        _sanitize_tsv(result),
        _sanitize_tsv(reasons),
        _sanitize_tsv(mode),
        _sanitize_tsv(bypass_s),
    )) + "\n"
    try:
        os.makedirs(log_dir, exist_ok=True)
        with open(log_path, "a", encoding="utf-8") as fh:
            fh.write(row)
    except OSError as exc:
        print(f"cfn-proof: warning: could not write lock.log: {exc}", file=sys.stderr)


def _validate_added_lines(raw_bytes, target_sha, tree):
    records, bad_lines, errors = pf.parse_note_bytes(raw_bytes, expected_sha=target_sha, expected_tree=tree)
    if bad_lines > 0:
        return False, "; ".join(errors[:3]) or "invalid record line"
    return True, None


def _check_notes_add_only(old, new, *, deadline):
    """Verify notes ref update old..new is strictly add-only, valid JSONL, within caps.

    Returns (ok, offending_path_or_none, detail_or_none).
    """
    if pf.is_zero_sha(old):
        proc = pf.git_run(None, ["ls-tree", "-r", "-z", new], deadline=deadline, binary=True)
        if proc.returncode != 0:
            return False, new, "git ls-tree failed"
        for entry in proc.stdout.split(b"\0"):
            if not entry:
                continue
            meta, sep, path_b = entry.partition(b"\t")
            if not sep:
                return False, new, "malformed ls-tree entry"
            parts = meta.decode("ascii", "replace").split()
            if len(parts) != 3 or parts[1] != "blob":
                return False, path_b.decode("utf-8", "replace"), "non-blob in notes tree"
            oid = parts[2]
            path = path_b.decode("utf-8", "replace")
            target_sha = path.replace("/", "")
            if not pf.is_sha(target_sha):
                return False, path, "note path is not a commit sha"
            tree = pf.commit_tree(None, target_sha, deadline=deadline)
            found, blob, err = pf._cat_blob_checked(None, oid, deadline=deadline)
            if not found or err:
                return False, path, err or "blob unreadable"
            non_empty = [ln for ln in blob.splitlines() if ln.strip()]
            if len(non_empty) > pf.MAX_NOTE_LINES:
                return False, path, f"note exceeds {pf.MAX_NOTE_LINES} lines"
            ok, detail = _validate_added_lines(blob, target_sha, tree)
            if not ok:
                return False, path, detail
        return True, None, None

    proc = pf.git_run(None, ["diff-tree", "-r", "--no-renames", "-z", old, new], deadline=deadline, binary=True)
    if proc.returncode != 0:
        return False, new, "git diff-tree failed"
    tokens = proc.stdout.split(b"\0")
    old_map = {}
    new_map = {}
    idx = 0
    while idx < len(tokens):
        header = tokens[idx]
        idx += 1
        if not header:
            continue
        if idx >= len(tokens):
            return False, new, "malformed diff-tree output"
        path = tokens[idx].decode("utf-8", "replace")
        idx += 1
        hparts = header.decode("ascii", "replace").lstrip(":").split()
        if len(hparts) < 5:
            return False, path, "malformed diff-tree header"
        old_mode, new_mode, old_oid, new_oid, status = hparts[:5]
        target_sha = path.replace("/", "")
        if not pf.is_sha(target_sha):
            return False, path, "note path is not a commit sha"
        if status.startswith("D"):
            old_map[target_sha] = (old_oid, path)
        elif status.startswith("A"):
            if new_mode not in ("100644", "100755"):
                return False, path, f"non-file mode {new_mode}"
            new_map[target_sha] = (new_oid, path)
        elif status.startswith("M"):
            if new_mode not in ("100644", "100755"):
                return False, path, f"non-file mode {new_mode}"
            old_map[target_sha] = (old_oid, path)
            new_map[target_sha] = (new_oid, path)
        else:
            return False, path, f"unsupported notes diff status {status}"

    merge_checked = None

    def _has_merge():
        nonlocal merge_checked
        if merge_checked is None:
            mproc = pf.git_run(None, ["rev-list", "--merges", "-n", "1", f"{old}..{new}"], deadline=deadline)
            merge_checked = bool(mproc.returncode == 0 and mproc.stdout.strip())
        return merge_checked

    for target_sha in sorted(set(old_map) | set(new_map)):
        if target_sha in old_map and target_sha not in new_map:
            return False, old_map[target_sha][1], "note deleted"
        new_oid, new_path = new_map[target_sha]
        if target_sha in old_map and old_map[target_sha][0] == new_oid:
            continue  # pure fanout path relocation

        found, new_blob, err = pf._cat_blob_checked(None, new_oid, deadline=deadline)
        if not found or err:
            return False, new_path, err or "new note blob unreadable"
        new_lines = [ln for ln in new_blob.splitlines() if ln.strip()]
        if len(new_lines) > pf.MAX_NOTE_LINES:
            return False, new_path, f"note exceeds {pf.MAX_NOTE_LINES} lines"

        tree = pf.commit_tree(None, target_sha, deadline=deadline)

        if target_sha in old_map:
            old_oid, _old_path = old_map[target_sha]
            o_found, old_blob, o_err = pf._cat_blob_checked(None, old_oid, max_bytes=10 * 1024 * 1024, deadline=deadline)
            if not o_found or o_err:
                return False, new_path, o_err or "old note blob unreadable"
            if new_blob.startswith(old_blob):
                added = new_blob[len(old_blob):]
                ok, detail = _validate_added_lines(added, target_sha, tree)
                if not ok:
                    return False, new_path, detail
            elif not old_blob.endswith(b"\n") and new_blob.startswith(old_blob + b"\n"):
                added = new_blob[len(old_blob) + 1:]
                ok, detail = _validate_added_lines(added, target_sha, tree)
                if not ok:
                    return False, new_path, detail
            elif _has_merge():
                # Allow git notes merge -s cat_sort_uniq only when every old non-empty line is preserved verbatim.
                old_lines = [ln for ln in old_blob.splitlines() if ln.strip()]
                new_set = set(new_lines)
                if not all(ln in new_set for ln in old_lines):
                    return False, new_path, "existing note line removed or modified in merge"
                old_set = set(old_lines)
                added_lines = [ln for ln in new_lines if ln not in old_set]
                if added_lines:
                    ok, detail = _validate_added_lines(b"\n".join(added_lines), target_sha, tree)
                    if not ok:
                        return False, new_path, detail
            else:
                return False, new_path, "new note blob does not start with old note bytes"
        else:
            ok, detail = _validate_added_lines(new_blob, target_sha, tree)
            if not ok:
                return False, new_path, detail

    return True, None, None


def run():
    deadline = time.monotonic() + PUSH_TIMEOUT_S
    if hasattr(signal, "SIGALRM"):
        signal.signal(signal.SIGALRM, _alarm_handler)
        signal.alarm(int(PUSH_TIMEOUT_S) + 1)

    bare_dir = None
    mode = "warn"
    try:
        bare_dir = _bare_dir(deadline)
        cfg = pf.read_git_config(None, deadline=deadline)
        mode = cfg["mode"]
        if mode == "off":
            return 0

        updates = []
        for raw in sys.stdin:
            parts = raw.strip().split()
            if len(parts) == 3:
                updates.append((parts[0], parts[1], parts[2]))
        if not updates:
            return 0

        bypass = _read_bypass(bare_dir)
        bypass_str = f"active:{bypass[0]}" if bypass else "none"

        notes_ref = cfg["notes_ref"]
        protected = set(cfg["protected"])

        # First pass: locate new notes commit if pushed in this transaction (quarantine readable)
        notes_update = None
        for old, new, ref in updates:
            if ref == notes_ref:
                notes_update = (old, new, ref)
                break

        if notes_update is not None:
            notes_commit = None if pf.is_zero_sha(notes_update[1]) else notes_update[1]
        else:
            cur = pf.git_run(None, ["rev-parse", "--verify", "-q", notes_ref], deadline=deadline)
            notes_commit = cur.stdout.strip() if cur.returncode == 0 else None

        # Validate notes ref updates (add-only, no delete, no non-ff)
        if notes_update is not None:
            n_old, n_new, n_ref = notes_update
            notes_err_path = None
            notes_err_detail = None
            if pf.is_zero_sha(n_new):
                notes_err_path = n_ref
                notes_err_detail = "delete refused"
            elif not pf.is_zero_sha(n_old) and not pf.is_ancestor(None, n_old, n_new, deadline=deadline):
                notes_err_path = n_ref
                notes_err_detail = "non-fast-forward refused"
            else:
                ok, bad_path, detail = _check_notes_add_only(n_old, n_new, deadline=deadline)
                if not ok:
                    notes_err_path = bad_path
                    notes_err_detail = detail

            if notes_err_path is not None:
                if bypass:
                    print(f"cfn-proof: BYPASS active ({bypass[0]}, until {bypass[1]})", file=sys.stderr)
                    _log_event(bare_dir, n_ref, n_old, n_new, "BYPASS", f"notes rewrite {notes_err_path}: {notes_err_detail}", mode, bypass_str)
                else:
                    print(f"cfn-proof: refused notes rewrite {notes_err_path} ({notes_err_detail})", file=sys.stderr)
                    _log_event(bare_dir, n_ref, n_old, n_new, "REFUSED", f"notes rewrite {notes_err_path}: {notes_err_detail}", mode, bypass_str)
                    return 1
            else:
                _log_event(bare_dir, n_ref, n_old, n_new, "PASS", "notes add-only ok", mode, bypass_str)

        # Validate each protected ref update
        refused = False
        for old, new, ref in updates:
            if ref not in protected:
                continue

            if pf.is_zero_sha(new):
                res_label = "FAIL"
                reasons = [f"delete of protected ref {ref} refused"]
                accepted = False
            else:
                res = pf.verdict(None, notes_commit, new, cfg, deadline=deadline)
                res_label = res["result"]
                reasons = list(res["reasons"])
                accepted = (res_label == "PASS")
                if not accepted:
                    ml = pf.merge_land_check(None, notes_commit, new, old, cfg, deadline=deadline)
                    if ml["allowed"]:
                        accepted = True
                        res_label = "PASS"
                        reasons = [f"merge_land(candidate={ml['candidate'][:12]})"]
                    elif ml["reason"]:
                        reasons.append(ml["reason"])
                if not accepted and cfg.get("allow_paths"):
                    ap = pf.allow_paths_walk(None, notes_commit, new, cfg, deadline=deadline)
                    if ap["allowed"]:
                        accepted = True
                        res_label = "PASS"
                        reasons = [f"allow_paths(commits={ap['commits_walked']},base={ap['base_commit'][:12]})"]
                    elif ap.get("reason"):
                        reasons.append(ap["reason"])

            reasons_s = "; ".join(reasons)
            if accepted:
                _log_event(bare_dir, ref, old, new, res_label, reasons_s or "ok", mode, bypass_str)
                continue

            if bypass:
                print(f"cfn-proof: BYPASS active ({bypass[0]}, until {bypass[1]})", file=sys.stderr)
                _log_event(bare_dir, ref, old, new, "BYPASS", reasons_s, mode, bypass_str)
                continue

            if mode == "warn":
                print(f"cfn-proof: WOULD REFUSE {ref} {new} result={res_label} reasons=[{reasons_s}]", file=sys.stderr)
                _log_event(bare_dir, ref, old, new, "WOULD_REFUSE", reasons_s, mode, bypass_str)
                continue

            print(f"cfn-proof: REFUSED {ref} {new} result={res_label} reasons=[{reasons_s}]", file=sys.stderr)
            if not pf.is_zero_sha(new):
                print(f"run: cfn-tasks proof verify {new}", file=sys.stderr)
            _log_event(bare_dir, ref, old, new, "REFUSED", reasons_s, mode, bypass_str)
            refused = True

        return 1 if refused else 0

    except (_HookTimeout, pf.ProofGitError) as exc:
        msg = f"error: {exc}"
        if bare_dir:
            _log_event(bare_dir, "-", "-", "-", "ERROR", msg, mode, "none")
        if mode == "enforce":
            print(f"cfn-proof: REFUSED ({msg})", file=sys.stderr)
            return 1
        print(f"cfn-proof: WOULD REFUSE ({msg})", file=sys.stderr)
        return 0
    finally:
        if hasattr(signal, "SIGALRM"):
            signal.alarm(0)


if __name__ == "__main__":
    sys.exit(run())
