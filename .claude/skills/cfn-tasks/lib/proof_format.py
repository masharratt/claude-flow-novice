"""Landing proof record format, validation, git-notes reader, verdict engine, and allow_paths walk.

Stdlib only, with zero imports from other cfn-tasks modules so this file can be copied
standalone onto the git server alongside cfn-proof-receive.py.
"""
from datetime import datetime, timezone
import json
import os
import re
import subprocess
import time

NOTES_REF = "refs/notes/cfn-proof"
MAX_NOTE_BYTES = 64 * 1024
MAX_NOTE_LINES = 200
MAX_NOTE_TEXT = 500
MAX_RESCUE_DEPTH = 16

SHA_RE = re.compile(r"^[0-9a-f]{40}(?:[0-9a-f]{24})?$")
ID_RE = re.compile(r"^[A-Za-z0-9._:@/-]+$")
ISO_Z_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z$")

ALLOWED_RECORD_KEYS = frozenset({
    "v", "sha", "tree", "kind", "verdict", "by", "actor", "at",
    "tests", "gate", "covers", "review", "base", "note", "sig",
})

DEFAULT_CFG = {
    "notes_ref": NOTES_REF,
    "protected": ["refs/heads/main"],
    "min_reviews": 1,
    "require_gate": True,
    "allow_paths": [],
    "allow_paths_max_commits": 16,
    "mode": "warn",
    "merge_rescue": True,
    "merge_land": True,
}


def policy_cfg(policy):
    """DEFAULT_CFG overlaid with the policy's "proof" keys (None values ignored)."""
    cfg = dict(DEFAULT_CFG)
    pconf = (policy or {}).get("proof")
    if isinstance(pconf, dict):
        for k, v in pconf.items():
            if v is not None:
                cfg[k] = v
    return cfg


class ProofGitError(Exception):
    """Raised when a git subprocess fails or times out."""


def _is_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def is_sha(value):
    return isinstance(value, str) and bool(SHA_RE.fullmatch(value))


def is_zero_sha(value):
    return isinstance(value, str) and bool(value) and set(value) == {"0"} and len(value) in (40, 64)


def is_valid_id(value):
    return isinstance(value, str) and bool(ID_RE.fullmatch(value)) and not value.startswith("-")


def parse_iso_z(value):
    """Parse an ISO-8601 UTC string ending in 'Z' into a timezone-aware datetime, or None."""
    if not isinstance(value, str) or not ISO_Z_RE.fullmatch(value):
        return None
    try:
        dt = datetime.fromisoformat(value[:-1] + "+00:00")
    except ValueError:
        return None
    if dt.tzinfo is None:
        return None
    return dt.astimezone(timezone.utc)


def _remaining(deadline, default_timeout=10.0):
    if deadline is None:
        return default_timeout
    rem = deadline - time.monotonic()
    if rem <= 0:
        raise ProofGitError("operation timed out")
    return min(rem, default_timeout)


def git_run(repo, args, *, deadline=None, timeout=10.0, binary=False, input_data=None):
    """Run git without unsetting GIT_DIR or GIT_QUARANTINE_PATH; disable replace/grafts."""
    cmd = ["git"]
    if repo is not None:
        cmd.extend(["-C", str(repo)])
    cmd.extend(args)
    env = dict(os.environ)
    env["GIT_NO_REPLACE_OBJECTS"] = "1"
    env["GIT_GRAFT_FILE"] = "/dev/null"
    eff_timeout = _remaining(deadline, timeout)
    try:
        if binary:
            return subprocess.run(
                cmd, input=input_data, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                timeout=eff_timeout, env=env,
            )
        return subprocess.run(
            cmd, input=input_data, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, encoding="utf-8", errors="replace", timeout=eff_timeout, env=env,
        )
    except subprocess.TimeoutExpired as exc:
        raise ProofGitError(f"git {args[0]} timed out") from exc
    except OSError as exc:
        raise ProofGitError(f"git {args[0]} failed: {exc}") from exc


