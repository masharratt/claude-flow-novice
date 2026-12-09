"""Policy: template defaults deep-merged with the project's policy file, then validated.

Resolution (first wins): CFN_TASKS_POLICY > git config cfn-tasks.policy > <main worktree>/.cfn-tasks/policy.json.
A policy file may hold {"extends": "<path>"} (~ expanded, relative = from that file's directory):
the target is loaded first and this file's other keys are overlaid on it (chains allowed, cycles refused).
"""
import json
import os

from landprobe import NAME as LAND_PROBE, PROOF_NAME as LAND_PROOF_PROBE
from ledger import STAGES, LedgerError, git, main_root

BUILTIN_PROBES = (LAND_PROBE, LAND_PROOF_PROBE)

TEMPLATE = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "templates", "policy.json")
STAGE_KEYS = {"sla_minutes", "sla_start", "sla_verdict", "owner_role", "fallback_role", "probe", "action",
              "action_mode"}
OVERRIDE_MATCH_KEYS = {"group", "kind"}
MAX_EXTENDS_DEPTH = 8


def _merge(base, override):
    for key, value in override.items():
        if isinstance(value, dict) and isinstance(base.get(key), dict):
            _merge(base[key], value)
        else:
            base[key] = value
    return base


def resolve_policy(repo):
    """(path, rule) of the project's policy file."""
    explicit = os.environ.get("CFN_TASKS_POLICY")
    if explicit:
        return explicit, "CFN_TASKS_POLICY"
    configured = git(repo, "config", "--get", "cfn-tasks.policy", check=False).stdout.strip()
    if configured:
        path = os.path.expanduser(configured)
        if not os.path.isabs(path):
            path = os.path.join(main_root(repo), path)
        return path, "git config cfn-tasks.policy"
    return os.path.join(main_root(repo), ".cfn-tasks", "policy.json"), "repo default .cfn-tasks/policy.json"


def policy_path(repo):
    return resolve_policy(repo)[0]


def _read(path, seen):
    """(data with extends applied, chain of files read, outermost first)."""
    if path in seen or len(seen) >= MAX_EXTENDS_DEPTH:
        raise LedgerError(f"policy extends cycle or too deep unexpected=[{' -> '.join([*seen, path])}]")
    if not os.path.exists(path):
        raise LedgerError(f"policy extends target not found missing=[{path}] (from {seen[-1]})")
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError) as exc:
        raise LedgerError(f"policy unreadable: {path}: {exc}") from exc
    if not isinstance(data, dict):
        raise LedgerError(f"policy invalid: {path} unexpected=[not a JSON object]")
    target = data.pop("extends", None)
    if not target:
        return data, [path]
    target = os.path.expanduser(str(target))
    if not os.path.isabs(target):
        target = os.path.join(os.path.dirname(os.path.abspath(path)), target)
    base, chain = _read(target, [*seen, path])
    return _merge(base, data), [path, *chain]


def load(repo):
    with open(TEMPLATE, encoding="utf-8") as fh:
        policy = json.load(fh)
    path, rule = resolve_policy(repo)
    chain = []
    if os.path.exists(path):
        data, chain = _read(path, [])
        _merge(policy, data)
    policy["_source"] = {"policy": path, "policy_rule": rule, "policy_chain": chain}
    bad_stages = sorted(set(policy["stages"]) - set(STAGES))
    bad_disabled = sorted(set(policy["disabled_stages"]) - set(STAGES))
    bad_keys = sorted({f"{s}.{k}" for s, conf in policy["stages"].items() for k in (conf or {})} -
                      {f"{s}.{k}" for s in policy["stages"] for k in STAGE_KEYS})
    # A built-in probe name is a promise about what proof means; policy cannot swap its command.
    bad_probes = sorted(f"probes.{name}" for name in policy["probes"] if name in BUILTIN_PROBES)
    bad = bad_stages + bad_disabled + bad_keys + bad_probes + _bad_overrides(policy) + _bad_on_ready(policy)
    if bad:
        raise LedgerError(f"policy invalid: {path} unexpected=[{', '.join(bad)}]")
    return policy


def _bad_overrides(policy):
    out = []
    for i, entry in enumerate(policy.get("probe_overrides") or []):
        match = entry.get("match") if isinstance(entry, dict) else None
        ok = (isinstance(match, dict) and match and set(match) <= OVERRIDE_MATCH_KEYS
              and entry.get("stage") in STAGES and isinstance(entry.get("probe"), str) and entry["probe"])
        if not ok:
            out.append(f"probe_overrides[{i}]")
    return out


def _bad_on_ready(policy):
    """on_ready: null or a command string; on_ready_paused: bool; on_ready_timeout_s: int > 0."""
    out = []
    cmd = policy.get("on_ready")
    if cmd is not None and not (isinstance(cmd, str) and cmd.strip()):
        out.append("on_ready")
    if not isinstance(policy.get("on_ready_paused", False), bool):
        out.append("on_ready_paused")
    timeout = policy.get("on_ready_timeout_s", 120)
    if isinstance(timeout, bool) or not isinstance(timeout, int) or timeout <= 0:
        out.append("on_ready_timeout_s")
    return out


def stage_conf(policy, stage):
    return policy["stages"].get(stage) or {}


def override_probe(policy, task, stage):
    """The first probe_overrides entry matching this task (kind/group) and stage, or None."""
    for entry in policy.get("probe_overrides") or []:
        if entry["stage"] == stage and all(str(task.get(k) or "") == str(v) for k, v in entry["match"].items()):
            return entry["probe"]
    return None


def probe_for(policy, task, stage=None):
    """Probe for a task in a stage: a matching override first, else the stage's probe."""
    stage = stage or task["stage"]
    return override_probe(policy, task, stage) or stage_conf(policy, stage).get("probe")


def address(policy, owner):
    """Roles map to mailbox addresses; an owner that is not a role is already an address."""
    if not owner:
        return None
    return policy["roles"].get(owner, owner)
