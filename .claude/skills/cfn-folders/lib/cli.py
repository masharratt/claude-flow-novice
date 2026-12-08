"""CLI entrypoint and verb dispatch for cfn-folders."""
import argparse
import json
import os
import sys

from clean import dir_size_bytes, run_clean, scan_roots_tree
from config import (
    BadLabelError,
    ConfigError,
    NoLabelError,
    RefusedError,
    UsageError,
    config_path,
    current_host,
    default_actor,
    format_age,
    iso,
    load_config,
    now_epoch,
    parse_duration,
    parse_iso,
    parse_iso_strict_z,
    require_name,
    state_dir,
)
from kinds import CLASSES, discover_kinds_files, load_kinds
from record import (
    SCHEMA_VERSION,
    append_history,
    append_index,
    label_path_for,
    read_index_entries,
    read_record,
    write_record_atomic,
)


def _emit_warnings(warnings):
    for w in warnings:
        print(w, file=sys.stderr)


def _resolve_class_and_expiry(args, now):
    """Resolve (cls, kind_name, expires_iso_or_none) from CLI args."""
    kind_name = None
    if args.kind is not None:
        require_name(args.kind, "kind")
        kinds_map, _, warnings = load_kinds()
        _emit_warnings(warnings)
        if args.kind not in kinds_map:
            raise UsageError(f"unknown kind: {args.kind!r}")
        kdef = kinds_map[args.kind]
        cls = kdef["class"]
        default_ttl = kdef["ttl"]
        kind_name = args.kind
    else:
        cls = args.cls
        if cls not in CLASSES:
            raise UsageError(f"unknown class: {cls!r}")
        default_ttl = CLASSES[cls]["ttl"]

    if cls == "permanent":
        if args.ttl is not None or args.expires is not None:
            raise UsageError("permanent folders cannot have --ttl or --expires")
        return cls, kind_name, None

    if args.expires is not None:
        try:
            exp_ts = parse_iso(args.expires)
        except ValueError as exc:
            raise UsageError(f"invalid --expires timestamp: {exc}") from exc
        return cls, kind_name, iso(exp_ts)

    ttl_str = args.ttl if args.ttl is not None else default_ttl
    try:
        ttl_sec = parse_duration(ttl_str, allow_zero=False)
    except ValueError as exc:
        raise UsageError(str(exc)) from exc
    return cls, kind_name, iso(now + ttl_sec)


def _resolve_actor(args):
    if getattr(args, "actor", None) is not None:
        return require_name(args.actor, "actor")
    return default_actor()


def _resolve_tool():
    return os.environ.get("CFN_FOLDERS_TOOL") or "cfn-folders"


def cmd_create(args):
    owner = require_name(args.owner, "owner")
    actor = _resolve_actor(args)
    now = now_epoch()
    cls, kind_name, expires = _resolve_class_and_expiry(args, now)

    raw_path = args.path
    trimmed = raw_path.rstrip("/") or "/"
    if os.path.islink(trimmed):
        raise RefusedError(f"refused: {raw_path} is a symlink")
    if os.path.exists(raw_path):
        if not os.path.isdir(raw_path):
            raise RefusedError(f"refused: {raw_path} exists and is not a directory")
        if os.listdir(raw_path):
            raise RefusedError(
                f"refused: {raw_path} already exists and is not empty (use 'label --adopt' to adopt)"
            )
    else:
        os.makedirs(raw_path, exist_ok=True)

    real_path = os.path.realpath(raw_path)
    rec = {
        "schema": SCHEMA_VERSION,
        "path": real_path,
        "host": current_host(),
        "owner": owner,
        "class": cls,
        "kind": kind_name,
        "created": iso(now),
        "expires": expires,
        "creator": {"actor": actor, "pid": os.getpid(), "tool": _resolve_tool()},
        "note": args.note if args.note is not None else "",
        "history": [],
    }
    write_record_atomic(real_path, rec)
    append_index(real_path, "create", now)
    print(raw_path)
    return 0


