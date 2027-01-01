#!/usr/bin/env python3
"""cfn-mdtwii-guards-lib.py - rule functions H1-H10, H12-H15 for the MDTWII memory-rule hooks.

Called by cfn-mdtwii-pre-guard.sh (mode "pre": PreToolUse) and
cfn-mdtwii-post-check.sh (mode "post": PostToolUse). One function per audit row
(MEMORY_AUDIT_2026-12-13.md section 2a). Each returns None when not relevant, or
a message string to block with. Fail-open: any unexpected error allows the call.

Test overrides (env): MDTWII_MAIN, MDTWII_DESK_WT, MDTWII_CACHE, MDTWII_PROC_ROOT,
MDTWII_HOST_IS_DESKTOP (1/0), MDTWII_SHARED_TARGETS (colon list),
MDTWII_TEST_SCOPE_EXTRA (colon list of H15 roots, globs ok), MDTWII_TEST_SCOPE_FILE (default ~/.config/cfn/mdtwii-test-scope).
"""
import json
import os
import re
import shlex
import sys

HOME = os.path.expanduser("~")
MAIN = os.environ.get("MDTWII_MAIN", os.path.join(HOME, "projects/MDTWII")).rstrip("/")
DESK_WT = os.environ.get("MDTWII_DESK_WT", os.path.join(HOME, "mdtwii-desk-wt")).rstrip("/")
LANE_WT = os.environ.get("MDTWII_LANE_WT", "/mnt/wsl/churn/mdtwii-desk-wt").rstrip("/")   # where builder lanes' worktrees are
CACHE = os.environ.get("MDTWII_CACHE", os.path.join(HOME, ".cache/mdtwii-master")).rstrip("/")
PROC = os.environ.get("MDTWII_PROC_ROOT", "/proc")
SHARED_TARGETS = [p for p in os.environ.get(
    "MDTWII_SHARED_TARGETS", "/mnt/wsl/code/cargo-target:/mnt/wsl/build/cargo-target").split(":") if p]

OPS = set(";&|()\n")
REDIRECT_RE = re.compile(r"^(?:[<>]+[&|]?|&>>?)$")
WRAPPERS = {"command", "sudo", "nohup", "exec", "time", "nice", "stdbuf", "setsid", "builtin", "ionice", "chronic"}
KEYWORDS = {"if", "then", "else", "elif", "do", "while", "until", "!", "{", "}", "fi", "done"}
SHELLS = {"bash", "sh", "zsh", "dash"}


# ---------------------------------------------------------------- parsing
def strip_heredocs(cmd):
    out, lines, i = [], cmd.split("\n"), 0
    while i < len(lines):
        line = lines[i]
        out.append(line)
        m = re.search(r"<<-?\s*['\"]?([A-Za-z_][\w]*)['\"]?", line)
        i += 1
        if m:
            tag = m.group(1)
            while i < len(lines) and lines[i].strip() != tag:
                i += 1
            i += 1
    return "\n".join(out)


def tokenize(cmd):
    lex = shlex.shlex(cmd, posix=True, punctuation_chars=";&|()<>\n")
    lex.whitespace = " \t\r"
    lex.whitespace_split = True
    lex.commenters = ""
    return list(lex)


def split_segments(cmd):
    """Return list of word lists (operators removed; redirect tokens kept)."""
    cmd = strip_heredocs(cmd)
    try:
        toks = tokenize(cmd)
    except ValueError:
        toks = None
    if toks is None:
        return [cmd.split()]
    segs, cur = [], []
    for t in toks:
        if t and all(c in OPS or c in "<>" for c in t) and not REDIRECT_RE.match(t):
            if cur:
                segs.append(cur)
            cur = []
        else:
            cur.append(t)
    if cur:
        segs.append(cur)
    return segs


class Seg:
    def __init__(self, words, cwd):
        self.words = words
        self.cwd = cwd
        self.assigns = {}
        self.exe = ""
        self.args = []
        self._norm()

    def _norm(self):
        w = list(self.words)
        while w:
            t = w[0]
            if t in KEYWORDS:
                w.pop(0)
            elif re.match(r"^[A-Za-z_]\w*=", t):
                k, v = t.split("=", 1)
                self.assigns[k] = v
                w.pop(0)
            elif os.path.basename(t) in ("nice", "ionice"):
                w.pop(0)
                while w and w[0].startswith("-"):
                    if w.pop(0) in ("-n", "-c", "--adjustment", "--class", "--classdata") and w:
                        w.pop(0)
            elif os.path.basename(t) in WRAPPERS:
                w.pop(0)
            elif os.path.basename(t) == "env":
                w.pop(0)
                while w and (w[0].startswith("-") or re.match(r"^[A-Za-z_]\w*=", w[0])):
                    o = w.pop(0)
                    if o in ("-u", "-C", "-S") and w:
                        w.pop(0)
                    elif "=" in o:
                        k, v = o.split("=", 1)
                        self.assigns[k] = v
            elif os.path.basename(t) == "timeout":
                w.pop(0)
                while w and w[0].startswith("-"):
                    w.pop(0)
                if w:
                    w.pop(0)
            else:
                break
        if w:
            self.exe = w[0]
            self.args = w[1:]

    @property
    def base(self):
        return os.path.basename(self.exe)