def resolve_commit(repo, rev, *, deadline=None):
    """Return full commit sha for rev, or None if not a commit."""
    if not isinstance(rev, str) or not rev or rev.startswith("-"):
        return None
    proc = git_run(repo, ["rev-parse", "--verify", "--end-of-options", f"{rev}^{{commit}}"], deadline=deadline)
    if proc.returncode != 0:
        return None
    sha = proc.stdout.strip()
    return sha if is_sha(sha) else None


def commit_tree(repo, sha, *, deadline=None):
    """Return full tree sha for commit sha, or None."""
    if not is_sha(sha):
        return None
    proc = git_run(repo, ["rev-parse", "--verify", "--end-of-options", f"{sha}^{{tree}}"], deadline=deadline)
    if proc.returncode != 0:
        return None
    tree = proc.stdout.strip()
    return tree if is_sha(tree) else None


def commit_parents(repo, sha, *, deadline=None):
    """Return list of parent commit shas for commit sha."""
    proc = git_run(repo, ["show", "-s", "--format=%P", sha], deadline=deadline)
    if proc.returncode != 0:
        return []
    return [tok for tok in proc.stdout.strip().split() if is_sha(tok)]


def is_ancestor(repo, ancestor, descendant, *, deadline=None):
    """Return True if ancestor is an ancestor of descendant."""
    if not (is_sha(ancestor) and is_sha(descendant)):
        return False
    if ancestor == descendant:
        return True
    proc = git_run(repo, ["merge-base", "--is-ancestor", ancestor, descendant], deadline=deadline)
    return proc.returncode == 0


def note_fanout_paths(sha):
    """Git notes fanout paths to try in order against a notes commit."""
    return (
        sha,
        f"{sha[:2]}/{sha[2:]}",
        f"{sha[:2]}/{sha[2:4]}/{sha[4:]}",
    )


def _cat_blob_checked(repo, spec, max_bytes=MAX_NOTE_BYTES, *, deadline=None):
    """Check object type and size via cat-file --batch-check before reading blob bytes.

    Returns (found, blob_bytes, error_msg).
    """
    check = git_run(
        repo, ["cat-file", "--batch-check"],
        deadline=deadline, binary=True, input_data=(spec + "\n").encode("utf-8"),
    )
    if check.returncode != 0:
        return False, None, f"cat-file batch-check failed for {spec}"
    line = check.stdout.rstrip(b"\r\n")
    if line.endswith(b" missing") or not line:
        return False, None, None
    parts = line.split(b" ")
    if len(parts) != 3 or not parts[2].isdigit():
        return False, None, f"unexpected batch-check header for {spec}"
    obj_type = parts[1].decode("ascii", "replace")
    size = int(parts[2])
    if obj_type != "blob":
        return True, None, f"note object {spec} is {obj_type}, not blob"
    if size > max_bytes:
        return True, None, f"note exceeds {max_bytes} bytes ({size} bytes)"
    read_proc = git_run(repo, ["cat-file", "blob", spec], deadline=deadline, binary=True)
    if read_proc.returncode != 0:
        return True, None, f"cat-file blob failed for {spec}"
    if len(read_proc.stdout) > max_bytes:
        return True, None, f"note exceeds {max_bytes} bytes"
    return True, read_proc.stdout, None


def read_note_blob(repo, notes_commit, sha, *, deadline=None):
    """Read raw note bytes for commit sha from notes_commit.

    Returns (found, raw_bytes_or_none, error_or_none).
    """
    if not notes_commit or is_zero_sha(notes_commit) or not is_sha(sha):
        return False, None, None
    for path in note_fanout_paths(sha):
        found, blob, err = _cat_blob_checked(repo, f"{notes_commit}:{path}", deadline=deadline)
        if found:
            return True, blob, err
    return False, None, None


