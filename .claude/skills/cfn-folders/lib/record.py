"""Read, validate, atomically write, and index .cfn-folder.json records."""
import json
import os
import tempfile

from config import (
    BadLabelError,
    NoLabelError,
    iso,
    parse_iso_strict_z,
    state_dir,
    valid_name,
)
from kinds import CLASSES

RECORD_FILE = ".cfn-folder.json"
SCHEMA_VERSION = "cfn-folder/1"
MAX_HISTORY = 20


def label_path_for(folder):
    return os.path.join(folder, RECORD_FILE)


def validate_record(data):
    """Validate a parsed record dict. Raises BadLabelError if invalid."""
    if not isinstance(data, dict):
        raise BadLabelError("label is not a JSON object")

    if data.get("schema") != SCHEMA_VERSION:
        raise BadLabelError(f"unsupported schema: {data.get('schema')!r}")

    path = data.get("path")
    if not isinstance(path, str) or not path.startswith("/"):
        raise BadLabelError(f"invalid path: {path!r}")

    host = data.get("host")
    if not isinstance(host, str) or not host.strip():
        raise BadLabelError(f"invalid host: {host!r}")

    owner = data.get("owner")
    if not valid_name(owner):
        raise BadLabelError(f"invalid owner: {owner!r}")

    cls = data.get("class")
    if cls not in CLASSES:
        raise BadLabelError(f"invalid class: {cls!r}")

    kind = data.get("kind")
    if kind is not None and not valid_name(kind):
        raise BadLabelError(f"invalid kind: {kind!r}")

    created = data.get("created")
    try:
        parse_iso_strict_z(created)
    except ValueError as exc:
        raise BadLabelError(f"invalid created timestamp: {exc}") from exc

    expires = data.get("expires")
    if cls == "permanent":
        if expires is not None:
            raise BadLabelError("permanent record must have expires=null")
    else:
        if expires is None:
            raise BadLabelError(f"class {cls!r} requires an expires timestamp")
        try:
            parse_iso_strict_z(expires)
        except ValueError as exc:
            raise BadLabelError(f"invalid expires timestamp: {exc}") from exc

    creator = data.get("creator")
    if creator is not None:
        if not isinstance(creator, dict):
            raise BadLabelError("creator must be an object")
        actor = creator.get("actor")
        if actor is not None and not valid_name(actor):
            raise BadLabelError(f"invalid creator.actor: {actor!r}")

    note = data.get("note")
    if note is not None and not isinstance(note, str):
        raise BadLabelError("note must be a string or null")

    history = data.get("history", [])
    if not isinstance(history, list) or not all(isinstance(h, dict) for h in history):
        raise BadLabelError("history must be a list of objects")

    return data


def read_record_with_bytes(folder):
    """Read and validate <folder>/.cfn-folder.json, returning (record, raw_bytes).

    Raises NoLabelError if missing, BadLabelError if unreadable or invalid.
    """
    lpath = label_path_for(folder)
    if not os.path.exists(lpath):
        raise NoLabelError(f"no label at {lpath}")
    try:
        with open(lpath, "rb") as fh:
            raw = fh.read()
    except OSError as exc:
        raise BadLabelError(f"cannot read {lpath}: {exc}") from exc
    try:
        data = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError) as exc:
        raise BadLabelError(f"invalid JSON in {lpath}: {exc}") from exc
    validate_record(data)
    return data, raw


def read_record(folder):
    rec, _ = read_record_with_bytes(folder)
    return rec


def append_history(rec, entry):
    history = list(rec.get("history") or [])
    history.append(entry)
    rec["history"] = history[-MAX_HISTORY:]


def write_record_atomic(folder, rec):
    """Validate and atomically write <folder>/.cfn-folder.json via temp file + os.replace."""
    rec = dict(rec)
    history = list(rec.get("history") or [])
    rec["history"] = history[-MAX_HISTORY:]
    validate_record(rec)

    target = label_path_for(folder)
    payload = json.dumps(rec, indent=2) + "\n"
    fd = None
    tmp_path = None
    try:
        fd, tmp_path = tempfile.mkstemp(prefix=".cfn-folder.json.tmp.", dir=folder)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fd = None
            fh.write(payload)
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


def index_path():
    return os.path.join(state_dir(), "index.jsonl")


def append_index(path, op, now):
    sdir = state_dir()
    os.makedirs(sdir, exist_ok=True)
    entry = {"ts": iso(now), "path": path, "op": op}
    with open(index_path(), "a", encoding="utf-8") as fh:
        fh.write(json.dumps(entry) + "\n")


def read_index_entries():
    """Return list of parsed valid index entries from index.jsonl."""
    ipath = index_path()
    if not os.path.exists(ipath):
        return []
    entries = []
    try:
        with open(ipath, encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if not line:
                    continue
                try:
                    obj = json.loads(line)
                except ValueError:
                    continue
                if isinstance(obj, dict) and isinstance(obj.get("path"), str) and obj["path"]:
                    entries.append(obj)
    except OSError:
        return []
    return entries


def prune_index():
    """Rewrite index.jsonl dropping lines whose path no longer exists."""
    ipath = index_path()
    if not os.path.exists(ipath):
        return
    entries = read_index_entries()
    kept = [e for e in entries if os.path.lexists(e["path"])]
    sdir = os.path.dirname(ipath)
    os.makedirs(sdir, exist_ok=True)
    fd = None
    tmp_path = None
    try:
        fd, tmp_path = tempfile.mkstemp(prefix=".index.jsonl.tmp.", dir=sdir)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fd = None
            for entry in kept:
                fh.write(json.dumps(entry) + "\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp_path, ipath)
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