def build_segments(cmd, cwd, depth=0):
    """Segments incl. bash -c nested ones; tracks cd for cwd."""
    segs = []
    cur = cwd
    for words in split_segments(cmd):
        s = Seg(words, cur)
        if s.base == "cd" and s.args:
            cur = resolve(s.args[-1], cur)
            continue
        segs.append(s)
        i = 0
        while i < len(s.args) and s.args[i] != "-c" and s.args[i][:1] in ("-", "+"):   # "-o pipefail" and "--rcfile f" take a value
            i += 2 if re.match(r"^[-+][A-Za-z]*[oO]$", s.args[i]) or s.args[i] in ("--rcfile", "--init-file") else 1
        if s.base in SHELLS and depth < 3 and s.args[i:i + 1] == ["-c"]:   # "bash script.sh ... -c x" runs the script
            if i + 1 < len(s.args):
                segs.extend(build_segments(s.args[i + 1], cur, depth + 1))
    return segs


def resolve(p, cwd):
    p = os.path.expandvars(os.path.expanduser(p))
    if not os.path.isabs(p):
        p = os.path.join(cwd or "/", p)
    return os.path.normpath(p)


def under(path, root):
    return path == root or path.startswith(root + "/")


def is_mdtwii_path(p):
    return under(p, MAIN) or under(p, DESK_WT)


def host_is_desktop():
    v = os.environ.get("MDTWII_HOST_IS_DESKTOP")
    if v is not None:
        return v == "1"
    try:
        return os.uname().nodename == "OfficeDesktop"
    except Exception:
        return False