def validate_record(rec, *, expected_sha=None, expected_tree=None):
    """Validate one proof record dict. Returns list of error strings (empty = valid)."""
    errors = []
    if not isinstance(rec, dict):
        return ["record must be a JSON object"]

    unknown = sorted(set(rec) - ALLOWED_RECORD_KEYS)
    if unknown:
        errors.append(f"unknown fields: {', '.join(unknown)}")

    if not _is_int(rec.get("v")) or rec.get("v") != 1:
        errors.append("v must be 1")

    sha = rec.get("sha")
    if not is_sha(sha):
        errors.append("sha must be 40 or 64 lowercase hex")
    elif expected_sha is not None and sha != expected_sha:
        errors.append(f"sha mismatch: record has {sha}, expected {expected_sha}")

    tree = rec.get("tree")
    if not is_sha(tree):
        errors.append("tree must be 40 or 64 lowercase hex")
    elif expected_tree is not None and tree != expected_tree:
        errors.append(f"tree mismatch: record has {tree}, expected {expected_tree}")

    kind = rec.get("kind")
    if kind not in ("gate", "review"):
        errors.append("kind must be gate or review")

    verdict_val = rec.get("verdict")
    if verdict_val not in ("PASS", "FAIL"):
        errors.append("verdict must be PASS or FAIL")

    if not is_valid_id(rec.get("by")):
        errors.append("by must match [A-Za-z0-9._:@/-]+ with no leading '-'")

    if "actor" in rec and rec["actor"] is not None:
        if not is_valid_id(rec["actor"]):
            errors.append("actor must match [A-Za-z0-9._:@/-]+ with no leading '-'")

    if parse_iso_z(rec.get("at")) is None:
        errors.append("at must be ISO-8601 UTC ending in Z")

    if "base" in rec and rec["base"] is not None:
        if not is_sha(rec["base"]):
            errors.append("base must be 40 or 64 lowercase hex")

    if "note" in rec and rec["note"] is not None:
        if not isinstance(rec["note"], str) or len(rec["note"]) > MAX_NOTE_TEXT:
            errors.append(f"note must be a string of at most {MAX_NOTE_TEXT} chars")

    if "sig" in rec and rec["sig"] is not None:
        if not isinstance(rec["sig"], str):
            errors.append("sig must be a string")

    if kind == "gate":
        tests = rec.get("tests")
        if not isinstance(tests, dict):
            errors.append("tests object is required for kind=gate")
        else:
            if not _is_int(tests.get("passed")) or tests["passed"] < 0:
                errors.append("tests.passed must be a non-negative int")
            if not _is_int(tests.get("failed")) or tests["failed"] < 0:
                errors.append("tests.failed must be a non-negative int")
            if "skipped" in tests and tests["skipped"] is not None:
                if not _is_int(tests["skipped"]) or tests["skipped"] < 0:
                    errors.append("tests.skipped must be a non-negative int")
            for str_k in ("command", "log", "log_sha256"):
                if str_k in tests and tests[str_k] is not None and not isinstance(tests[str_k], str):
                    errors.append(f"tests.{str_k} must be a string")

        gate = rec.get("gate")
        if not isinstance(gate, dict):
            errors.append("gate object is required for kind=gate")
        else:
            if gate.get("result") not in ("pass", "fail"):
                errors.append("gate.result must be pass or fail")
            for str_k in ("run_id", "tools_sha"):
                if str_k in gate and gate[str_k] is not None and not isinstance(gate[str_k], str):
                    errors.append(f"gate.{str_k} must be a string")

        if "covers" in rec and rec["covers"] is not None:
            covers = rec["covers"]
            if not isinstance(covers, list) or not all(is_sha(s) for s in covers):
                errors.append("covers must be a list of 40/64-hex shas")

        if "review" in rec and rec["review"] is not None:
            errors.append("review object is only allowed for kind=review")

    elif kind == "review":
        if "covers" in rec and rec["covers"] is not None:
            errors.append("covers is only allowed for kind=gate")
        if "tests" in rec and rec["tests"] is not None:
            errors.append("tests is only allowed for kind=gate")
        if "gate" in rec and rec["gate"] is not None:
            errors.append("gate is only allowed for kind=gate")
        if "review" in rec and rec["review"] is not None:
            rev = rec["review"]
            if not isinstance(rev, dict):
                errors.append("review must be an object")
            else:
                for str_k in ("file", "round"):
                    if str_k in rev and rev[str_k] is not None and not isinstance(rev[str_k], str):
                        errors.append(f"review.{str_k} must be a string")

    return errors


