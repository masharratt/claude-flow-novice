"""Policy: template defaults deep-merged with the project's policy file, then validated."""
import json
import os

from landprobe import NAME as LAND_PROBE
from ledger import STAGES, LedgerError, main_root

BUILTIN_PROBES = (LAND_PROBE,)

TEMPLATE = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "templates", "policy.json")
STAGE_KEYS = {"sla_minutes", "owner_role", "fallback_role", "probe", "action", "action_mode"}


def _merge(base, override):
    for key, value in override.items():
        if isinstance(value, dict) and isinstance(base.get(key), dict):
            _merge(base[key], value)
        else:
            base[key] = value
    return base


def policy_path(repo):
    return os.environ.get("CFN_TASKS_POLICY") or os.path.join(main_root(repo), ".cfn-tasks", "policy.json")


def load(repo):
    with open(TEMPLATE, encoding="utf-8") as fh:
        policy = json.load(fh)
    path = policy_path(repo)
    if os.path.exists(path):
        try:
            with open(path, encoding="utf-8") as fh:
                _merge(policy, json.load(fh))
        except (OSError, ValueError) as exc:
            raise LedgerError(f"policy unreadable: {path}: {exc}") from exc
    bad_stages = sorted(set(policy["stages"]) - set(STAGES))
    bad_disabled = sorted(set(policy["disabled_stages"]) - set(STAGES))
    bad_keys = sorted({f"{s}.{k}" for s, conf in policy["stages"].items() for k in conf} -
                      {f"{s}.{k}" for s in policy["stages"] for k in STAGE_KEYS})
    # A built-in probe name is a promise about what proof means; policy cannot swap its command.
    bad_probes = sorted(f"probes.{name}" for name in policy["probes"] if name in BUILTIN_PROBES)
    bad = bad_stages + bad_disabled + bad_keys + bad_probes
    if bad:
        raise LedgerError(f"policy invalid: {path} unexpected=[{', '.join(bad)}]")
    return policy


def stage_conf(policy, stage):
    return policy["stages"].get(stage) or {}


def address(policy, owner):
    """Roles map to mailbox addresses; an owner that is not a role is already an address."""
    if not owner:
        return None
    return policy["roles"].get(owner, owner)
