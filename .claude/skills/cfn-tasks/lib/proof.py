"""CLI verbs for landing proof records (`cfn-tasks proof ...`).

Exit codes:
  0: ok / PASS
  1: no note (`show`), FAIL/NOPROOF (`verify`), not a verdict file (`import-review`)
  2: bad input / validation error
  3: git error or push failed after retries
"""
import json
import os
import re
import sys
import time

import proof_format as pf
from ledger import actor as resolve_actor, iso

VERDICT_LINE_RE = re.compile(r"^(?:# )?(PASS|FAIL) ([0-9a-fA-F]{40}|[0-9a-fA-F]{64})$")
ROUND_RE = re.compile(r"(?:^|[_-])(R\d+)(?:[_.-]|$)")
APPEND_RETRIES = 3
PUSH_RETRIES = 3


class ProofInputError(Exception):
    """Bad CLI arguments or invalid proof record (exit 2)."""


class ProofNotFound(Exception):
    """Missing note or non-verdict file (exit 1)."""


def _proof_cfg(policy):
    base = dict(pf.DEFAULT_CFG)
    pconf = (policy or {}).get("proof")
    if isinstance(pconf, dict):
        for k, v in pconf.items():
            if v is not None:
                base[k] = v
    return base


def _notes_ref(policy):
    return _proof_cfg(policy)["notes_ref"]


def _current_notes_commit(repo, notes_ref):
    proc = pf.git_run(repo, ["rev-parse", "--verify", "-q", notes_ref])
    if proc.returncode != 0:
        return None
    sha = proc.stdout.strip()
    return sha if pf.is_sha(sha) else None


def _load_json_file(path, label):
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError) as exc:
        raise ProofInputError(f"invalid {label} ({path}): {exc}") from exc
    if not isinstance(data, dict):
        raise ProofInputError(f"invalid {label} ({path}): expected JSON object")
    return data


def _append_note_line(repo, notes_ref, sha, line):
    """Append one compact JSONL line to sha's proof note, retrying on a lost lock race."""
    notes_commit = _current_notes_commit(repo, notes_ref)
    found, raw, err = pf.read_note_blob(repo, notes_commit, sha)
    if err:
        raise ProofInputError(f"existing note invalid: {err}")
    existing_bytes = raw or b""
    new_bytes = (line + "\n").encode("utf-8")
    if len(existing_bytes) + len(new_bytes) > pf.MAX_NOTE_BYTES:
        raise ProofInputError(f"note would exceed {pf.MAX_NOTE_BYTES} bytes")
    existing_lines = sum(1 for ln in existing_bytes.splitlines() if ln.strip())
    if existing_lines + 1 > pf.MAX_NOTE_LINES:
        raise ProofInputError(f"note would exceed {pf.MAX_NOTE_LINES} lines")

    last_err = ""
    for attempt in range(APPEND_RETRIES):
        proc = pf.git_run(repo, ["notes", f"--ref={notes_ref}", "append", "--no-separator", "-m", line, sha])
        if proc.returncode == 0:
            return
        stderr = proc.stderr.strip()
        if "unknown option" in stderr or "unrecognized" in stderr:
            proc = pf.git_run(repo, ["notes", f"--ref={notes_ref}", "append", "-m", line, sha])
            if proc.returncode == 0:
                return
            stderr = proc.stderr.strip()
        last_err = stderr
        if attempt + 1 < APPEND_RETRIES and any(tok in stderr.lower() for tok in ("lock", "cannot lock", "race")):
            time.sleep(0.05 * (attempt + 1))
            continue
        break
    raise pf.ProofGitError(f"git notes append failed: {last_err}")


