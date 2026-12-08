"""Probe runner: built-in probes in-process, policy probes as commands.

A command probe gets a JSON list of tasks on stdin and prints {task_id: {facts}}.
Non-zero exit or bad JSON is a probe failure (ProbeFailure), never "no evidence".
"""
import json
import shlex
import subprocess

import landprobe
from landprobe import ProbeFailure

BUILTIN = {landprobe.NAME: landprobe.run, landprobe.PROOF_NAME: landprobe.run_proof}
PROBE_TIMEOUT_S = 120


def run(name, repo, policy, tasks):
    command = policy["probes"].get(name)
    if command:
        try:
            proc = subprocess.run(shlex.split(command), input=json.dumps(tasks), capture_output=True,
                                  text=True, encoding="utf-8", errors="replace", cwd=repo,
                                  timeout=PROBE_TIMEOUT_S)
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise ProbeFailure(f"could not run {command}: {exc}") from exc
        if proc.returncode != 0:
            raise ProbeFailure(f"exit {proc.returncode}: {proc.stderr.strip()[:200]}")
        try:
            facts = json.loads(proc.stdout)
        except ValueError as exc:
            raise ProbeFailure(f"bad JSON from {command}: {exc}") from exc
        if not isinstance(facts, dict):
            raise ProbeFailure(f"bad JSON from {command}: expected an object keyed by task id")
        return facts
    if name in BUILTIN:
        return BUILTIN[name](repo, policy, tasks)
    raise ProbeFailure(f"unknown probe missing=[{name}]")
