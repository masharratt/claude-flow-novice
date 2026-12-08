"""Built-in classes and drop-in kind definitions for cfn-folders."""
import glob
import json
import os

from config import TEMPLATE_KINDS, kinds_dir, parse_duration, valid_name

CLASSES = {
    "scratch": {"removable": True, "ttl": "2d"},
    "build": {"removable": True, "ttl": "7d"},
    "trial": {"removable": True, "ttl": "14d"},
    "permanent": {"removable": False, "ttl": None},
}

ALLOWED_KIND_KEYS = {"kind", "class", "ttl", "about"}


def discover_kinds_files():
    """Return list of kinds files in load order: template first, then sorted drop-ins."""
    files = []
    if os.path.exists(TEMPLATE_KINDS):
        files.append(TEMPLATE_KINDS)
    kdir = kinds_dir()
    if os.path.isdir(kdir):
        files.extend(sorted(glob.glob(os.path.join(kdir, "*.json"))))
    return files


def load_kinds():
    """Load built-in and drop-in kinds.

    Returns (kinds_map, files_seen, warnings).
    First definition wins in sorted file order. Broken files or invalid kind
    entries are skipped with a warning and never stop the run.
    """
    kinds = {}
    warnings = []
    files = discover_kinds_files()

    for path in files:
        try:
            with open(path, encoding="utf-8") as fh:
                data = json.load(fh)
        except (OSError, ValueError) as exc:
            warnings.append(f"WARN skipping broken kinds file {path}: {exc}")
            continue

        if not isinstance(data, dict) or not isinstance(data.get("kinds"), list):
            warnings.append(f"WARN skipping invalid kinds file {path}: expected {{\"kinds\": [...]}}")
            continue

        for idx, entry in enumerate(data["kinds"]):
            if not isinstance(entry, dict):
                warnings.append(f"WARN skipping non-object kind entry #{idx} in {path}")
                continue

            extra_keys = sorted(set(entry.keys()) - ALLOWED_KIND_KEYS)
            if extra_keys:
                warnings.append(
                    f"WARN skipping kind entry #{idx} in {path}: unexpected keys {', '.join(extra_keys)}"
                )
                continue

            name = entry.get("kind")
            cls = entry.get("class")
            ttl = entry.get("ttl")
            about = entry.get("about", "")

            if not valid_name(name):
                warnings.append(f"WARN skipping kind with invalid name {name!r} in {path}")
                continue

            if cls not in CLASSES:
                warnings.append(
                    f"WARN skipping kind {name!r} in {path}: unknown class {cls!r}"
                )
                continue

            if cls == "permanent":
                if ttl is not None:
                    warnings.append(
                        f"WARN skipping kind {name!r} in {path}: permanent class cannot set ttl"
                    )
                    continue
                resolved_ttl = None
            else:
                if ttl is None:
                    resolved_ttl = CLASSES[cls]["ttl"]
                else:
                    try:
                        parse_duration(ttl, allow_zero=False)
                    except ValueError as exc:
                        warnings.append(f"WARN skipping kind {name!r} in {path}: {exc}")
                        continue
                    resolved_ttl = ttl

            if about is not None and not isinstance(about, str):
                warnings.append(f"WARN skipping kind {name!r} in {path}: about must be a string")
                continue

            if name in kinds:
                warnings.append(
                    f"WARN duplicate kind {name!r} in {path} ignored (first defined in {kinds[name]['source']})"
                )
                continue

            kinds[name] = {
                "kind": name,
                "class": cls,
                "ttl": resolved_ttl,
                "about": about or "",
                "source": path,
            }

    return kinds, files, warnings