def fetch_notes(repo, remote, notes_ref):
    """Fetch remote proof notes and merge via cat_sort_uniq."""
    if not remote or remote.startswith("-"):
        raise ProofInputError(f"invalid remote: {remote!r}")
    remote_ref = f"{notes_ref}-remote"
    ls = pf.git_run(repo, ["ls-remote", "--exit-code", remote, notes_ref])
    if ls.returncode == 2:
        return False
    if ls.returncode != 0:
        raise pf.ProofGitError(f"git ls-remote {remote} failed: {ls.stderr.strip()}")

    proc = pf.git_run(repo, ["fetch", "--quiet", remote, f"+{notes_ref}:{remote_ref}"])
    if proc.returncode != 0:
        raise pf.ProofGitError(f"git fetch {remote} notes failed: {proc.stderr.strip()}")

    local_exists = _current_notes_commit(repo, notes_ref) is not None
    if not local_exists:
        upd = pf.git_run(repo, ["update-ref", notes_ref, remote_ref])
        if upd.returncode != 0:
            raise pf.ProofGitError(f"git update-ref {notes_ref} failed: {upd.stderr.strip()}")
        return True

    merge = pf.git_run(repo, ["notes", f"--ref={notes_ref}", "merge", "-s", "cat_sort_uniq", remote_ref])
    if merge.returncode != 0:
        raise pf.ProofGitError(f"git notes merge failed: {merge.stderr.strip()}")
    return True


def push_notes(repo, remote, notes_ref):
    """Push proof notes to remote; on non-fast-forward rejection, fetch+merge and retry (max 3)."""
    if not remote or remote.startswith("-"):
        raise ProofInputError(f"invalid remote: {remote!r}")
    if _current_notes_commit(repo, notes_ref) is None:
        raise pf.ProofGitError(f"no local notes ref {notes_ref} to push")

    last_err = ""
    for attempt in range(PUSH_RETRIES + 1):
        proc = pf.git_run(repo, ["push", remote, f"{notes_ref}:{notes_ref}"])
        if proc.returncode == 0:
            return
        stderr = proc.stderr.strip()
        last_err = stderr
        low = stderr.lower()
        non_ff = any(tok in low for tok in ("non-fast-forward", "fetch first", "[rejected]", "cannot lock ref"))
        if non_ff and "refused notes rewrite" not in low and attempt < PUSH_RETRIES:
            fetch_notes(repo, remote, notes_ref)
            continue
        break
    raise pf.ProofGitError(f"git push {remote} {notes_ref} failed: {last_err}")


def cmd_add(args, repo, policy, now):
    sha = args.sha.lower() if isinstance(args.sha, str) else ""
    if not pf.is_sha(sha):
        raise ProofInputError(f"sha must be full 40 or 64 hex, got {args.sha!r}")
    resolved = pf.resolve_commit(repo, sha)
    if not resolved or resolved != sha:
        raise ProofInputError(f"commit not found in repo: {sha}")
    tree = pf.commit_tree(repo, sha)
    if not tree:
        raise pf.ProofGitError(f"could not read tree for commit {sha}")

    if args.kind not in ("gate", "review"):
        raise ProofInputError(f"kind must be gate or review, got {args.kind!r}")
    if args.verdict not in ("PASS", "FAIL"):
        raise ProofInputError(f"verdict must be PASS or FAIL, got {args.verdict!r}")
    if not pf.is_valid_id(args.by):
        raise ProofInputError(f"invalid --by id: {args.by!r}")

    rec = {
        "v": 1,
        "sha": sha,
        "tree": tree,
        "kind": args.kind,
        "verdict": args.verdict,
        "by": args.by,
        "actor": resolve_actor(),
        "at": iso(now),
    }

    if args.kind == "gate":
        if not args.tests_json:
            raise ProofInputError("--tests-json is required for --kind gate")
        if not args.gate_json:
            raise ProofInputError("--gate-json is required for --kind gate")
        if args.review_file or args.round:
            raise ProofInputError("--review-file/--round are only valid for --kind review")
        rec["tests"] = _load_json_file(args.tests_json, "--tests-json")
        rec["gate"] = _load_json_file(args.gate_json, "--gate-json")
        if args.covers:
            covers = [c.lower() for c in args.covers]
            for c in covers:
                if not pf.is_sha(c):
                    raise ProofInputError(f"invalid --covers sha: {c!r}")
            rec["covers"] = covers
    else:
        if args.tests_json or args.gate_json or args.covers:
            raise ProofInputError("--tests-json/--gate-json/--covers are only valid for --kind gate")
        review_obj = {}
        if args.review_file:
            review_obj["file"] = args.review_file
        if args.round:
            review_obj["round"] = args.round
        if review_obj:
            rec["review"] = review_obj

    if args.base:
        base_sha = args.base.lower()
        if not pf.is_sha(base_sha):
            raise ProofInputError(f"invalid --base sha: {args.base!r}")
        rec["base"] = base_sha
    if args.note is not None:
        rec["note"] = args.note

    errors = pf.validate_record(rec, expected_sha=sha, expected_tree=tree)
    if errors:
        raise ProofInputError("; ".join(errors))

    line = json.dumps(rec, separators=(",", ":"), ensure_ascii=True)
    notes_ref = _notes_ref(policy)
    _append_note_line(repo, notes_ref, sha, line)

    if args.push:
        push_notes(repo, args.push, notes_ref)

    print(f"ADDED {args.kind} {args.verdict} {sha} by={args.by}")
    return 0