def cmd_label(args):
    owner = require_name(args.owner, "owner")
    actor = _resolve_actor(args)
    now = now_epoch()
    cls, kind_name, expires = _resolve_class_and_expiry(args, now)

    raw_path = args.path
    trimmed = raw_path.rstrip("/") or "/"
    if os.path.islink(trimmed):
        raise RefusedError(f"refused: {raw_path} is a symlink")
    if not os.path.exists(raw_path):
        raise RefusedError(f"refused: {raw_path} does not exist (use 'create' to make it)")
    if not os.path.isdir(raw_path):
        raise RefusedError(f"refused: {raw_path} is not a directory")

    real_path = os.path.realpath(raw_path)
    existing = None
    if os.path.exists(label_path_for(real_path)):
        existing = read_record(real_path)
        if existing["owner"] != owner and not args.force_owner:
            raise RefusedError(
                f"refused: {raw_path} is owned by {existing['owner']!r} (pass --force-owner to change)"
            )
    else:
        if os.listdir(real_path) and not args.adopt:
            raise RefusedError(
                f"refused: {raw_path} is non-empty and unlabeled (pass --adopt to adopt)"
            )

    if existing is not None:
        rec = dict(existing)
        old_owner = rec["owner"]
        rec["path"] = real_path
        rec["host"] = current_host()
        rec["owner"] = owner
        rec["class"] = cls
        rec["kind"] = kind_name
        rec["expires"] = expires
        if args.note is not None:
            rec["note"] = args.note
        if old_owner != owner:
            append_history(
                rec,
                {
                    "ts": iso(now),
                    "actor": actor,
                    "op": "force-owner",
                    "from": old_owner,
                    "to": owner,
                    "expires": expires,
                },
            )
        else:
            append_history(
                rec,
                {
                    "ts": iso(now),
                    "actor": actor,
                    "op": "label",
                    "expires": expires,
                },
            )
    else:
        history = []
        if args.adopt:
            history.append({"ts": iso(now), "actor": actor, "op": "adopt"})
        rec = {
            "schema": SCHEMA_VERSION,
            "path": real_path,
            "host": current_host(),
            "owner": owner,
            "class": cls,
            "kind": kind_name,
            "created": iso(now),
            "expires": expires,
            "creator": {"actor": actor, "pid": os.getpid(), "tool": _resolve_tool()},
            "note": args.note if args.note is not None else "",
            "history": history,
        }

    write_record_atomic(real_path, rec)
    append_index(real_path, "label", now)
    print(raw_path)
    return 0


def cmd_show(args):
    rec = read_record(args.path)
    if args.json:
        print(json.dumps(rec, indent=2))
        return 0
    for key in ("schema", "path", "host", "owner", "class", "kind", "created", "expires", "note"):
        val = rec.get(key)
        print(f"{key}: {'-' if val is None or val == '' else val}")
    creator = rec.get("creator") or {}
    if creator:
        print(f"creator: actor={creator.get('actor', '-')} pid={creator.get('pid', '-')} tool={creator.get('tool', '-')}")
    history = rec.get("history") or []
    print(f"history: {len(history)} entries")
    for h in history:
        print(f"  {json.dumps(h)}")
    return 0


def cmd_extend(args):
    actor = _resolve_actor(args)
    now = now_epoch()
    rec = read_record(args.path)
    if rec["class"] == "permanent":
        raise RefusedError("refused: cannot extend a permanent folder")

    old_exp = parse_iso_strict_z(rec["expires"])
    if args.expires is not None:
        try:
            new_exp = parse_iso(args.expires)
        except ValueError as exc:
            raise UsageError(f"invalid --expires timestamp: {exc}") from exc
    else:
        try:
            ttl_sec = parse_duration(args.ttl, allow_zero=False)
        except ValueError as exc:
            raise UsageError(str(exc)) from exc
        new_exp = now + ttl_sec

    if new_exp < old_exp:
        raise RefusedError(
            f"refused: new expires {iso(new_exp)} is earlier than current {rec['expires']} (use 'release' to shorten)"
        )

    rec["expires"] = iso(new_exp)
    append_history(rec, {"ts": iso(now), "actor": actor, "op": "extend", "expires": rec["expires"]})
    write_record_atomic(os.path.realpath(args.path), rec)
    print(f"{args.path}\texpires={rec['expires']}")
    return 0


def cmd_release(args):
    actor = _resolve_actor(args)
    now = now_epoch()
    rec = read_record(args.path)
    if rec["class"] == "permanent":
        raise RefusedError("refused: cannot release a permanent folder")

    rec["expires"] = iso(now)
    append_history(rec, {"ts": iso(now), "actor": actor, "op": "release", "expires": rec["expires"]})
    write_record_atomic(os.path.realpath(args.path), rec)
    print(f"{args.path}\texpires={rec['expires']}")
    return 0


