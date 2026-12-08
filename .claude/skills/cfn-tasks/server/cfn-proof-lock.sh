#!/usr/bin/env bash
# cfn-proof-lock.sh: install and administer the server-side landing proof receive lock.
# Usage: cfn-proof-lock.sh <verb> <bare> [args...]
# Verbs: install | uninstall | status | mode <warn|enforce|off> | check <sha> | off --hours N --reason "..." | on
# Exit codes: 0 ok, 2 usage, 3 not a bare repo, hook dir unwritable, or python3 < 3.8.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
MARKER="# cfn-proof-lock managed pre-receive"

usage() {
    cat >&2 <<'EOF'
Usage: cfn-proof-lock.sh <verb> <bare-repo> [args...]
  install <bare>
  uninstall <bare>
  status <bare>
  mode <bare> warn|enforce|off
  check <bare> <sha>
  off <bare> --hours N --reason "..."
  on <bare>
EOF
    exit 2
}

require_python() {
    if ! command -v python3 >/dev/null 2>&1; then
        echo "cfn-proof-lock: python3 not found" >&2
        exit 3
    fi
    if ! python3 -c 'import sys; assert sys.version_info >= (3, 8)' 2>/dev/null; then
        echo "cfn-proof-lock: python3 >= 3.8 required" >&2
        exit 3
    fi
}

require_bare() {
    local bare="$1"
    if [ ! -d "$bare" ]; then
        echo "cfn-proof-lock: not a directory: $bare" >&2
        exit 3
    fi
    local is_bare
    is_bare=$(git -C "$bare" rev-parse --is-bare-repository 2>/dev/null || true)
    if [ "$is_bare" != "true" ]; then
        echo "cfn-proof-lock: not a bare git repository: $bare" >&2
        exit 3
    fi
}

find_proof_format() {
    if [ -f "$SCRIPT_DIR/proof_format.py" ]; then
        printf '%s\n' "$SCRIPT_DIR/proof_format.py"
    elif [ -f "$SCRIPT_DIR/../lib/proof_format.py" ]; then
        printf '%s\n' "$SCRIPT_DIR/../lib/proof_format.py"
    else
        echo "cfn-proof-lock: proof_format.py not found next to $SCRIPT_DIR or in ../lib" >&2
        exit 3
    fi
}

cmd_install() {
    local bare="$1"
    require_python
    require_bare "$bare"

    local hooks_dir="$bare/hooks"
    if [ ! -d "$hooks_dir" ] || [ ! -w "$hooks_dir" ]; then
        echo "cfn-proof-lock: hooks directory unwritable: $hooks_dir" >&2
        exit 3
    fi

    local receive_src="$SCRIPT_DIR/cfn-proof-receive.py"
    local format_src
    format_src=$(find_proof_format)
    if [ ! -f "$receive_src" ]; then
        echo "cfn-proof-lock: missing $receive_src" >&2
        exit 3
    fi

    mkdir -p "$hooks_dir/cfn-proof" "$bare/cfn-proof"
    cp "$receive_src" "$hooks_dir/cfn-proof/cfn-proof-receive.py"
    cp "$format_src" "$hooks_dir/cfn-proof/proof_format.py"
    chmod +x "$hooks_dir/cfn-proof/cfn-proof-receive.py"

    local hook="$hooks_dir/pre-receive"
    local local_hook="$hooks_dir/pre-receive.local"
    if [ -e "$hook" ] && ! grep -qF "$MARKER" "$hook" 2>/dev/null; then
        if [ -e "$local_hook" ]; then
            echo "cfn-proof-lock: both unknown pre-receive and pre-receive.local exist; refusing to overwrite" >&2
            exit 3
        fi
        mv "$hook" "$local_hook"
    fi

    cat > "$hook" <<EOF
#!/usr/bin/env bash
$MARKER
set -euo pipefail
HOOK_DIR="\$(cd "\$(dirname "\$0")" && pwd)"
STDIN_BUF="\$(mktemp)"
trap 'rm -f "\$STDIN_BUF"' EXIT
cat > "\$STDIN_BUF"
if [ -x "\$HOOK_DIR/pre-receive.local" ]; then
    "\$HOOK_DIR/pre-receive.local" < "\$STDIN_BUF"
fi
rc=0
python3 -I "\$HOOK_DIR/cfn-proof/cfn-proof-receive.py" < "\$STDIN_BUF" || rc=\$?
exit "\$rc"
EOF
    chmod +x "$hook"

    if ! git -C "$bare" config --get cfn-proof.mode >/dev/null 2>&1; then
        git -C "$bare" config cfn-proof.mode warn
    fi
    if ! git -C "$bare" config --get-all cfn-proof.protected >/dev/null 2>&1; then
        git -C "$bare" config cfn-proof.protected refs/heads/main
    fi
    if ! git -C "$bare" config --get-all cfn-proof.allow-paths >/dev/null 2>&1; then
        git -C "$bare" config cfn-proof.allow-paths planning/fleet-main/roster.tsv
    fi
    if ! git -C "$bare" config --get cfn-proof.allow-paths-max-commits >/dev/null 2>&1; then
        git -C "$bare" config cfn-proof.allow-paths-max-commits 16
    fi
    git -C "$bare" config receive.denyNonFastForwards true

    local current_mode
    current_mode=$(git -C "$bare" config --get cfn-proof.mode)
    echo "installed mode=$current_mode"
}