def cmd_show(args, repo, policy):
    sha = pf.resolve_commit(repo, args.sha)
    if not sha:
        raise ProofInputError(f"unknown commit: {args.sha!r}")
    notes_ref = _notes_ref(policy)
    notes_commit = _current_notes_commit(repo, notes_ref)
    data = pf.read_note(repo, notes_commit, sha)
    if not data["found"]:
        if args.json:
            print(json.dumps({"sha": sha, "tree": data["tree"], "records": [], "bad_lines": 0}, indent=2))
        else:
            print(f"no proof note for {sha}")
        return 1
    if args.json:
        print(json.dumps({
            "sha": sha,
            "tree": data["tree"],
            "records": data["records"],
            "bad_lines": data["bad_lines"],
        }, indent=2))
    else:
        for rec in data["records"]:
            print(json.dumps(rec, separators=(",", ":"), ensure_ascii=True))
        print(f"records={len(data['records'])} bad_lines={data['bad_lines']}")
    return 0


def cmd_verify(args, repo, policy):
    sha = pf.resolve_commit(repo, args.sha)
    if not sha:
        raise ProofInputError(f"unknown commit: {args.sha!r}")
    cfg = _proof_cfg(policy)
    if args.notes_commit:
        notes_commit = pf.resolve_commit(repo, args.notes_commit)
        if not notes_commit:
            raise ProofInputError(f"unknown --notes-commit: {args.notes_commit!r}")
    else:
        notes_commit = _current_notes_commit(repo, cfg["notes_ref"])
    res = pf.verdict(repo, notes_commit, sha, cfg)
    if args.json:
        print(json.dumps(res, indent=2))
    else:
        reasons_s = ", ".join(res["reasons"])
        extra = ""
        if res["bad_lines"]:
            extra += f" bad_lines={res['bad_lines']}"
        if res.get("rescued_from"):
            extra += f" rescued_from={res['rescued_from']}"
        print(f"PROOF {res['result']} {sha} reasons=[{reasons_s}]{extra}")
    return 0 if res["result"] == "PASS" else 1


def _derive_reviewer_by(path):
    stem = os.path.splitext(os.path.basename(path))[0]
    parts = [p for p in re.split(r"[^A-Za-z0-9._-]+", stem) if p]
    token = parts[-1].lower() if parts else "unknown"
    candidate = f"review:{token}"
    if pf.is_valid_id(candidate):
        return candidate
    return "review:imported"


