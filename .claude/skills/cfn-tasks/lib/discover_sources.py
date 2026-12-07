"""Discover sources: read a configured source into rows for the import path (discover.py applies them).

Kinds: file-glob, tsv, json, git-branches. A row is {"id", "item", "evidence"}; "item" is an import
record (refs, stage, title, planning fields, stage_since). Templates "{name}" substitute named regex
groups (file-glob), columns/fields (tsv, json) or branch/sha/date (git-branches), plus {path}, {name},
{mtime}. A source that cannot be read raises SourceError; a row that cannot be built is a RowError.
"""
import csv
import glob
import json
import os
import re

from ledger import NAME_RE, git, iso, parse_time

KINDS = ("file-glob", "tsv", "json", "git-branches")
SET_FIELDS = ("title", "owner", "group", "plan_start", "plan_end", "estimate", "notes")
TEMPLATE_RE = re.compile(r"\{(\w+)\}")


class SourceError(Exception):
    """The whole source could not be read (counted once in errors, never 'dead')."""


class RowError(Exception):
    """One row could not be built (counted in errors)."""


def validate(source, seen):
    """Config problems of one source entry, as 'name.key' strings (empty = valid)."""
    if not isinstance(source, dict):
        return ["<not an object>"]
    name = source.get("name")
    if not isinstance(name, str) or not NAME_RE.fullmatch(name) or name in seen:
        return [f"name={name!r} (missing, invalid or duplicate)"]
    bad = []
    if source.get("kind") not in KINDS:
        bad.append(f"{name}.kind={source.get('kind')!r} allowed=[{', '.join(KINDS)}]")
    need = {"file-glob": "glob", "tsv": "path", "json": "path", "git-branches": "patterns"}.get(source.get("kind"))
    if need and not source.get(need):
        bad.append(f"{name}.{need} missing")
    for key in (source.get("set") or {}):
        if key != "stage" and not key.startswith("refs.") and key not in SET_FIELDS:
            bad.append(f"{name}.set.{key} allowed=[stage, refs.<k>, {', '.join(SET_FIELDS)}]")
    for where, spec in (("match", source.get("match")), ("id", source.get("id"))):
        if isinstance(spec, dict) and spec.get("regex"):
            try:
                re.compile(spec["regex"])
            except re.error as exc:
                bad.append(f"{name}.{where}.regex ({exc})")
    if source.get("kind") == "git-branches" and not NAME_RE.fullmatch(str(source.get("remote", "origin"))):
        bad.append(f"{name}.remote invalid")
    return bad


def fill(template, values):
    missing = sorted({m for m in TEMPLATE_RE.findall(template) if values.get(m) in (None, "")})
    if missing:
        raise RowError(f"template {template} missing=[{', '.join(missing)}]")
    return TEMPLATE_RE.sub(lambda m: str(values[m.group(1)]), template)


def _stage(spec, values, key):
    if isinstance(spec, str):
        return fill(spec, values)
    if key:
        return spec.get(str(values.get(key)))
    hits = {spec[str(v)] for v in values.values() if str(v) in spec}
    if len(hits) > 1:
        raise RowError(f"stage map is ambiguous unexpected=[{', '.join(sorted(hits))}] (set stage_key)")
    return hits.pop() if hits else None


def build(source, raw_id, values, since, evidence, defaults=None):
    """One row from the values a source read."""
    item = {"id": raw_id, "refs": dict(defaults or {})}
    for key, spec in (source.get("set") or {}).items():
        if key == "stage":
            stage = _stage(spec, values, source.get("stage_key"))
            if stage:
                item["stage"] = stage
        elif key.startswith("refs."):
            item["refs"][key[len("refs."):]] = fill(spec, values)
        else:
            item[key] = fill(str(spec), values)
    if not item["refs"]:
        del item["refs"]
    if since is None:
        raise RowError(f"no evidence time missing=[stage_since {source.get('stage_since')!r}]")
    item["stage_since"] = since
    return {"id": raw_id, "item": item, "evidence": {"source": source["name"], **evidence}}


def _time(value):
    try:
        return parse_time(value)
    except (TypeError, ValueError) as exc:
        raise RowError(f"bad stage_since unexpected=[{value}]") from exc


def _id_from(spec, text, what):
    regex = (spec or {}).get("regex")
    if not regex:
        return text
    m = re.search(regex, text)
    if not m or not (m.groupdict().get("id") or "").strip():
        raise RowError(f"id regex did not match {what} unexpected=[{text}]")
    return m.group("id"), m.groupdict()


def _safe(fn, rows, errors, label):
    try:
        rows.append(fn())
    except RowError as exc:
        errors.append((label, str(exc)))


# ------------------------------------------------------------------ file-glob
def _match_line(path, match):
    """(groups, line number) of the matching line, or None when the file is not a row."""
    if not match:
        return {}, None
    regex = re.compile(match.get("regex") or ".*")
    which = match.get("line", 1)
    with open(path, encoding="utf-8", errors="replace") as fh:
        for n, line in enumerate(fh, 1):
            line = line.rstrip("\r\n")
            if which == "any" or n == int(which):
                m = regex.search(line)
                if m:
                    return {k: v for k, v in m.groupdict().items() if v is not None}, n
                if which != "any":
                    return None
    return None