def parse_note_bytes(raw_bytes, expected_sha, expected_tree):
    """Parse JSONL note bytes. Returns (valid_records, bad_lines, errors).

    Blank lines (such as separator lines from older git notes append) are skipped.
    Invalid lines increment bad_lines and never grant anything.
    """
    if raw_bytes is None:
        return [], 0, []
    if len(raw_bytes) > MAX_NOTE_BYTES:
        return [], 1, [f"note exceeds {MAX_NOTE_BYTES} bytes"]
    records = []
    bad_lines = 0
    errors = []
    non_empty_count = 0
    for raw_line in raw_bytes.splitlines():
        if not raw_line.strip():
            continue
        non_empty_count += 1
        if non_empty_count > MAX_NOTE_LINES:
            bad_lines += 1
            errors.append(f"note exceeds {MAX_NOTE_LINES} lines")
            continue
        try:
            text = raw_line.decode("utf-8")
            obj = json.loads(text)
        except (UnicodeDecodeError, ValueError) as exc:
            bad_lines += 1
            errors.append(f"line {non_empty_count}: bad JSON ({exc})")
            continue
        rec_errors = validate_record(obj, expected_sha=expected_sha, expected_tree=expected_tree)
        if rec_errors:
            bad_lines += 1
            errors.append(f"line {non_empty_count}: {'; '.join(rec_errors)}")
            continue
        records.append(obj)
    return records, bad_lines, errors


def read_note(repo, notes_commit, sha, *, deadline=None):
    """Read and parse the proof note on commit sha from notes_commit."""
    tree = commit_tree(repo, sha, deadline=deadline)
    found, raw, err = read_note_blob(repo, notes_commit, sha, deadline=deadline)
    if not found:
        return {"found": False, "sha": sha, "tree": tree, "records": [], "bad_lines": 0, "errors": []}
    if err is not None:
        return {"found": True, "sha": sha, "tree": tree, "records": [], "bad_lines": 1, "errors": [err]}
    records, bad_lines, errors = parse_note_bytes(raw, expected_sha=sha, expected_tree=tree)
    return {"found": True, "sha": sha, "tree": tree, "records": records, "bad_lines": bad_lines, "errors": errors}


def _merge_cfg(cfg):
    merged = dict(DEFAULT_CFG)
    if cfg:
        for key, val in cfg.items():
            if val is not None:
                merged[key] = val
    return merged


def _record_sort_key(rec, on_target, idx):
    dt = parse_iso_z(rec["at"])
    ts = dt.timestamp() if dt is not None else 0.0
    return (ts, 1 if on_target else 0, idx)


