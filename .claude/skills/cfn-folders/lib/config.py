"""Configuration, paths, clock, host, and time helpers for cfn-folders."""
import json
import os
import re
import socket
import time
from datetime import date, datetime, timezone

SKILL_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CLAUDE_DIR = os.path.dirname(os.path.dirname(SKILL_DIR))
TEMPLATES_DIR = os.path.join(SKILL_DIR, "templates")
TEMPLATE_CONFIG = os.path.join(TEMPLATES_DIR, "folders.json")
TEMPLATE_KINDS = os.path.join(TEMPLATES_DIR, "kinds.json")

RM_TARGET_CHECK = os.path.join(CLAUDE_DIR, "skills", "cfn-careful", "lib", "rm-target-check.py")
PATH_GUARD_SH = os.path.join(CLAUDE_DIR, "cfn-scripts", "lib", "path-guard.sh")
SAFE_RM = os.path.join(CLAUDE_DIR, "cfn-scripts", "safe-bin", "rm")

NAME_RE = re.compile(r"^[A-Za-z0-9._:/-]+$")
DURATION_TOKEN_RE = re.compile(r"(\d+)([smhdw])")
DURATION_FULL_RE = re.compile(r"^(?:\d+[smhdw])+$")
ISO_Z_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")

UNIT_SECONDS = {
    "s": 1,
    "m": 60,
    "h": 3600,
    "d": 86400,
    "w": 604800,
}


class ConfigError(Exception):
    """Runtime or configuration error (exit 1)."""


class UsageError(Exception):
    """Invalid CLI usage or argument value (exit 2)."""


class RefusedError(Exception):
    """Action refused by policy or ownership rules (exit 3)."""


class NoLabelError(Exception):
    """Folder has no .cfn-folder.json label (exit 4)."""


class BadLabelError(Exception):
    """Folder label exists but is unreadable or invalid (exit 5)."""


def valid_name(value):
    return isinstance(value, str) and bool(value) and not value.startswith("-") and bool(NAME_RE.fullmatch(value))


def require_name(value, field):
    if not valid_name(value):
        raise UsageError(f"invalid {field}: {value!r} (must match [A-Za-z0-9._:/-]+ with no leading '-')")
    return value


def state_dir():
    explicit = os.environ.get("CFN_FOLDERS_STATE")
    if explicit:
        return os.path.expanduser(explicit)
    xdg = os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state")
    return os.path.join(os.path.expanduser(xdg), "cfn-folders")


def config_path():
    explicit = os.environ.get("CFN_FOLDERS_CONFIG")
    if explicit:
        return os.path.expanduser(explicit)
    return os.path.expanduser("~/.config/cfn/folders.json")


def kinds_dir():
    explicit = os.environ.get("CFN_FOLDERS_KINDS_DIR")
    if explicit:
        return os.path.expanduser(explicit)
    return os.path.expanduser("~/.config/cfn/folder-kinds.d")


def current_host():
    explicit = os.environ.get("CFN_FOLDERS_HOST")
    if explicit:
        return explicit.strip()
    return socket.gethostname().split(".")[0]


def default_actor():
    explicit = os.environ.get("CFN_FOLDERS_ACTOR")
    if explicit:
        return require_name(explicit, "actor")
    user = os.environ.get("USER") or ""
    if valid_name(user):
        return user
    return "cli"


def now_epoch():
    pinned = os.environ.get("CFN_FOLDERS_NOW")
    if pinned is not None and pinned != "":
        try:
            return int(pinned)
        except ValueError as exc:
            raise ConfigError(f"invalid CFN_FOLDERS_NOW: {pinned!r}") from exc
    return int(time.time())


def iso(epoch):
    return datetime.fromtimestamp(int(epoch), tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_iso(text):
    """Parse an ISO-8601 timestamp string to UTC epoch seconds."""
    if not isinstance(text, str) or not text.strip():
        raise ValueError("empty timestamp")
    raw = text.strip()
    if raw.endswith("Z"):
        raw = raw[:-1] + "+00:00"
    dt = datetime.fromisoformat(raw)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return int(dt.astimezone(timezone.utc).timestamp())


def parse_iso_strict_z(text):
    """Parse a strict UTC ISO-8601 timestamp ending in Z."""
    if not isinstance(text, str) or not ISO_Z_RE.fullmatch(text):
        raise ValueError(f"expected UTC ISO-8601 timestamp with Z, got {text!r}")
    return parse_iso(text)


def parse_duration(text, allow_zero=False):
    """Parse duration like '3d', '12h', '30m', '1d12h' into seconds."""
    if not isinstance(text, str) or not DURATION_FULL_RE.fullmatch(text.strip()):
        raise ValueError(f"invalid duration: {text!r} (expected e.g. 30m, 12h, 3d, 2w)")
    total = 0
    for amount, unit in DURATION_TOKEN_RE.findall(text.strip()):
        total += int(amount) * UNIT_SECONDS[unit]
    if total == 0 and not allow_zero:
        raise ValueError(f"duration must be positive: {text!r}")
    return total


def format_age(seconds):
    seconds = max(0, int(seconds))
    if seconds >= 86400:
        return f"{seconds // 86400}d{(seconds % 86400) // 3600}h"
    if seconds >= 3600:
        return f"{seconds // 3600}h{(seconds % 3600) // 60}m"
    if seconds >= 60:
        return f"{seconds // 60}m"
    return f"{seconds}s"


def load_config():
    try:
        with open(TEMPLATE_CONFIG, encoding="utf-8") as fh:
            cfg = json.load(fh)
    except (OSError, ValueError) as exc:
        raise ConfigError(f"cannot read template config {TEMPLATE_CONFIG}: {exc}") from exc

    path = config_path()
    if os.path.exists(path):
        try:
            with open(path, encoding="utf-8") as fh:
                override = json.load(fh)
        except (OSError, ValueError) as exc:
            raise ConfigError(f"cannot read config {path}: {exc}") from exc
        if not isinstance(override, dict):
            raise ConfigError(f"config {path} must be a JSON object")
        cfg.update(override)

    mode = cfg.get("mode", "dry")
    if mode not in ("dry", "live"):
        raise ConfigError(f"invalid config mode: {mode!r} (expected 'dry' or 'live')")

    scan_roots = cfg.get("scan_roots", [])
    if not isinstance(scan_roots, list) or not all(isinstance(r, str) for r in scan_roots):
        raise ConfigError("config scan_roots must be a list of strings")
    cfg["scan_roots"] = [os.path.expanduser(r) for r in scan_roots]

    scan_depth = cfg.get("scan_depth", 3)
    if not isinstance(scan_depth, int) or isinstance(scan_depth, bool) or scan_depth < 0:
        raise ConfigError(f"config scan_depth must be a non-negative integer, got {scan_depth!r}")

    if not isinstance(cfg.get("trash_verdict", "skip"), str):
        raise ConfigError("config trash_verdict must be a string")

    return cfg


def dry_until_passed(cfg, now):
    """Return (passed, raw_date_str) when mode is dry and dry_until has passed."""
    raw = cfg.get("dry_until")
    if not raw or not isinstance(raw, str):
        return False, ""
    raw = raw.strip()
    try:
        if len(raw) == 10 and re.fullmatch(r"\d{4}-\d{2}-\d{2}", raw):
            until_date = date.fromisoformat(raw)
            today_utc = datetime.fromtimestamp(int(now), tz=timezone.utc).date()
            return today_utc > until_date, raw
        until_ts = parse_iso(raw)
        return int(now) > until_ts, raw
    except ValueError:
        return False, raw
