#!/usr/bin/env python3
"""Sample new redis-cli processes for SECS seconds and print a JSON census.

Each call is attributed to its caller by walking the parent chain (watcher, hook, or
"mailbox.sh <command>"). Bytes are /proc/<pid>/io rchar; every call pays a fixed
startup read (libraries, certificates), so net_bytes subtracts a low percentile of
per-call rchar from each call. Linux procfs only.
"""
import collections, json, os, re, sys, time

POLL = 0.015          # seconds between /proc scans; calls shorter than this are missed
CHAIN_DEPTH = 7
BASE_PCT = 0.2        # percentile of per-call rchar taken as the start-up read

def rd(path):
    try:
        with open(path, 'rb') as f:
            return f.read()
    except OSError:
        return b''

def chain(pid):
    out = []
    for _ in range(CHAIN_DEPTH):
        stat = rd(f'/proc/{pid}/stat').decode('utf8', 'replace')
        if not stat:
            break
        pid = stat.rsplit(')', 1)[1].split()[1]
        out.append(rd(f'/proc/{pid}/cmdline').replace(b'\0', b' ').decode('utf8', 'replace')[:300])
        if pid in ('0', '1'):
            break
    return ' < '.join(out)

def who(c):
    if 'mailbox-watch.sh' in c:
        return 'watcher'
    hook = 'hook:' if 'cfn-mailbox-hook' in c else ''
    m = re.search(r'mailbox\.sh (\S+)', c)
    if m:
        return hook + 'mailbox.sh ' + m.group(1)
    for part in c.split(' < '):           # first named script in the chain
        m = re.search(r'([\w.-]+\.(?:sh|py))\b', part)
        if m:
            return hook + m.group(1)
    return hook + (c[:60] or '?')

def command(argv):
    # A script run by its interpreter shows as "python3 /path/redis-cli ...": start after redis-cli.
    j = next((i for i, a in enumerate(argv) if os.path.basename(a) == 'redis-cli'), 0) + 1
    while j < len(argv):
        if argv[j] in ('-h', '-p', '--user', '-n', '-a', '-u'):
            j += 2
        elif argv[j].startswith('-'):
            j += 1
        else:
            break
    rest = argv[j:]
    cmd = rest[0].upper() if rest else 'stdin'
    key = (rest[1] if len(rest) > 1 else '').split(':')[0][:30]
    return cmd, key

def main():
    secs = float(sys.argv[1])
    match = re.compile(os.environ.get('CFN_CENSUS_CLI_MATCH', ''))  # only count matching cmdlines
    end = time.time() + secs
    known = set(p for p in os.listdir('/proc') if p.isdigit())
    pend, seen = {}, {}
    while time.time() < end:
        now = time.time()
        cur = set(p for p in os.listdir('/proc') if p.isdigit())
        for p in cur - known:
            pend[p] = now
        known = cur
        for p, t in list(pend.items()):
            if p not in cur or now - t > 1:
                pend.pop(p, None)
                continue
            if rd(f'/proc/{p}/comm').strip() == b'redis-cli':
                argv = [x.decode('utf8', 'replace') for x in rd(f'/proc/{p}/cmdline').split(b'\0') if x]
                if not argv or not match.search(' '.join(argv)):
                    pend.pop(p)
                    continue
                cmd, key = command(argv)
                seen[p] = {'cmd': cmd, 'key': key, 'chain': chain(p), 'r': 0}
                pend.pop(p)
        for p in list(seen):
            if p in cur:
                io = dict(l.split(': ') for l in rd(f'/proc/{p}/io').decode().strip().split('\n') if ': ' in l)
                if 'rchar' in io:
                    seen[p]['r'] = max(seen[p]['r'], int(io['rchar']))
        time.sleep(POLL)
    calls = list(seen.values())
    # Start-up read per call: 20th percentile, not the minimum. A call last read before it
    # finished loading shows a tiny rchar, and a minimum baseline then counts every other
    # call's libraries as download (48 GB/day on 2026-12-17 instead of ~2).
    rs = sorted(c['r'] for c in calls if c['r'] > 0)
    base = int(os.environ.get('CFN_CENSUS_BASELINE') or (rs[int(len(rs) * BASE_PCT)] if rs else 0))
    agg = collections.defaultdict(lambda: {'calls': 0, 'rchar': 0, 'net': 0, 'example': ''})
    for c in calls:
        a = agg[(who(c['chain']), c['cmd'], c['key'])]
        a['calls'] += 1
        a['rchar'] += c['r']
        a['net'] += max(c['r'] - base, 0)
        a['example'] = a['example'] or c['chain'][:400]
    callers = [dict(who=k[0], cmd=k[1], key=k[2], **v) for k, v in agg.items()]
    callers.sort(key=lambda x: (-x['net'], -x['calls']))
    print(json.dumps({
        'secs': secs, 'calls': len(calls), 'baseline_bytes': base,
        'net_bytes': sum(max(c['r'] - base, 0) for c in calls),
        'callers': callers,
    }))

if __name__ == '__main__':
    main()