def verdict(repo, notes_commit, sha, cfg=None, *, deadline=None, _depth=0):
    """Evaluate landing proof verdict for commit sha against notes_commit.

    Returns {"result": "PASS"|"FAIL"|"NOPROOF", "sha": sha, "reasons": [...],
             "records": [...], "bad_lines": int, ...}.
    """
    conf = _merge_cfg(cfg)
    full = resolve_commit(repo, sha, deadline=deadline)
    if not full:
        return {"result": "FAIL", "sha": sha, "reasons": [f"unknown commit {sha}"], "records": [], "bad_lines": 0}
    target_tree = commit_tree(repo, full, deadline=deadline)

    # 1. Gather records on T
    note_t = read_note(repo, notes_commit, full, deadline=deadline)
    bad_lines = note_t["bad_lines"]
    tagged = [(rec, True, i) for i, rec in enumerate(note_t["records"])]

    # Find newest PASS gate record on T to inspect covers
    pass_gates = [
        (rec, i) for i, rec in enumerate(note_t["records"])
        if rec["kind"] == "gate" and rec["verdict"] == "PASS"
    ]
    if pass_gates:
        newest_pass_gate = max(pass_gates, key=lambda pair: _record_sort_key(pair[0], True, pair[1]))[0]
        seen_covered = set()
        for cov_sha in newest_pass_gate.get("covers") or ():
            if cov_sha == full or cov_sha in seen_covered:
                continue
            seen_covered.add(cov_sha)
            if not is_ancestor(repo, cov_sha, full, deadline=deadline):
                continue
            cov_note = read_note(repo, notes_commit, cov_sha, deadline=deadline)
            bad_lines += cov_note["bad_lines"]
            for j, rec in enumerate(cov_note["records"]):
                if rec["kind"] == "review":
                    tagged.append((rec, False, j))

    # 2. Keep only the newest record per (kind, by)
    kept_map = {}
    for rec, on_t, idx in tagged:
        key = (rec["kind"], rec["by"])
        rank = _record_sort_key(rec, on_t, idx)
        prev = kept_map.get(key)
        if prev is None or rank >= prev[0]:
            kept_map[key] = (rank, rec)

    kept_records = [pair[1] for _, pair in sorted(kept_map.items(), key=lambda kv: kv[0])]

    direct_result = None
    reasons = []
    if not kept_records:
        direct_result = "NOPROOF"
        reasons = ["no proof records"]
    else:
        gates = [(rank, rec) for (kind, _by), (rank, rec) in kept_map.items() if kind == "gate"]
        reviews = [rec for (kind, _by), (_rank, rec) in kept_map.items() if kind == "review"]

        require_gate = bool(conf.get("require_gate", True))
        min_reviews = int(conf.get("min_reviews", 1))

        if require_gate:
            if not gates:
                reasons.append("missing gate PASS")
            else:
                newest_gate = max(gates, key=lambda item: item[0])[1]
                if newest_gate["verdict"] != "PASS":
                    reasons.append(f"newest gate verdict is FAIL (by={newest_gate['by']})")
                gate_obj = newest_gate.get("gate") or {}
                if gate_obj.get("result") != "pass":
                    reasons.append(f"newest gate result is {gate_obj.get('result')!r}")
                tests_obj = newest_gate.get("tests") or {}
                if tests_obj.get("failed", 0) != 0:
                    reasons.append(f"newest gate has tests.failed={tests_obj.get('failed')}")

        failed_reviews = [r for r in reviews if r["verdict"] == "FAIL"]
        for r in failed_reviews:
            reasons.append(f"review FAIL by {r['by']}")

        passed_reviewers = {r["by"] for r in reviews if r["verdict"] == "PASS"}
        if len(passed_reviewers) < min_reviews:
            reasons.append(f"insufficient reviews: {len(passed_reviewers)} < {min_reviews}")

        direct_result = "PASS" if not reasons else "FAIL"

    if direct_result == "PASS":
        return {
            "result": "PASS",
            "sha": full,
            "reasons": [],
            "records": kept_records,
            "bad_lines": bad_lines,
        }

    # 5. Merge rescue: merge commit T passes when tree(T) == tree(P) for a non-first parent P that passes
    if conf.get("merge_rescue", True) and _depth < MAX_RESCUE_DEPTH and target_tree:
        parents = commit_parents(repo, full, deadline=deadline)
        if len(parents) >= 2:
            for parent in parents[1:]:
                p_tree = commit_tree(repo, parent, deadline=deadline)
                if p_tree and p_tree == target_tree:
                    p_res = verdict(repo, notes_commit, parent, conf, deadline=deadline, _depth=_depth + 1)
                    if p_res["result"] == "PASS":
                        return {
                            "result": "PASS",
                            "sha": full,
                            "reasons": [],
                            "records": p_res["records"],
                            "bad_lines": bad_lines + p_res["bad_lines"],
                            "rescued_from": parent,
                        }

    return {
        "result": direct_result,
        "sha": full,
        "reasons": reasons,
        "records": kept_records,
        "bad_lines": bad_lines,
    }