def read_file_glob(source, _repo):
    rows, errors = [], []
    for path in sorted(glob.glob(os.path.expanduser(source["glob"]))):
        if not os.path.isfile(path):
            continue
        try:
            got = _match_line(path, source.get("match"))
        except OSError as exc:
            errors.append((path, f"unreadable: {exc}"))
            continue
        if got is None:
            continue
        groups, line = got
        mtime = int(os.path.getmtime(path))

        def row(path=path, groups=groups, line=line, mtime=mtime):
            values = {"path": path, "name": os.path.basename(path), "mtime": iso(mtime), **groups}
            spec = source.get("id") or {}
            target = {"path": path, "match": None}.get(spec.get("from"), os.path.basename(path))
            if spec.get("from") == "match":
                raw = groups.get(spec.get("group", "id"))
                if not raw:
                    raise RowError(f"match group missing=[{spec.get('group', 'id')}] in {path}")
            else:
                got_id = _id_from(spec, target, path)
                raw = got_id if isinstance(got_id, str) else got_id[0]
                if not isinstance(got_id, str):
                    values.update({k: v for k, v in got_id[1].items() if v is not None})
                if not spec.get("regex"):
                    raw = os.path.splitext(raw)[0] if spec.get("from") != "path" else raw
            since_key = source.get("stage_since", "mtime")
            since = mtime if since_key == "mtime" else _time(values.get(since_key))
            return build(source, raw, values, since, {"path": path, "line": line})
        _safe(row, rows, errors, path)
    return rows, errors


# ------------------------------------------------------------------ tsv / json records
def _records_rows(source, records, path):
    rows, errors = [], []
    mtime = int(os.path.getmtime(path))
    spec = source.get("id") or {}
    key = spec.get("column") or spec.get("field") or "id"
    for n, rec in records:
        if any(str(rec.get(k)) != str(v) for k, v in (source.get("where") or {}).items()):
            continue

        def row(n=n, rec=rec):
            values = {"path": path, "name": os.path.basename(path), "mtime": iso(mtime),
                      **{k: v for k, v in rec.items() if isinstance(v, (str, int, float)) and k}}
            text = str(rec.get(key) or "").strip()
            if not text:
                raise RowError(f"row {n} has no id missing=[{key}]")
            got = _id_from(spec, text, f"row {n}")
            raw = got if isinstance(got, str) else got[0]
            since_key = source.get("stage_since", "mtime")
            since = mtime if since_key == "mtime" else _time(rec.get(since_key))
            return build(source, raw, values, since, {"path": path, "line": n})
        _safe(row, rows, errors, f"{path}:{n}")
    return rows, errors


def read_tsv(source, _repo):
    path = os.path.expanduser(source["path"])
    try:
        with open(path, encoding="utf-8", errors="replace", newline="") as fh:
            records = list(enumerate(csv.DictReader(fh, delimiter="\t"), 2))  # line 1 = header
    except OSError as exc:
        raise SourceError(f"unreadable: {path}: {exc}") from exc
    return _records_rows(source, records, path)


def read_json(source, _repo):
    path = os.path.expanduser(source["path"])
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError) as exc:
        raise SourceError(f"unreadable: {path}: {exc}") from exc
    for part in filter(None, str(source.get("select") or "").split(".")):
        if not isinstance(data, dict) or part not in data:
            raise SourceError(f"select path not found missing=[{source['select']}] in {path}")
        data = data[part]
    if isinstance(data, dict):
        data = [{"_key": k, **v} for k, v in data.items() if isinstance(v, dict)]
    if not isinstance(data, list):
        raise SourceError(f"select is not a list or object unexpected=[{type(data).__name__}]")
    return _records_rows(source, [(i, r) for i, r in enumerate(data) if isinstance(r, dict)], path)


# ------------------------------------------------------------------ git-branches
def read_git_branches(source, repo, fetched):
    remote = str(source.get("remote", "origin"))
    if source.get("fetch", True) and remote not in fetched:
        proc = git(repo, "fetch", "--quiet", "--prune", "--", remote, check=False)
        if proc.returncode != 0:
            raise SourceError(f"fetch {remote} failed: {' '.join(proc.stderr.split())}")
        fetched.add(remote)
    patterns = [f"refs/remotes/{remote}/{p}" for p in source["patterns"]]
    proc = git(repo, "for-each-ref", "--format=%(refname)%09%(objectname)%09%(committerdate:unix)", *patterns,
               check=False)
    if proc.returncode != 0:
        raise SourceError(f"for-each-ref failed: {' '.join(proc.stderr.split())}")
    rows, errors = [], []
    prefix = f"refs/remotes/{remote}/"
    for line in sorted(proc.stdout.splitlines()):
        ref, sha, date = line.split("\t")
        branch = ref[len(prefix):]

        def row(ref=ref, sha=sha, date=date, branch=branch):
            values = {"branch": branch, "sha": sha, "date": iso(int(date)), "name": branch, "path": ref}
            got = _id_from(source.get("id"), branch, ref)
            raw = got if isinstance(got, str) else got[0]
            return build(source, raw, values, int(date), {"ref": ref}, {"branch": branch, "sha": sha})
        _safe(row, rows, errors, ref)
    return rows, errors


def read(source, repo, fetched):
    """(rows, row errors) of one source; raises SourceError when it cannot be read at all."""
    kind = source["kind"]
    if kind == "git-branches":
        return read_git_branches(source, repo, fetched)
    return {"file-glob": read_file_glob, "tsv": read_tsv, "json": read_json}[kind](source, repo)