def cmd_list(args):
    if args.cls is not None and args.cls not in CLASSES:
        raise UsageError(f"unknown class: {args.cls!r}")
    cfg = load_config()
    now = now_epoch()
    scan_labelled, _ = scan_roots_tree(cfg["scan_roots"], cfg["scan_depth"])
    idx_paths = [e["path"] for e in read_index_entries()]

    seen = {}
    for raw in idx_paths + scan_labelled:
        norm = os.path.normpath(os.path.abspath(raw))
        if norm not in seen and os.path.lexists(norm):
            seen[norm] = norm

    rows = []
    for path in sorted(seen.values()):
        try:
            rec = read_record(path)
        except (NoLabelError, BadLabelError):
            continue
        if args.owner is not None and rec["owner"] != args.owner:
            continue
        if args.cls is not None and rec["class"] != args.cls:
            continue
        is_expired = rec["expires"] is not None and parse_iso_strict_z(rec["expires"]) <= now
        if args.expired and not is_expired:
            continue
        row = dict(rec)
        row["expired"] = is_expired
        row["found_path"] = path
        rows.append(row)

    if args.json:
        print(json.dumps(rows, indent=2))
        return 0
    print("PATH\tOWNER\tCLASS\tKIND\tEXPIRES\tHOST\tSTATUS")
    for r in rows:
        status = "permanent" if r["class"] == "permanent" else ("expired" if r["expired"] else "active")
        print(
            f"{r['found_path']}\t{r['owner']}\t{r['class']}\t{r.get('kind') or '-'}\t"
            f"{r.get('expires') or '-'}\t{r['host']}\t{status}"
        )
    return 0


def cmd_unlabeled(args):
    cfg = load_config()
    now = now_epoch()
    min_age_sec = 0
    if args.min_age is not None:
        try:
            min_age_sec = parse_duration(args.min_age, allow_zero=True)
        except ValueError as exc:
            raise UsageError(str(exc)) from exc

    roots = [os.path.expanduser(r) for r in args.root] if args.root else cfg["scan_roots"]
    _, unlabeled_paths = scan_roots_tree(roots, cfg["scan_depth"])

    rows = []
    for path in sorted(set(unlabeled_paths)):
        try:
            st = os.lstat(path)
        except OSError:
            continue
        age_sec = max(0, int(now - st.st_mtime))
        if age_sec < min_age_sec:
            continue
        nbytes = dir_size_bytes(path, timeout=10)
        rows.append({
            "path": path,
            "bytes": nbytes,
            "mtime": iso(int(st.st_mtime)),
            "age_seconds": age_sec,
            "age": format_age(age_sec),
        })

    if args.json:
        print(json.dumps(rows, indent=2))
        return 0
    print("PATH\tBYTES\tAGE")
    for r in rows:
        print(f"{r['path']}\t{r['bytes']}\t{r['age']}")
    return 0


def cmd_clean(args):
    if args.limit is not None and args.limit <= 0:
        raise UsageError("--limit must be a positive integer")
    cfg = load_config()
    code, messages, decisions, summary = run_clean(
        cfg,
        act=args.act,
        root_overrides=args.root,
        limit=args.limit,
    )
    if code == 7:
        for msg in messages:
            print(msg, file=sys.stderr)
        return 7

    summary_line = (
        f"CLEAN mode={summary['mode']} candidates={summary['candidates']} "
        f"delete={summary['delete']} keep={summary['keep']} bytes={summary['bytes']}"
    )
    if args.json:
        for msg in messages:
            print(msg, file=sys.stderr)
        print(json.dumps({
            "messages": messages,
            "decisions": decisions,
            "summary": summary,
            "exit": code,
        }, indent=2))
        print(summary_line, file=sys.stderr)
    else:
        for msg in messages:
            print(msg)
        for d in decisions:
            tag = d["decision"].upper()
            if d["decision"] in ("delete", "would-delete"):
                print(f"{tag} {d['path']} bytes={d['bytes']}")
            else:
                print(f"{tag} {d['path']} reason={d['reason']}")
        print(summary_line)
    return code