def _path_allowed(path, allow_paths):
    for pat in allow_paths:
        if pat.endswith("/"):
            if path.startswith(pat):
                return True
        elif path == pat:
            return True
    return False


def _changed_paths(repo, parent, child, *, deadline=None):
    proc = git_run(
        repo,
        ["diff-tree", "--no-commit-id", "--name-only", "-r", "--no-renames", "-z", parent, child],
        deadline=deadline, binary=True,
    )
    if proc.returncode != 0:
        raise ProofGitError(f"git diff-tree failed for {parent}..{child}")
    raw = proc.stdout
    if not raw:
        return []
    return [part.decode("utf-8", "surrogateescape") for part in raw.split(b"\0") if part]


def merge_land_check(repo, notes_commit, sha, old_tip, cfg=None, *, deadline=None):
    """Accept a land-tool merge: sha has exactly two parents, the first is the
    ref's old tip, the second (the reviewed candidate) passes verdict(), and no
    path in sha differs from both parents (so the merge adds no edits of its own;
    a hand-resolved conflict counts as an edit). Returns {"allowed", "candidate",
    "reason"}; reason is None when sha is not a merge at all.
    """
    conf = _merge_cfg(cfg)
    if not conf.get("merge_land", True):
        return {"allowed": False, "candidate": None, "reason": None}
    full = resolve_commit(repo, sha, deadline=deadline)
    parents = commit_parents(repo, full, deadline=deadline) if full else []
    if len(parents) < 2:
        return {"allowed": False, "candidate": None, "reason": None}
    if len(parents) != 2:
        return {"allowed": False, "candidate": None, "reason": f"merge {full[:12]} has {len(parents)} parents (merge_land takes two)"}
    first, cand = parents
    old_full = None if is_zero_sha(old_tip) else resolve_commit(repo, old_tip, deadline=deadline)
    if not old_full or first != old_full:
        return {"allowed": False, "candidate": cand,
                "reason": f"merge {full[:12]} first parent {first[:12]} is not the old tip"}
    res = verdict(repo, notes_commit, cand, conf, deadline=deadline)
    if res["result"] != "PASS":
        return {"allowed": False, "candidate": cand,
                "reason": f"merge candidate {cand[:12]} is {res['result']}"}
    edited = sorted(set(_changed_paths(repo, first, full, deadline=deadline))
                    & set(_changed_paths(repo, cand, full, deadline=deadline)))
    if edited:
        # Both sides edited these paths. Content equal to git's own clean
        # auto-merge is not an edit of the merge's own; a conflicting merge
        # (merge-tree exit 1) gets no such allowance, so hand-resolved hunks
        # still need proof on the merge itself.
        auto = git_run(repo, ["merge-tree", "--write-tree", "--no-messages", first, cand], deadline=deadline)
        if auto.returncode == 0 and auto.stdout.strip():
            auto_tree = auto.stdout.split()[0]
            differs = set(_changed_paths(repo, auto_tree, full, deadline=deadline))
            edited = [p for p in edited if p in differs]
    if edited:
        return {"allowed": False, "candidate": cand,
                "reason": f"merge {full[:12]} changes path(s) matching neither parent: {', '.join(edited[:5])}"}
    return {"allowed": True, "candidate": cand, "reason": None}