def run(args, cwd=None, timeout=3):
    import subprocess  # lazy: most calls never need it
    try:
        r = subprocess.run(args, cwd=cwd, capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout
    except Exception:
        return 127, ""


_caller = {}


def caller_window():
    """session:window of the calling pane via tmux (stubbed in tests)."""
    if "w" not in _caller:
        pane = os.environ.get("TMUX_PANE", "")
        args = ["tmux", "display", "-p"] + (["-t", pane] if pane else []) + ["#{session_name}:#{window_name}"]
        rc, out = run(args)
        _caller["w"] = out.strip() if rc == 0 else ""
    return _caller["w"]


# ---------------------------------------------------------------- H1
def worktree_scheduler_refs(path):
    import glob
    refs = []
    rc, out = run(["crontab", "-l"])
    if rc == 0 and path in out:
        refs.append("crontab -l")
    for f in glob.glob(os.path.join(HOME, ".config/systemd/user/*")) + [os.path.join(HOME, ".bashrc")]:
        try:
            if os.path.isfile(f) and path in open(f, errors="replace").read():
                refs.append(f)
        except OSError:
            pass
    return refs


def check_worktree_gone(path):
    extra = []
    if os.path.isdir(path):
        rc, out = run(["git", "-C", path, "status", "--porcelain", "--ignored"], timeout=10)
        if rc == 0:
            for line in out.splitlines():
                name = line[3:].strip().rstrip("/")
                if os.path.basename(name) in ("extracted", "target") and line.startswith("!!"):
                    continue
                extra.append(line)
    refs = worktree_scheduler_refs(path)
    if not extra and not refs:
        return None
    why = []
    if extra:
        why.append("it holds files that deletion loses (git status --porcelain --ignored): " + "; ".join(extra[:5]))
    if refs:
        why.append("it is named by a scheduled job or shell startup: " + ", ".join(refs))
    return ("BLOCKED [H1 no blind worktree removal]: %s: %s\n"
            "Incident: 11-20 202 worktrees lost ignored files; 12-03 standby-live removed, landing push refused. "
            "Move or commit the files, fix the scheduler reference, then remove it." % (path, " and ".join(why)))


def h1_worktree_remove(ctx):
    import glob
    if ctx.tool != "Bash" or not re.search(r"worktree|rm\b", ctx.cmd):
        return None
    for s in ctx.segs:
        targets = []
        if s.base == "git" and "worktree" in s.args:
            a = s.args
            c = s.cwd
            if "-C" in a and a.index("-C") + 1 < len(a):
                c = resolve(a[a.index("-C") + 1], s.cwd)
            if "remove" in a:
                pos = [x for x in a[a.index("remove") + 1:] if not x.startswith("-")]
                targets = [resolve(x, c) for x in pos]
        elif s.base == "rm":
            flags = "".join(x for x in s.args if x.startswith("-") and not x.startswith("--"))
            if not (re.search(r"[rR]", flags) or "--recursive" in s.args):
                continue
            for x in s.args:
                if x.startswith("-"):
                    continue
                p = resolve(x, s.cwd)
                if "*" in p or "?" in p:
                    targets += [g for g in glob.glob(p) if os.path.isdir(g)]
                else:
                    targets.append(p)
            targets = [t for t in targets if under(t, DESK_WT)]
        for t in targets:
            if not is_mdtwii_path(t):
                continue
            if t == DESK_WT:
                return ("BLOCKED [H1 no blind worktree removal]: %s is the whole desk worktree root. "
                        "Remove worktrees one at a time after checking each." % t)
            m = check_worktree_gone(t)
            if m:
                return m
    return None


# ---------------------------------------------------------------- H2
SEND_SUBS = {"send-keys", "send"}
TMUX_OPT_ARG = {"-L", "-S", "-f", "-c", "-T"}
ROUTINE_KEYS = re.compile(r"^(?:[123]|[yYnN]|Enter|Escape|Esc)$")
PERMISSION_PROMPT_RE = re.compile(r"Do you want to (proceed|make this edit|create|allow)|❯\s*1\.\s*Yes|1\.\s*Yes, and don")


def tmux_send_parts(s):
    """If segment is tmux send-keys/send return (target, key words) else None."""
    if s.base != "tmux":
        return None
    a, i = s.args, 0
    while i < len(a) and a[i].startswith("-"):
        i += 2 if a[i] in TMUX_OPT_ARG else 1
    if i >= len(a) or a[i] not in SEND_SUBS:
        return None
    rest, target, keys = a[i + 1:], "", []
    j = 0
    while j < len(rest):
        t = rest[j]
        if t == "-t" and j + 1 < len(rest):
            target = rest[j + 1]
            j += 2
        elif t.startswith("-t") and len(t) > 2:
            target = t[2:]
            j += 1
        elif t.startswith("-") and not keys:
            j += 1
        else:
            keys.append(t)
            j += 1
    return target, keys


def mdtwii_session(ctx):
    """True when the session's cwd or any path a segment names is inside an MDTWII root (scope list shared with H15)."""
    pats = test_scope_patterns()
    if ctx.cwd and in_test_scope(resolve(ctx.cwd, "/"), pats):
        return True
    for s in ctx.segs:
        for w in [s.exe] + list(s.args):
            if "/" in w and in_test_scope(resolve(w, ctx.cwd), pats):
                return True
    return False


def h2_send_keys(ctx):
    if ctx.tool != "Bash" or "tmux" not in ctx.cmd:
        return None
    in_mdtwii = mdtwii_session(ctx)
    for s in ctx.segs:
        parts = tmux_send_parts(s)
        if parts is None:
            continue
        target, keys = parts
        if not in_mdtwii and not (target or "").startswith("mdtwii"):
            continue  # another project typing into its own panes
        if send_keys_exception(target, keys):
            continue
        return ("BLOCKED [H2 never type into desk panes]: raw tmux send-keys. "
                "Incident: 12-07 text was appended to Michael's own answer and submitted; 12-03 raw sends to Codex never submit. "
                "Use tools/fleet/agent-tell.sh or '~/.claude/skills/cfn-tmux-agents/execute.sh send', or mail the desk.")
    return None


def send_keys_exception(target, keys):
    """User ruling 2026-12-13: an art desk may answer a master permission prompt with one routine key."""
    if not re.match(r"^art desk", caller_window().split(":", 1)[-1]):
        return False
    if target not in ("mdtwii:master", "mdtwii:0", "mdtwii:0.0", "mdtwii:master.0") or not keys:
        return False
    if not (len(keys) == 1 and ROUTINE_KEYS.match(keys[0])
            or len(keys) == 2 and ROUTINE_KEYS.match(keys[0]) and keys[1] == "Enter"):
        return False
    rc, out = run(["tmux", "capture-pane", "-p", "-t", target])
    return rc == 0 and bool(PERMISSION_PROMPT_RE.search(out))


# ---------------------------------------------------------------- H3
def h3_open_pics(ctx):
    if ctx.tool != "Bash" or not re.search(r"cmd\.exe|explorer\.exe|wslview", ctx.cmd):
        return None
    if not re.search(r"/mnt/wsl|\\\\+wsl|//wsl", ctx.cmd) or not mdtwii_session(ctx):
        return None
    for s in ctx.segs:
        b = s.base
        if b == "wslview" or b == "explorer.exe" or (b == "cmd.exe" and "start" in " ".join(s.args)):
            return ("BLOCKED [H3 open pictures through open_pics.sh]: %s on a /mnt/wsl or \\\\wsl path. "
                    "Incident: a Windows security prompt on every open. Use tools/art/open_pics.sh." % b)
    return None


# ---------------------------------------------------------------- H4
def h4_dashboard(ctx):
    if ctx.tool != "Bash" or "dashboard" not in ctx.cmd:
        return None
    for s in ctx.segs:
        if re.match(r"^fleet(\.sh)?$", s.base) and "dashboard" in s.args and "--stop" not in s.args:
            return ("BLOCKED [H4 dashboard stays off]: 'fleet dashboard'. Incident: desktop-wide input lag and a memory leak. "
                    "Only 'fleet dashboard --stop' is allowed.")
    return None


# ---------------------------------------------------------------- H5
def h5_main_branch(ctx):
    if ctx.tool != "Bash" or "git" not in ctx.cmd or not re.search(r"checkout|switch", ctx.cmd):
        return None
    for s in ctx.segs:
        if s.base != "git":
            continue
        a, c = s.args, s.cwd
        while a and a[0].startswith("-"):
            if a[0] == "-C" and len(a) > 1:
                c = resolve(a[1], c)
                a = a[2:]
            elif a[0] in ("-c", "--git-dir", "--work-tree") and len(a) > 1:
                a = a[2:]
            else:
                a = a[1:]
        if not a or not under(c, MAIN) or "/worktrees/" in c:
            continue
        sub, rest = a[0], a[1:]
        bad = False
        if sub == "checkout":
            bad = any(x in ("-b", "-B", "--orphan") for x in rest)
        elif sub == "switch":
            pos = [x for x in rest if not x.startswith("-")]
            create = any(x in ("-c", "-C", "--create", "--force-create", "--orphan") for x in rest)
            bad = create or bool(pos and pos[0] != "main")
        if bad:
            return ("BLOCKED [H5 no branch switch in the main checkout]: %s. "
                    "Incident: 12-04 the main checkout was left on a landing branch and the 10-minute sync refused three times. "
                    "Use your own worktree (git worktree add) for any other branch." % MAIN)
    return None


# ---------------------------------------------------------------- H6
CARGO_SUBS = {"build", "test", "check", "clippy", "run", "bench", "nextest", "doc"}


def in_shared_target(p):
    p = os.path.normpath(os.path.expandvars(os.path.expanduser(p)))
    return any(under(p, t) for t in SHARED_TARGETS)


def h6_cargo_target(ctx):
    if ctx.tool != "Bash" or "cargo" not in ctx.cmd or not host_is_desktop():
        return None
    for s in ctx.segs:
        sub = [x for x in s.args if not x.startswith("-") and not x.startswith("+")][:1]
        if s.base != "cargo" or not sub or sub[0] not in CARGO_SUBS:
            continue
        if not (is_mdtwii_path(s.cwd) or is_mdtwii_path(ctx.cwd)):
            continue
        msg = None
        if re.search(r"env\s+(?:-\S+\s+)*-u\s+CARGO_TARGET_DIR|unset\s+CARGO_TARGET_DIR", ctx.cmd):
            msg = "the command unsets CARGO_TARGET_DIR"
        else:
            eff = s.assigns.get("CARGO_TARGET_DIR")
            for i, x in enumerate(s.args):
                if x == "--target-dir" and i + 1 < len(s.args):
                    eff = s.args[i + 1]
                elif x.startswith("--target-dir="):
                    eff = x.split("=", 1)[1]
            if eff is None:
                m = re.search(r"\bCARGO_TARGET_DIR=(\S+)", ctx.cmd) or re.search(r"export\s+CARGO_TARGET_DIR=(\S+)", ctx.cmd)
                eff = m.group(1).strip("'\"") if m else os.environ.get("CARGO_TARGET_DIR")
            if eff and in_shared_target(eff):
                msg = "the effective target dir %s is shared" % eff
        if msg:
            return ("BLOCKED [H6 no cargo into a shared target]: %s. Incident: 12-08 the code disk filled to 100%%; "
                    "12-04 false reds from another lane's rlib. Use the lane's own CARGO_TARGET_DIR (do not unset it)." % msg)
    return None


# ---------------------------------------------------------------- H7
GATE_RE = re.compile(r"(?:^|/)(?:tools/dev/scoped-gate\.sh|tools/vps/gate\.sh)$")


def h7_desktop_gate(ctx):
    if ctx.tool != "Bash" or "gate" not in ctx.cmd or not host_is_desktop() or not mdtwii_session(ctx):
        return None
    for s in ctx.segs:
        if s.base in ("ssh", "scp", "rsync"):
            continue
        cands = [s.exe] + (s.args[:1] if s.base in SHELLS or s.base == "exec" else [])
        if any(GATE_RE.search(c) for c in cands):
            return ("BLOCKED [H7 no gate on the desktop]: %s. Incident: 11-29 a 68 GB target and the churn disk at 97%%. "
                    "Run the gate on the server (tools/vps/gate.sh through the server path)." % s.exe)
    return None


# ---------------------------------------------------------------- H10
def is_lanes_tsv(p, cwd):
    return resolve(p, cwd) == CACHE + "/lanes.tsv"


def h10_lanes_tsv(ctx):
    if ctx.tool in ("Edit", "Write", "MultiEdit"):
        fp = ctx.ti.get("file_path") or ""
        if fp and is_lanes_tsv(fp, ctx.cwd):
            return ("BLOCKED [H10 lanes.tsv only through start-worker]: %s edited by hand. "
                    "Incident: 12-12 hand rows made the nightly expiry refuse the whole roster. Use tools/fleet/start-worker.sh." % fp)
        return None
    if ctx.tool != "Bash" or "lanes.tsv" not in ctx.cmd:
        return None
    for s in ctx.segs:
        if s.base == "start-worker.sh" or (s.base in SHELLS and s.args and os.path.basename(s.args[0]) == "start-worker.sh"):
            continue
        w, hit = s.words, False
        for i, t in enumerate(w):
            if REDIRECT_RE.match(t) and t.startswith(">") and i + 1 < len(w) and is_lanes_tsv(w[i + 1], s.cwd):
                hit = True
            m = re.match(r"^\d*>>?(.+)$", t)
            if m and is_lanes_tsv(m.group(1), s.cwd):
                hit = True
        writes = s.base in ("tee", "truncate", "mv", "cp", "dd", "install", "rm", "ln") or (s.base == "sed" and any(x.startswith("-i") or x == "--in-place" for x in s.args))
        if writes and any(is_lanes_tsv(x.split("=")[-1], s.cwd) for x in s.args if "lanes.tsv" in x):
            hit = True
        if hit:
            return ("BLOCKED [H10 lanes.tsv only through start-worker]: write to %s/lanes.tsv. "
                    "Incident: 12-12 hand rows made the nightly expiry refuse the whole roster. Use tools/fleet/start-worker.sh." % CACHE)
    return None


# ---------------------------------------------------------------- H12
def em_job_from_words(words):
    """desk-em.sh [flags] JOB SHA ... -> JOB (the token followed by a hex sha)."""
    for i in range(len(words) - 1):
        if re.match(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,95}$", words[i]) and re.match(r"^[0-9a-f]{7,40}$", words[i + 1]):
            return words[i]
    return None


def em_waiting(job):
    try:
        lines = [l for l in open("%s/em-%s.out" % (CACHE, job), errors="replace").read().splitlines() if l.strip()]
        return bool(lines) and lines[-1].startswith("waiting:")
    except OSError:
        return False


def desk_em_procs():
    import glob
    out = []
    for d in glob.glob(PROC + "/[0-9]*"):
        try:
            words = open(d + "/cmdline", "rb").read().decode(errors="replace").split("\0")
        except OSError:
            continue
        if any(os.path.basename(w) == "desk-em.sh" for w in words):
            out.append((os.path.basename(d), em_job_from_words(words), words))
    return out


def is_em_router(words):
    """python3 ... -m tools.router.run ... desk-em.sh ...: the run may still be waiting inside the router."""
    return os.path.basename(words[0]).startswith("python") and ("-m", "tools.router.run") in zip(words, words[1:])


def em_router_waiting(pid, job, procs):
    """True only when no desk-em.sh runs below the router. An unreadable process tree counts as started."""
    if any(j == job and not is_em_router(w) for _, j, w in procs):
        return False                                     # this job's desk-em.sh is up, even if cut loose from the router
    kids = {}
    try:
        for p in os.listdir(PROC):
            if not p.isdigit():
                continue
            try:
                with open("%s/%s/stat" % (PROC, p), errors="replace") as f:
                    ppid = f.read().rsplit(")", 1)[1].split()[1]
            except (OSError, IndexError):
                if os.path.isdir("%s/%s" % (PROC, p)):
                    return False
                continue                                 # ended while we looked
            kids.setdefault(ppid, []).append(p)
        todo, seen = list(kids.get(pid, [])), set()
        while todo:
            p = todo.pop()
            if p in seen:
                continue
            seen.add(p)
            with open("%s/%s/cmdline" % (PROC, p), "rb") as f:
                if b"desk-em.sh" in f.read():
                    return False
            todo += kids.get(p, [])
    except OSError:
        return False
    return os.path.isdir("%s/%s" % (PROC, pid))


def em_cancellable(proc, procs):
    pid, job, words = proc
    if not job:
        return False
    return em_router_waiting(pid, job, procs) if is_em_router(words) else em_waiting(job)


def em_block(job):
    return ("BLOCKED [H12 cancel EditMode only while waiting]: desk-em.sh job %s is not at 'waiting:' (tail -1 %s/em-%s.out), or its router has already started it or could not be read. "
            "Incident: 12-08 an orphaned Unity run held a copy and three runs stalled. Let a started run finish." % (job, CACHE, job))


def h12_em_cancel(ctx):
    if ctx.tool == "TaskStop":
        return h12_taskstop(ctx)
    if ctx.tool != "Bash" or not re.search(r"\b(kill|pkill|killall)\b", ctx.cmd):
        return None
    procs = desk_em_procs()
    if not procs:
        return None
    for s in ctx.segs:
        if s.base not in ("kill", "pkill", "killall"):
            continue
        a = s.args
        if s.base == "kill":
            ids, skip = [], False
            for i, x in enumerate(a):
                if skip:
                    skip = False
                elif x in ("-s", "-n"):
                    skip = True
                elif re.match(r"^\d+$", x):
                    ids.append(x)
            dyn = any(("$" in x or "ps" in x or "pgrep" in x) for x in a if not x.startswith("-"))
            targets = [p for p in procs if p[0] in ids]
            if dyn and re.search(r"desk-em", ctx.cmd):
                targets = procs
        else:
            pats = [x for x in a if not x.startswith("-")]
            targets = [p for p in procs if any(re.search(re.escape(x) if s.base == "killall" else x, "desk-em.sh") for x in pats)]
        for t in targets:
            if not em_cancellable(t, procs):
                return em_block(t[1] or "?")
    return None


def h12_taskstop(ctx):
    tid, tp = ctx.ti.get("task_id") or ctx.ti.get("shell_id") or "", ctx.d.get("transcript_path") or ""
    if not tid or not tp or not os.path.isfile(tp):
        return None
    try:
        size = os.path.getsize(tp)
        with open(tp, "rb") as f:
            f.seek(max(0, size - 8_000_000))
            lines = f.read().decode(errors="replace").splitlines()
    except OSError:
        return None
    use_id = None
    for l in lines:
        if re.search(r'"backgroundTaskId"\s*:\s*"%s"' % re.escape(tid), l):
            try:
                use_id = json.loads(l)["message"]["content"][0]["tool_use_id"]
            except Exception:
                pass
    if not use_id:
        return None
    for l in lines:
        if use_id in l and "tool_use" in l:
            try:
                for c in json.loads(l)["message"]["content"]:
                    if c.get("type") == "tool_use" and c.get("id") == use_id:
                        cmd = (c.get("input") or {}).get("command") or ""
                        if "desk-em.sh" in cmd:
                            words = [w for seg in split_segments(cmd) for w in seg]
                            job = em_job_from_words(words)
                            procs = desk_em_procs()
                            routers = [p for p in procs if job and p[1] == job and is_em_router(p[2])]
                            if routers:
                                safe = all(em_cancellable(p, procs) for p in routers)
                            else:
                                safe = bool(job) and em_waiting(job)
                            if not safe:
                                return em_block(job or "?")
                        return None
            except Exception:
                pass
    return None


# ---------------------------------------------------------------- H13
def h13_desk27_owner(ctx):
    if ctx.tool != "Bash" or "spawn" not in ctx.cmd:
        return None
    spawns = [s for s in ctx.segs if s.base == "execute.sh" and [x for x in s.args if not x.startswith("-")][:1] == ["spawn"]]
    if not spawns:
        return None
    me = "mdtwii-27-desk"
    if me not in os.environ.get("MAILBOX_SESSION", "") and me not in caller_window():
        return None
    want = "michael/s/" + me
    for s in spawns:
        a = s.args
        ok = any(x == "--owner=" + want for x in a) or any(x == "--owner" and i + 1 < len(a) and a[i + 1] == want for i, x in enumerate(a))
        if not ok:
            return ("BLOCKED [H13 desk 27 spawns carry --owner]: execute.sh spawn without '--owner %s'. "
                    "Incident: the master received desk 27's status mail. Add the flag." % want)
    return None


# ---------------------------------------------------------------- H15
H15_MSG = ("BLOCKED [H15 tests go through the scheduler]: %s. Rule: MDTWII CLAUDE.md test placement (user 12-02/12-05/12-14). "
           "Use tools/dev/desktop-lane-test.sh <job> <sha> -- <cmd>, tools/m2 test ..., or tools/dev/lane-test-router.py submit.")
H15_FLAGS_WITH_VALUE = {"-C", "--prefix", "--dir", "--manifest-path", "-p", "--package", "--filter", "-F"}


def test_scope_patterns():
    """MDTWII roots + env MDTWII_TEST_SCOPE_EXTRA (colon list) + ~/.config/cfn/mdtwii-test-scope; entries may be globs."""
    pats = [MAIN, DESK_WT, os.path.join(HOME, "fleet-repos/MDTWII*")]
    pats += [p for p in os.environ.get("MDTWII_TEST_SCOPE_EXTRA", "").split(":") if p]
    f = os.environ.get("MDTWII_TEST_SCOPE_FILE", os.path.join(HOME, ".config/cfn/mdtwii-test-scope"))
    try:
        for line in open(f, errors="replace").read().splitlines():
            line = line.strip()
            if line and not line.startswith("#"):
                pats.append(os.path.expanduser(line))
    except OSError:
        pass
    return [p.rstrip("/") or "/" for p in pats]


def in_test_scope(path, pats):
    import fnmatch
    p = os.path.normpath(path)
    while True:
        if any(fnmatch.fnmatchcase(p, g) for g in pats):
            return True
        parent = os.path.dirname(p)
        if parent == p:
            return False
        p = parent


# Flags that take a separate value token, per runner: their value is not the subcommand.
H15_VALUED = {
    "cargo": ("--manifest-path", "--config", "-Z", "--color", "-C", "--target-dir", "--lockfile-path"),
    "npm": ("--prefix", "-C", "--workspace", "-w", "--userconfig"),
    "pnpm": ("--dir", "-C", "--filter", "-F", "--workspace-dir"),
    "yarn": ("--cwd",),
}


def h15_positionals(a, valued):
    """Non-flag args, skipping +toolchain and the value of flags that take one."""
    out, skip = [], False
    for x in a:
        if skip:
            skip = False
            continue
        if x.startswith("+") or x.startswith("-"):
            skip = x in valued
            continue
        out.append(x)
    return out


def h15_runner(s):
    """True when the segment itself runs a test/build runner (not a wrapper that receives one as argument)."""
    b, a = s.base, s.args
    pos = h15_positionals(a, H15_VALUED.get(b, ()))
    if b == "cargo":
        return bool(pos) and pos[0] in ("test", "build", "nextest")
    if b in ("npm", "pnpm", "yarn"):
        if pos[:1] == ["test"] or pos[:1] == ["t"]:
            return True
        if pos[:1] in (["run"], ["run-script"]) and len(pos) > 1 and pos[1].startswith("test"):
            return True
        return b == "pnpm" and pos[:1] == ["exec"] and pos[1:2] == ["playwright"] and "test" in pos[2:3]
    if b in ("npx", "playwright"):
        rest = pos[1:] if b == "npx" and pos[:1] == ["playwright"] else (pos if b == "playwright" else [])
        return rest[:1] == ["test"]
    if b == "node":
        return "--test" in a
    if b == "pytest" or b == "py.test":
        return True
    if re.match(r"^python[\d.]*$", b):
        return "-m" in a and a[a.index("-m") + 1:a.index("-m") + 2] == ["pytest"]
    return False


H15_LANE_MSG = ("BLOCKED [H15 a lane's cargo goes through the scheduler]: %s. Commit, then run "
                "tools/m2 test lane-broker submit <job> --package <crate> [--test <target>] [--action test|clippy], "
                "or, when it must be this desktop, bash tools/dev/desktop-lane-test.sh <job> <sha> -- <cmd>. "
                "Incident: 2026-12-31 a build folder in /tmp took 32 GB and closed the desktop for everyone.")
H15_LANE_SUBS = {"test", "t", "build", "b", "nextest", "run", "r", "clippy", "bench"}


def h15_lane_cargo(s, ctx):
    """True for a cargo build, test, run or clippy typed in a lane; cargo check only when its build folder is in /tmp."""
    if s.base != "cargo" or not (under(ctx.cwd, LANE_WT) or under(s.cwd or "", LANE_WT)):
        return False
    pos = h15_positionals(s.args, H15_VALUED["cargo"])
    if not pos or pos[0] not in H15_LANE_SUBS | {"check", "c"}:
        return False
    if pos[0] in H15_LANE_SUBS:
        return True
    target = s.assigns.get("CARGO_TARGET_DIR")
    for i, x in enumerate(s.args):
        if x == "--target-dir" and i + 1 < len(s.args):
            target = s.args[i + 1]
        elif x.startswith("--target-dir="):
            target = x.split("=", 1)[1]
    if target is None:
        m = re.search(r"\bCARGO_TARGET_DIR=(\S+)", ctx.cmd)
        target = m.group(1).strip("'\";") if m else os.environ.get("CARGO_TARGET_DIR", "")
    return bool(target) and under(resolve(target, s.cwd), "/tmp")


def h15_scheduler_only(ctx):
    if ctx.tool != "Bash" or not host_is_desktop():
        return None
    pats = None
    for s in ctx.segs:
        if h15_lane_cargo(s, ctx):
            return H15_LANE_MSG % " ".join([s.exe] + s.args)[:200]
        if not h15_runner(s):
            continue
        dirs = [s.cwd, ctx.cwd]
        a = s.args
        for i, x in enumerate(a[:-1]):
            if x in ("-C", "--prefix", "--dir"):
                dirs.append(resolve(a[i + 1], s.cwd))
            elif x == "--manifest-path":
                dirs.append(os.path.dirname(resolve(a[i + 1], s.cwd)))
        if pats is None:
            pats = test_scope_patterns()
        if any(d and in_test_scope(d, pats) for d in dirs):
            return H15_MSG % " ".join([s.exe] + a)[:200]
    return None


PRE_RULES = [h1_worktree_remove, h2_send_keys, h3_open_pics, h4_dashboard, h5_main_branch,
             h6_cargo_target, h7_desktop_gate, h10_lanes_tsv, h12_em_cancel, h13_desk27_owner,
             h15_scheduler_only]


# ---------------------------------------------------------------- post rules
def first_line(path):
    try:
        with open(path, errors="replace") as f:
            return f.readline().rstrip("\n")
    except OSError:
        return None


def h8_pass_first_line(path, d):
    b = os.path.basename(path)
    if not (re.match(r"^REVIEW_.*\.md$", b) or re.match(r".*-REVIEW\.md$", b) or re.match(r"^REVIEW-R.*\.md$", b)):
        return None
    fl = first_line(path)
    if fl is None or not fl.startswith("PASS"):
        return None
    if re.match(r"^PASS [0-9a-f]{40}$", fl):
        return None
    return ("H8 PASS first line: %s starts %r but must match ^PASS [0-9a-f]{40}$ (plain sha, no quotes, nothing after). "
            "Incident: 11-26 five PASS files with a quoted sha failed the push guard. Rewrite line 1 (write() in JS, not a quoted shell echo)." % (path, fl[:80]))


def h9_receipt_heading(path, d):
    b = os.path.basename(path)
    if d.get("tool_name") != "Write" or not re.match(r"^LANDED_.*\.md$", b):
        return None
    try:
        text = open(path, errors="replace").read()
    except OSError:
        return None
    problems = []
    fl = text.split("\n", 1)[0]
    if not re.match(r"^# .+ landed \d{4}-\d{2}-\d{2} \d{2}:\d{2}Z", fl):
        problems.append("first line %r must match '# <batch> landed YYYY-MM-DD HH:MMZ'" % fl[:80])
    if not re.search(r"^\s*main [0-9a-f]{7,40} -> [0-9a-f]{7,40}", text, re.M):
        problems.append("no 'main <old> -> <new>' line")
    if not problems:
        return None
    return "H9 receipt heading: %s: %s. gantt-sync misses other headings, so landed items stay 'landing'." % (path, "; ".join(problems))


PATH_TOKEN_RE = re.compile(r"[~/\w.\-]*[\w\-]*(?:/[\w.\-]+)+\.md|[\w.\-]*HANDOFF[\w.\-]*\.md|[\w.\-]*handoff[\w.\-]*\.md")


def h14_handoff_path(path, d):
    b = os.path.basename(path)
    if d.get("tool_name") != "Write" or not re.match(r"^BRIEF_.*\.md$", b):
        return None
    try:
        lines = open(path, errors="replace").read().splitlines()
    except OSError:
        return None
    bad = []
    for l in lines:
        if not re.search(r"handoff", l, re.I):
            continue
        for tok in PATH_TOKEN_RE.findall(l):
            if not re.search(r"handoff", tok, re.I):
                continue
            if not tok.startswith("/") and not tok.startswith("~"):
                bad.append("relative path %s" % tok)
            elif under(os.path.expanduser(tok), MAIN):
                bad.append("path %s is under the main checkout" % tok)
    if not bad:
        return None
    return ("H14 handoff path (warning): %s names a handoff with %s. Give an absolute path inside the lane's own worktree "
            "(%s/<lane>/planning/fleet-main/handoffs/X-HANDOFF.md) and say 'commit it on your branch'. "
            "Incident: 12-10 two lanes wrote handoffs untracked in the main checkout, a re-PASS round each." % (path, "; ".join(sorted(set(bad))[:3]), DESK_WT))


POST_RULES = [h8_pass_first_line, h9_receipt_heading, h14_handoff_path]


# ---------------------------------------------------------------- entry
class Ctx:
    pass


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "pre"
    try:
        d = json.loads(sys.stdin.read())
    except Exception:
        return 0
    if not isinstance(d, dict):
        return 0
    ti = d.get("tool_input") or {}
    if not isinstance(ti, dict):
        return 0
    tool = d.get("tool_name") or ""
    if mode == "post":
        path = ti.get("file_path") or ""
        if tool not in ("Write", "Edit", "MultiEdit") or not path:
            return 0
        pats = test_scope_patterns()
        cwd = d.get("cwd") or ""
        if not (in_test_scope(resolve(path, cwd or "/"), pats) or (cwd and in_test_scope(resolve(cwd, "/"), pats))):
            return 0  # H8 H9 H14 are MDTWII file formats; other projects' REVIEW/LANDED/BRIEF files are theirs
        for rule in POST_RULES:
            try:
                msg = rule(path, d)
            except Exception:
                msg = None
            if msg:
                print(json.dumps({"decision": "block", "reason": msg}))
                return 0
        return 0
    ctx = Ctx()
    ctx.d, ctx.tool, ctx.ti = d, tool, ti
    ctx.cwd = d.get("cwd") or os.getcwd()
    ctx.cmd = ti.get("command") or "" if tool == "Bash" else ""
    ctx.segs = build_segments(ctx.cmd, ctx.cwd) if ctx.cmd else []
    for rule in PRE_RULES:
        try:
            msg = rule(ctx)
        except Exception:
            msg = None
        if msg:
            sys.stderr.write(msg + "\n")
            return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