def cmd_import_review(args, repo, policy, now):
    target_repo = args.repo or repo
    path = args.file
    if not os.path.isfile(path):
        raise ProofInputError(f"review file not found: {path}")
    first_line = None
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                stripped = line.strip()
                if stripped:
                    first_line = stripped
                    break
    except OSError as exc:
        raise ProofInputError(f"cannot read {path}: {exc}") from exc

    if not first_line:
        print(f"not a verdict file: {path}", file=sys.stderr)
        return 1
    match = VERDICT_LINE_RE.fullmatch(first_line)
    if not match:
        print(f"not a verdict file: {path}", file=sys.stderr)
        return 1

    verdict_val, raw_sha = match.group(1), match.group(2).lower()
    sha = pf.resolve_commit(target_repo, raw_sha)
    if not sha or sha != raw_sha:
        raise ProofInputError(f"commit from review file not found in repo {target_repo}: {raw_sha}")
    tree = pf.commit_tree(target_repo, sha)
    if not tree:
        raise pf.ProofGitError(f"could not read tree for commit {sha}")

    by_id = args.by or _derive_reviewer_by(path)
    if not pf.is_valid_id(by_id):
        raise ProofInputError(f"invalid --by id: {by_id!r}")

    review_meta = {"file": path}
    round_val = args.round
    if not round_val:
        rm = ROUND_RE.search(os.path.basename(path))
        if rm:
            round_val = rm.group(1)
    if round_val:
        review_meta["round"] = round_val

    rec = {
        "v": 1,
        "sha": sha,
        "tree": tree,
        "kind": "review",
        "verdict": verdict_val,
        "by": by_id,
        "actor": resolve_actor(),
        "at": iso(now),
        "review": review_meta,
    }
    errors = pf.validate_record(rec, expected_sha=sha, expected_tree=tree)
    if errors:
        raise ProofInputError("; ".join(errors))

    notes_ref = _notes_ref(policy)
    line = json.dumps(rec, separators=(",", ":"), ensure_ascii=True)
    _append_note_line(target_repo, notes_ref, sha, line)
    if args.push:
        push_notes(target_repo, args.push, notes_ref)
    print(f"IMPORTED review {verdict_val} {sha} by={by_id} file={path}")
    return 0


def cmd_list(args, repo, policy):
    since_dt = None
    if args.since:
        since_dt = pf.parse_iso_z(args.since)
        if since_dt is None:
            raise ProofInputError(f"--since must be ISO-8601 UTC ending in Z: {args.since!r}")
    cfg = _proof_cfg(policy)
    notes_ref = cfg["notes_ref"]
    notes_commit = _current_notes_commit(repo, notes_ref)
    if not notes_commit:
        if args.json:
            print("[]")
        return 0
    proc = pf.git_run(repo, ["notes", f"--ref={notes_ref}", "list"])
    if proc.returncode != 0:
        raise pf.ProofGitError(f"git notes list failed: {proc.stderr.strip()}")

    rows = []
    for line in proc.stdout.splitlines():
        parts = line.split()
        if len(parts) != 2:
            continue
        target_sha = parts[1]
        res = pf.verdict(repo, notes_commit, target_sha, cfg)
        latest_dt = None
        latest_at = None
        for rec in res["records"]:
            dt = pf.parse_iso_z(rec["at"])
            if dt is not None and (latest_dt is None or dt > latest_dt):
                latest_dt = dt
                latest_at = rec["at"]
        if since_dt is not None:
            if latest_dt is None or latest_dt < since_dt:
                continue
        rows.append({
            "sha": target_sha,
            "result": res["result"],
            "reasons": res["reasons"],
            "bad_lines": res["bad_lines"],
            "latest_at": latest_at,
        })
    rows.sort(key=lambda r: r["sha"])
    if args.json:
        print(json.dumps(rows, indent=2))
    else:
        for row in rows:
            print(f"{row['sha']} {row['result']}")
    return 0


def run_cli(args, repo, policy, now):
    """Dispatch `cfn-tasks proof <subcommand>` and return its exit code (0/1/2/3)."""
    try:
        sub = args.proof_cmd
        if sub == "add":
            return cmd_add(args, repo, policy, now)
        if sub == "show":
            return cmd_show(args, repo, policy)
        if sub == "verify":
            return cmd_verify(args, repo, policy)
        if sub == "fetch":
            fetch_notes(repo, args.remote, _notes_ref(policy))
            print(f"FETCHED {_notes_ref(policy)} from {args.remote}")
            return 0
        if sub == "push":
            push_notes(repo, args.remote, _notes_ref(policy))
            print(f"PUSHED {_notes_ref(policy)} to {args.remote}")
            return 0
        if sub == "import-review":
            return cmd_import_review(args, repo, policy, now)
        if sub == "list":
            return cmd_list(args, repo, policy)
        raise ProofInputError(f"unknown proof verb: {sub!r}")
    except ProofInputError as exc:
        print(f"cfn-tasks proof: {exc}", file=sys.stderr)
        return 2
    except ProofNotFound as exc:
        print(f"cfn-tasks proof: {exc}", file=sys.stderr)
        return 1
    except pf.ProofGitError as exc:
        print(f"cfn-tasks proof: {exc}", file=sys.stderr)
        return 3