def cmd_kinds(args):
    kinds_map, _, warnings = load_kinds()
    _emit_warnings(warnings)
    if args.json:
        print(json.dumps({"classes": CLASSES, "kinds": list(kinds_map.values()), "warnings": warnings}, indent=2))
        return 0
    print("CLASSES")
    print("CLASS\tREMOVABLE\tDEFAULT_TTL")
    for cname, cinfo in CLASSES.items():
        rem = "yes" if cinfo["removable"] else "no"
        ttl = cinfo["ttl"] or "none"
        print(f"{cname}\t{rem}\t{ttl}")
    print("")
    print("KINDS")
    print("KIND\tCLASS\tTTL\tABOUT\tSOURCE")
    for name in sorted(kinds_map):
        k = kinds_map[name]
        print(f"{k['kind']}\t{k['class']}\t{k['ttl'] or 'none'}\t{k['about']}\t{k['source']}")
    return 0


def cmd_where(args):
    data = {
        "state_dir": state_dir(),
        "config_path": config_path(),
        "kinds_files": discover_kinds_files(),
        "host": current_host(),
    }
    if args.json:
        print(json.dumps(data, indent=2))
        return 0
    print(f"state_dir: {data['state_dir']}")
    print(f"config_path: {data['config_path']}")
    print(f"host: {data['host']}")
    print("kinds_files:")
    for kf in data["kinds_files"]:
        print(f"  {kf}")
    return 0


def _add_label_args(sub):
    sub.add_argument("path")
    sub.add_argument("--owner", required=True)
    ck = sub.add_mutually_exclusive_group(required=True)
    ck.add_argument("--class", dest="cls")
    ck.add_argument("--kind")
    te = sub.add_mutually_exclusive_group()
    te.add_argument("--ttl")
    te.add_argument("--expires")
    sub.add_argument("--note")
    sub.add_argument("--actor")


def build_parser():
    parser = argparse.ArgumentParser(prog="cfn-folders", description="CFN folder owner labels and safe cleaner")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_create = sub.add_parser("create", help="Create a folder and write its owner label")
    _add_label_args(p_create)
    p_create.set_defaults(func=cmd_create)

    p_label = sub.add_parser("label", help="Label or adopt an existing folder")
    _add_label_args(p_label)
    p_label.add_argument("--adopt", action="store_true")
    p_label.add_argument("--force-owner", action="store_true")
    p_label.set_defaults(func=cmd_label)

    p_show = sub.add_parser("show", help="Show a folder's owner label")
    p_show.add_argument("path")
    p_show.add_argument("--json", action="store_true")
    p_show.set_defaults(func=cmd_show)

    p_extend = sub.add_parser("extend", help="Push a folder's expiry later")
    p_extend.add_argument("path")
    te = p_extend.add_mutually_exclusive_group(required=True)
    te.add_argument("--ttl")
    te.add_argument("--expires")
    p_extend.add_argument("--actor")
    p_extend.set_defaults(func=cmd_extend)

    p_release = sub.add_parser("release", help="Expire a folder now so the next clean can remove it")
    p_release.add_argument("path")
    p_release.add_argument("--actor")
    p_release.set_defaults(func=cmd_release)

    p_list = sub.add_parser("list", help="List labelled folders")
    p_list.add_argument("--expired", action="store_true")
    p_list.add_argument("--owner")
    p_list.add_argument("--class", dest="cls")
    p_list.add_argument("--json", action="store_true")
    p_list.set_defaults(func=cmd_list)

    p_unlab = sub.add_parser("unlabeled", help="Report unlabeled folders under scan roots")
    p_unlab.add_argument("--root", action="append")
    p_unlab.add_argument("--min-age")
    p_unlab.add_argument("--json", action="store_true")
    p_unlab.set_defaults(func=cmd_unlabeled)

    p_clean = sub.add_parser("clean", help="Evaluate and optionally delete expired labelled folders")
    p_clean.add_argument("--act", action="store_true")
    p_clean.add_argument("--root", action="append")
    p_clean.add_argument("--limit", type=int)
    p_clean.add_argument("--json", action="store_true")
    p_clean.set_defaults(func=cmd_clean)

    p_kinds = sub.add_parser("kinds", help="Print built-in classes and loaded kinds")
    p_kinds.add_argument("--json", action="store_true")
    p_kinds.set_defaults(func=cmd_kinds)

    p_where = sub.add_parser("where", help="Print state dir, config path, kinds files, and host")
    p_where.add_argument("--json", action="store_true")
    p_where.set_defaults(func=cmd_where)

    return parser


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except UsageError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    except RefusedError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 3
    except NoLabelError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 4
    except BadLabelError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 5
    except ConfigError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    except Exception as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