cmd_uninstall() {
    local bare="$1"
    require_bare "$bare"
    local hooks_dir="$bare/hooks"
    if [ ! -d "$hooks_dir" ] || [ ! -w "$hooks_dir" ]; then
        echo "cfn-proof-lock: hooks directory unwritable: $hooks_dir" >&2
        exit 3
    fi
    local hook="$hooks_dir/pre-receive"
    local local_hook="$hooks_dir/pre-receive.local"
    if [ -f "$hook" ] && grep -qF "$MARKER" "$hook" 2>/dev/null; then
        rm -f "$hook"
        if [ -e "$local_hook" ]; then
            mv "$local_hook" "$hook"
        fi
    fi
    # Remove only the files install put there (no recursive delete on a server path).
    local d="$hooks_dir/cfn-proof"
    if [ -d "$d" ]; then
        rm -f "$d/cfn-proof-receive.py" "$d/proof_format.py"
        if [ -d "$d/__pycache__" ]; then
            rm -f "$d/__pycache__"/*.pyc
            rmdir "$d/__pycache__" 2>/dev/null || true
        fi
        rmdir "$d" 2>/dev/null || echo "cfn-proof-lock: left $d (holds files install did not create)" >&2
    fi
    echo "uninstalled"
}

cmd_status() {
    local bare="$1"
    require_bare "$bare"
    local hook="$bare/hooks/pre-receive"
    local installed=no
    if [ -f "$hook" ] && grep -qF "$MARKER" "$hook" 2>/dev/null; then
        installed=yes
    fi
    local chained=no
    [ -e "$bare/hooks/pre-receive.local" ] && chained=yes
    local mode
    mode=$(git -C "$bare" config --get cfn-proof.mode 2>/dev/null || echo "unset")
    local protected
    protected=$(git -C "$bare" config --get-all cfn-proof.protected 2>/dev/null | paste -sd, - || echo "unset")
    local allow_paths
    allow_paths=$(git -C "$bare" config --get-all cfn-proof.allow-paths 2>/dev/null | paste -sd, - || echo "none")

    echo "installed=$installed"
    echo "chained_hook=$chained"
    echo "mode=$mode"
    echo "protected=$protected"
    echo "allow_paths=$allow_paths"

    local bypass_file="$bare/cfn-proof/BYPASS"
    if [ -f "$bypass_file" ]; then
        python3 - "$bypass_file" <<'PY'
import json, sys, time
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
    until_ep = float(d.get("until_epoch", 0))
    state = "active" if time.time() < until_ep else "expired"
    print(f"bypass={state} until={d.get('until','?')} reason={d.get('reason','')}")
except Exception as exc:
    print(f"bypass=invalid ({exc})")
PY
    else
        echo "bypass=none"
    fi

    local log_file="$bare/cfn-proof/lock.log"
    if [ -f "$log_file" ]; then
        echo "--- recent lock.log ---"
        tail -n 10 "$log_file"
    else
        echo "lock.log=none"
    fi
}

cmd_mode() {
    local bare="$1"
    local new_mode="${2:-}"
    case "$new_mode" in
        warn|enforce|off) ;;
        *) echo "cfn-proof-lock: mode must be warn, enforce, or off" >&2; exit 2 ;;
    esac
    require_bare "$bare"
    git -C "$bare" config cfn-proof.mode "$new_mode"
    echo "mode=$new_mode"
}

cmd_check() {
    local bare="$1"
    local sha="${2:-}"
    [ -z "$sha" ] && usage
    require_python
    require_bare "$bare"
    local format_dir
    if [ -f "$bare/hooks/cfn-proof/proof_format.py" ]; then
        format_dir="$bare/hooks/cfn-proof"
    else
        format_dir="$(dirname "$(find_proof_format)")"
    fi
    python3 -I - "$format_dir" "$bare" "$sha" <<'PY'
import sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import proof_format as pf
bare, sha = sys.argv[2], sys.argv[3]
cfg = pf.read_git_config(bare)
cur = pf.git_run(bare, ["rev-parse", "--verify", "-q", cfg["notes_ref"]])
notes_commit = cur.stdout.strip() if cur.returncode == 0 else None
res = pf.verdict(bare, notes_commit, sha, cfg)
reasons = ", ".join(res["reasons"])
print(f"PROOF {res['result']} {res['sha']} reasons=[{reasons}]")
sys.exit(0 if res["result"] == "PASS" else 1)
PY
}

cmd_off() {
    local bare="$1"
    shift
    local hours="" reason=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --hours)
                [ $# -lt 2 ] && usage
                hours="$2"
                shift 2
                ;;
            --reason)
                [ $# -lt 2 ] && usage
                reason="$2"
                shift 2
                ;;
            *)
                usage
                ;;
        esac
    done
    if [ -z "$hours" ] || [ -z "$reason" ]; then
        echo "cfn-proof-lock: off requires --hours N and --reason \"...\"" >&2
        exit 2
    fi
    require_python
    require_bare "$bare"
    mkdir -p "$bare/cfn-proof"
    python3 - "$bare/cfn-proof/BYPASS" "$hours" "$reason" <<'PY'
from datetime import datetime, timezone
import json, math, sys, time

bypass_path, raw_hours, reason = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    hours = float(raw_hours)
except ValueError:
    print("cfn-proof-lock: --hours must be a number between 0 and 24", file=sys.stderr)
    sys.exit(2)
if not math.isfinite(hours) or hours <= 0 or hours > 24:
    print("cfn-proof-lock: --hours must be > 0 and <= 24", file=sys.stderr)
    sys.exit(2)
now = int(time.time())
until_ep = now + int(round(hours * 3600))
at_iso = datetime.fromtimestamp(now, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
until_iso = datetime.fromtimestamp(until_ep, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
payload = {"until": until_iso, "until_epoch": until_ep, "reason": reason, "at": at_iso}
with open(bypass_path, "w", encoding="utf-8") as fh:
    json.dump(payload, fh)
    fh.write("\n")
print(f"bypass active until {until_iso} reason={reason}")
PY
}

cmd_on() {
    local bare="$1"
    require_bare "$bare"
    rm -f "$bare/cfn-proof/BYPASS"
    echo "bypass cleared"
}

[ $# -lt 2 ] && usage
VERB="$1"
BARE="$2"
shift 2

case "$VERB" in
    install)
        [ $# -ne 0 ] && usage
        cmd_install "$BARE"
        ;;
    uninstall)
        [ $# -ne 0 ] && usage
        cmd_uninstall "$BARE"
        ;;
    status)
        [ $# -ne 0 ] && usage
        cmd_status "$BARE"
        ;;
    mode)
        [ $# -ne 1 ] && usage
        cmd_mode "$BARE" "$1"
        ;;
    check)
        [ $# -ne 1 ] && usage
        cmd_check "$BARE" "$1"
        ;;
    off)
        cmd_off "$BARE" "$@"
        ;;
    on)
        [ $# -ne 0 ] && usage
        cmd_on "$BARE"
        ;;
    *)
        usage
        ;;
esac