def allow_paths_walk(repo, notes_commit, sha, cfg=None, *, deadline=None):
    """Accept when first-parent ancestors of sha, at most N back, reach a PASS commit C
    and every commit in C..sha is single-parent and only touches allow_paths.
    """
    conf = _merge_cfg(cfg)
    allow_paths = [p for p in (conf.get("allow_paths") or []) if p]
    max_commits = int(conf.get("allow_paths_max_commits", 16))
    if not allow_paths or max_commits <= 0:
        return {"allowed": False, "base_commit": None, "commits_walked": 0, "reason": "allow_paths disabled"}

    cur = resolve_commit(repo, sha, deadline=deadline)
    if not cur:
        return {"allowed": False, "base_commit": None, "commits_walked": 0, "reason": f"unknown commit {sha}"}

    for step in range(1, max_commits + 1):
        parents = commit_parents(repo, cur, deadline=deadline)
        if len(parents) != 1:
            return {
                "allowed": False,
                "base_commit": None,
                "commits_walked": step - 1,
                "reason": f"commit {cur[:12]} has {len(parents)} parents (allow_paths requires linear history)",
            }
        parent = parents[0]
        paths = _changed_paths(repo, parent, cur, deadline=deadline)
        if not paths or not all(_path_allowed(p, allow_paths) for p in paths):
            bad = [p for p in paths if not _path_allowed(p, allow_paths)]
            detail = f"touches disallowed path(s): {', '.join(bad[:5])}" if bad else "empty commit"
            return {
                "allowed": False,
                "base_commit": None,
                "commits_walked": step - 1,
                "reason": f"commit {cur[:12]} {detail}",
            }
        cur = parent
        res = verdict(repo, notes_commit, cur, conf, deadline=deadline)
        if res["result"] == "PASS":
            return {
                "allowed": True,
                "base_commit": cur,
                "commits_walked": step,
                "reason": None,
                "base_verdict": res,
            }

    return {
        "allowed": False,
        "base_commit": None,
        "commits_walked": max_commits,
        "reason": f"allow_paths exceeded max_commits={max_commits} without reaching a PASS commit",
    }


def _parse_bool(val, default):
    if val is None:
        return default
    low = str(val).strip().lower()
    if low in ("1", "true", "yes", "on"):
        return True
    if low in ("0", "false", "no", "off"):
        return False
    return default


def read_git_config(repo, *, deadline=None):
    """Read cfn-proof.* git config keys from repo (or GIT_DIR when repo is None)."""
    cfg = dict(DEFAULT_CFG)

    def _get(key):
        proc = git_run(repo, ["config", "--get", key], deadline=deadline)
        return proc.stdout.strip() if proc.returncode == 0 else None

    def _get_all(key):
        proc = git_run(repo, ["config", "--get-all", key], deadline=deadline)
        if proc.returncode != 0:
            return None
        vals = [ln.strip() for ln in proc.stdout.splitlines() if ln.strip()]
        return vals

    mode = _get("cfn-proof.mode")
    if mode in ("enforce", "warn", "off"):
        cfg["mode"] = mode

    protected = _get_all("cfn-proof.protected")
    if protected:
        cfg["protected"] = protected

    min_rev = _get("cfn-proof.min-reviews")
    if min_rev is not None:
        try:
            cfg["min_reviews"] = max(0, int(min_rev))
        except ValueError:
            pass

    req_gate = _get("cfn-proof.require-gate")
    if req_gate is not None:
        cfg["require_gate"] = _parse_bool(req_gate, True)

    allow_paths = _get_all("cfn-proof.allow-paths")
    if allow_paths is not None:
        cfg["allow_paths"] = allow_paths

    max_commits = _get("cfn-proof.allow-paths-max-commits")
    if max_commits is not None:
        try:
            cfg["allow_paths_max_commits"] = max(0, int(max_commits))
        except ValueError:
            pass

    notes_ref = _get("cfn-proof.notes-ref")
    if notes_ref:
        cfg["notes_ref"] = notes_ref

    merge_rescue = _get("cfn-proof.merge-rescue")
    if merge_rescue is not None:
        cfg["merge_rescue"] = _parse_bool(merge_rescue, True)

    merge_land = _get("cfn-proof.merge-land")
    if merge_land is not None:
        cfg["merge_land"] = _parse_bool(merge_land, True)

    return cfg
