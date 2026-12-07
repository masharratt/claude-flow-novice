"""Built-in git-landed probe: is a task's work on the main ref?

Landed when the sha is an ancestor of a freshly fetched main ref, or patch-equivalent
to it: every commit has a twin on main (git cherry, rebase shape) or the whole range
has the patch-id of one main commit (squash shape). A fetch failure or a ref older
than main_ref.max_ref_age_minutes is a probe failure, never "not landed".
"""
import re
import subprocess
import time

import proof_format as pf
from ledger import git

NAME = "git-landed"
PROOF_NAME = "git-landed-proof"


class ProbeFailure(Exception):
    pass


def _patch_ids(repo, args):
    """Patch ids of `git <args>` output, streamed straight into `git patch-id`.

    Diff bodies are bytes, not text: a binary-ish or latin-1 file (MDTWII: 0xea at byte
    14 045 836) must never be decoded, and a 14 MB diff is piped, never held in memory.
    """
    producer = subprocess.Popen(["git", "-C", repo, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    consumer = subprocess.Popen(["git", "-C", repo, "patch-id", "--stable"], stdin=producer.stdout,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    producer.stdout.close()  # patch-id owns the pipe now; producer gets SIGPIPE if it exits early
    out, pid_err = consumer.communicate()
    prod_err = producer.stderr.read()
    producer.stderr.close()
    producer_rc = producer.wait()
    # Consumer first: when patch-id dies early the producer only sees SIGPIPE, which is not the cause.
    if consumer.returncode != 0:
        raise ProbeFailure(f"git patch-id failed (exit {consumer.returncode}): "
                           f"{pid_err.decode('utf-8', 'replace').strip()[:200]}")
    if producer_rc != 0:
        raise ProbeFailure(f"git {' '.join(args)} failed: {prod_err.decode('utf-8', 'replace').strip()[:200]}")
    # patch-id output is "<patch-id> <commit-id>" hex pairs: ASCII by construction.
    return [line.split()[0] for line in out.decode("ascii", "replace").splitlines() if line.strip()]


def reflog_age(repo, ref):
    """Seconds since the ref's own newest reflog entry (not FETCH_HEAD, which any fetch touches)."""
    out = git(repo, "log", "-g", "-n1", "--date=unix", "--format=%gd", ref, check=False).stdout.strip()
    match = re.search(r"@\{(\d+)\}$", out)
    if not match:
        raise ProbeFailure(f"ref age unknown missing=[reflog for {ref}]")
    return max(0, int(time.time()) - int(match.group(1)))


def main_ref(repo, policy):
    """Fetch (when policy says so) and return (ref, main_sha, ref_age_seconds)."""
    conf = policy["main_ref"]
    remote, branch = conf.get("remote") or "", conf["branch"]
    if not remote:
        ref = f"refs/heads/{branch}"
        sha = git(repo, "rev-parse", "--verify", "-q", ref, check=False).stdout.strip()
        if not sha:
            raise ProbeFailure(f"main ref missing=[{ref}]")
        return ref, sha, 0
    ref = f"refs/remotes/{remote}/{branch}"
    if conf.get("fetch", True):
        # A successful fetch proves the ref current now (git writes no reflog entry when
        # the ref did not move, so the reflog cannot show this); a failed fetch is a failure.
        proc = git(repo, "fetch", "--quiet", remote, f"+refs/heads/{branch}:{ref}", check=False)
        if proc.returncode != 0:
            raise ProbeFailure(f"fetch failed {remote}/{branch}: {proc.stderr.strip()[:200]}")
        age = 0
    else:
        age = reflog_age(repo, ref)
        max_age = conf.get("max_ref_age_minutes")
        if max_age is not None and age > int(max_age) * 60:
            raise ProbeFailure(f"stale ref {ref}: reflog says last updated {age}s ago, max_ref_age_minutes={max_age}")
    sha = git(repo, "rev-parse", "--verify", "-q", ref, check=False).stdout.strip()
    if not sha:
        raise ProbeFailure(f"main ref missing=[{ref}]")
    return ref, sha, age


def check_one(repo, policy, ref, task):
    """Facts for one task. {"error": ...} marks a per-task probe failure."""
    refs = task.get("refs") or {}
    sha = refs.get("sha")
    if not sha and refs.get("branch"):
        sha = git(repo, "rev-parse", "--verify", "-q", refs["branch"], check=False).stdout.strip() or None
    if not sha:
        return {"landed": False, "missing": ["refs.sha or refs.branch"]}
    if git(repo, "cat-file", "-e", f"{sha}^{{commit}}", check=False).returncode != 0:
        return {"error": f"sha {sha[:12]} not in repo"}
    full = git(repo, "rev-parse", sha).stdout.strip()
    facts = {"sha": full}
    if git(repo, "merge-base", "--is-ancestor", full, ref, check=False).returncode == 0:
        return {**facts, "landed": True, "method": "ancestor"}
    cherry = git(repo, "cherry", ref, full, check=False)
    if cherry.returncode != 0:
        return {"error": f"git cherry failed: {cherry.stderr.strip()[:200]}"}
    marks = [line[:1] for line in cherry.stdout.splitlines() if line.strip()]
    if marks and all(m == "-" for m in marks):
        return {**facts, "landed": True, "method": "cherry"}
    base = git(repo, "merge-base", ref, full, check=False).stdout.strip()
    if base:
        whole = _patch_ids(repo, ["diff", base, full])
        scan = str(int(policy["squash_scan_commits"]))
        if whole and whole[0] in set(_patch_ids(repo, ["log", "-p", "-n", scan, f"{base}..{ref}"])):
            return {**facts, "landed": True, "method": "patch-id"}
    unmatched = marks.count("+")
    return {**facts, "landed": False,
            "missing": [f"{full[:12]} on {ref} ({unmatched} commit(s) without a patch-equivalent)"]}


def _proof_cfg(policy):
    cfg = dict(pf.DEFAULT_CFG)
    pconf = (policy or {}).get("proof")
    if isinstance(pconf, dict):
        for k, v in pconf.items():
            if v is not None:
                cfg[k] = v
    return cfg


def _landing_commit_for(repo, ref, sha, method, policy):
    """Best-effort commit on ref that landed sha (e.g. merge commit or cherry/squash twin)."""
    if method == "ancestor":
        anc = git(repo, "rev-list", "--ancestry-path", "--merges", "--reverse", f"{sha}..{ref}", check=False)
        if anc.returncode == 0:
            fp = set(git(repo, "rev-list", "--first-parent", f"{sha}..{ref}", check=False).stdout.splitlines())
            for cand in anc.stdout.splitlines():
                if cand in fp:
                    return cand
    elif method in ("cherry", "patch-id"):
        base = git(repo, "merge-base", ref, sha, check=False).stdout.strip()
        if base:
            whole = _patch_ids(repo, ["diff", base, sha])
            if whole:
                scan = str(int(policy["squash_scan_commits"]))
                producer = subprocess.Popen(["git", "-C", repo, "log", "-p", "-n", scan, f"{base}..{ref}"],
                                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                consumer = subprocess.Popen(["git", "-C", repo, "patch-id", "--stable"],
                                            stdin=producer.stdout, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                producer.stdout.close()
                out, _ = consumer.communicate()
                producer.stderr.close()
                producer.wait()
                if consumer.returncode == 0:
                    for line in out.decode("ascii", "replace").splitlines():
                        parts = line.split()
                        if len(parts) == 2 and parts[0] == whole[0]:
                            return parts[1]
    return None


def _attach_proof(repo, policy, ref, facts):
    """Attach best-effort proof verdict when landed is true; errors become {result: ERROR}."""
    if facts.get("landed") is not True:
        return
    try:
        cfg = _proof_cfg(policy)
        notes_commit = git(repo, "rev-parse", "--verify", "-q", cfg["notes_ref"], check=False).stdout.strip() or None
        sha = facts.get("sha")
        res = pf.verdict(repo, notes_commit, sha, cfg)
        if res["result"] != "PASS":
            landed_commit = _landing_commit_for(repo, ref, sha, facts.get("method"), policy)
            if landed_commit and landed_commit != sha:
                alt = pf.verdict(repo, notes_commit, landed_commit, cfg)
                if alt["result"] == "PASS":
                    res = {**alt, "checked_commit": landed_commit}
        facts["proof"] = res
    except Exception:
        facts["proof"] = {"result": "ERROR"}


def run(repo, policy, tasks):
    """Probe protocol: tasks (list of dicts) -> {task_id: facts}. Raises ProbeFailure."""
    ref, main_sha, age = main_ref(repo, policy)
    out = {}
    for task in tasks:
        facts = check_one(repo, policy, ref, task)
        _attach_proof(repo, policy, ref, facts)
        facts.update({"probe": NAME, "ref": ref, "main_sha": main_sha, "ref_age_seconds": age})
        out[task["id"]] = facts
    return out


def run_proof(repo, policy, tasks):
    """Built-in git-landed-proof probe: git-landed AND proof verdict PASS."""
    out = run(repo, policy, tasks)
    for task_id, facts in out.items():
        facts["probe"] = PROOF_NAME
        if facts.get("error") or facts.get("landed") is not True:
            continue
        proof = facts.get("proof")
        if not isinstance(proof, dict) or proof.get("result") != "PASS":
            sha = facts.get("sha") or task_id
            facts["landed"] = False
            facts["missing"] = [f"PASS proof for {sha}"]
    return out
