#!/usr/bin/env python3
"""cfn-harness-audit: scan Claude Code session logs (~/.claude/projects) and report, per project,
first-turn context, top hook injections, skill use (incl. path calls), agent spawns and model mix,
top tool errors and guard hits. Exit 2 when no session file was read."""
import argparse, collections, datetime, glob, json, os, re, sys

SKILL_RE = re.compile(r"Skill\(\{\s*skill:\s*['\"]([^'\"]+)")
AGENT_RE = re.compile(r"subagent_type['\"]?\s*:\s*['\"]([^'\"]+)")
MODEL_RE = re.compile(r"model['\"]?\s*:\s*['\"](sonnet|opus|haiku|fable)")
PATH_SKILL_RE = re.compile(r"\.claude/skills/([a-zA-Z0-9_.-]+)/")
BLOCK_RE = re.compile(r"(PreToolUse:[A-Za-z|]+ hook|hook (?:error|blocked)|BLOCKED|blocked by|cfn-[a-z0-9-]+(?:guard|careful)[a-z0-9-]*)", re.I)
GUARD_NAME_RE = re.compile(r"(cfn-[a-z0-9-]+\.sh|[a-z0-9-]+-guard(?:\.sh)?)")
NORM_RE = re.compile(r"[0-9a-f]{6,}|\d+")


def text_of(c):
    if isinstance(c, str):
        return c
    if isinstance(c, list):
        return "\n".join(text_of(x.get("content") if isinstance(x, dict) and "content" in x
                                 else (x.get("text", "") if isinstance(x, dict) else x)) for x in c)
    return ""


def stats(v):
    v = sorted(v)
    return {"n": len(v), "median": v[len(v) // 2], "mean": int(sum(v) / len(v)), "p90": v[int(len(v) * 0.9)]}


def label(dirname):
    return re.sub(r"^-home-[^-]+-(projects-)?", "", dirname) or dirname


def new_proj():
    return {"files": 0, "ctx": {"main": [], "sub": []}, "hook": collections.Counter(), "hook_n": collections.Counter(),
            "skills": collections.Counter(), "path_skills": collections.Counter(), "agents": collections.Counter(),
            "models": collections.Counter(), "errors": collections.Counter(), "guards": collections.Counter()}


def scan_file(f, sub, p):
    first = None
    for line in open(f, errors="ignore"):
        try:
            e = json.loads(line)
        except ValueError:
            continue
        t = e.get("type")
        if t == "attachment":
            a = e.get("attachment") or {}
            if a.get("type") in ("hook_success", "hook_additional_context"):
                hn = a.get("hookName") or a.get("hookEvent") or "ctx"
                cont = a.get("content")
                cont = cont if isinstance(cont, str) else json.dumps(cont)
                k = (hn, cont[:50])
                p["hook"][k] += len(cont)
                p["hook_n"][k] += 1
        elif t == "assistant":
            m = e.get("message") or {}
            u = m.get("usage") or {}
            if first is None and u:
                first = u.get("input_tokens", 0) + u.get("cache_creation_input_tokens", 0) + u.get("cache_read_input_tokens", 0)
            for c in m.get("content") or []:
                if not isinstance(c, dict) or c.get("type") != "tool_use":
                    continue
                n, inp = c.get("name"), c.get("input") or {}
                blob = json.dumps(inp)
                if n == "Skill":
                    p["skills"][inp.get("skill", "?")] += 1
                if n in ("Agent", "Task"):
                    p["agents"][inp.get("subagent_type", "general-purpose")] += 1
                    p["models"][inp.get("model", "(none)")] += 1
                if n == "REPL":
                    for s in SKILL_RE.findall(blob):
                        p["skills"][s] += 1
                    for a_ in AGENT_RE.findall(blob):
                        p["agents"][a_] += 1
                    if "Agent(" in blob:
                        for mm in MODEL_RE.findall(blob):
                            p["models"][mm] += 1
                for s in set(PATH_SKILL_RE.findall(blob)):
                    p["path_skills"][s] += 1
        elif t == "user":
            c = (e.get("message") or {}).get("content")
            if isinstance(c, list):
                for x in c:
                    if not (isinstance(x, dict) and x.get("type") == "tool_result"):
                        continue
                    rt = text_of(x.get("content"))
                    if x.get("is_error"):
                        p["errors"][NORM_RE.sub("#", rt.strip())[:70]] += 1
                    if BLOCK_RE.search(rt[:3000]):
                        for gn in set(GUARD_NAME_RE.findall(rt[:3000])):
                            p["guards"][gn] += 1
    if first:
        p["ctx"]["sub" if sub else "main"].append(first)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--since", default=(datetime.date.today() - datetime.timedelta(days=7)).isoformat(), help="YYYY-MM-DD, files modified on/after")
    ap.add_argument("--group-env", default="", metavar="VAR", help="env var naming one group; when set, every project folds into it")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args()
    root = os.environ.get("CFN_AUDIT_ROOT") or os.path.expanduser("~/.claude/projects")
    if not os.path.isdir(root):
        print(f"audit: no projects dir {root}", file=sys.stderr)
        return 2
    forced = os.environ.get(a.group_env, "") if a.group_env else ""
    projs = collections.defaultdict(new_proj)
    rows = 0
    for d in sorted(os.listdir(root)):
        files = glob.glob(f"{root}/{d}/*.jsonl") + glob.glob(f"{root}/{d}/*/subagents/*.jsonl")
        for f in files:
            try:
                if datetime.date.fromtimestamp(os.path.getmtime(f)).isoformat() < a.since:
                    continue
            except OSError:
                continue
            p = projs[forced or label(d)]
            p["files"] += 1
            rows += 1
            scan_file(f, "/subagents/" in f, p)
    if rows == 0:
        print(f"audit: zero session files since {a.since} under {root}", file=sys.stderr)
        return 2
    out = []
    top = lambda c, n=15: [{"error": k, "count": v} for k, v in c.most_common(n)]
    for name, p in sorted(projs.items()):
        out.append({
            "project": name, "files": p["files"],
            "first_ctx": {r: stats(v) for r, v in p["ctx"].items() if v},
            "hook_injections": [{"hook": k[0], "sample": k[1], "chars": v, "count": p["hook_n"][k]} for k, v in p["hook"].most_common(15)],
            "skills": dict(p["skills"].most_common()), "path_skills": dict(p["path_skills"].most_common()),
            "agents": dict(p["agents"].most_common()), "agent_models": dict(p["models"].most_common()),
            "tool_errors": top(p["errors"]), "guard_hits": dict(p["guards"].most_common(15)),
        })
    if a.json:
        json.dump({"since": a.since, "projects": out}, sys.stdout, indent=1)
        print()
        return 0
    print(f"harness audit since {a.since}: {len(out)} project(s), {rows} session file(s)")
    for o in out:
        print(f"\n== {o['project']} ({o['files']} files)")
        for r, s in o["first_ctx"].items():
            print(f"  first-turn ctx {r}: median {s['median']} p90 {s['p90']} n={s['n']}")
        for h in o["hook_injections"][:8]:
            print(f"  hook {h['hook']}: {h['chars']} chars x{h['count']}")
        for k in ("skills", "path_skills", "agents", "agent_models", "guard_hits"):
            if o[k]:
                print(f"  {k}: " + ", ".join(f"{n}={c}" for n, c in list(o[k].items())[:12]))
        for e in o["tool_errors"][:8]:
            print(f"  error x{e['count']}: {e['error']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
