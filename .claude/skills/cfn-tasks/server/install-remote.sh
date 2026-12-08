#!/usr/bin/env bash
# install-remote.sh: deploy the landing proof receive lock to a remote server bare repo via ssh alias.
# Usage: install-remote.sh <ssh-alias> <bare-path>
# Exit codes: 0 ok, 2 usage, 3 missing local files or remote failure.
set -euo pipefail

usage() {
    echo "Usage: install-remote.sh <ssh-alias> <bare-path>" >&2
    exit 2
}

[ $# -ne 2 ] && usage
ALIAS="$1"
BARE_PATH="$2"
case "$ALIAS" in
    ""|-*) usage ;;
esac
case "$BARE_PATH" in
    ""|-*) usage ;;
esac

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
FORMAT_SRC="$SCRIPT_DIR/../lib/proof_format.py"
RECEIVE_SRC="$SCRIPT_DIR/cfn-proof-receive.py"
LOCK_SRC="$SCRIPT_DIR/cfn-proof-lock.sh"

for f in "$FORMAT_SRC" "$RECEIVE_SRC" "$LOCK_SRC"; do
    if [ ! -f "$f" ]; then
        echo "install-remote: missing required file: $f" >&2
        exit 3
    fi
done

# shellcheck source=/dev/null
source "$SCRIPT_DIR/../../../cfn-scripts/lib/safe-rm.sh"
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/cfn-proof-stage-XXXXXX")" || exit 3
trap 'cfn_safe_rm_tmp "$STAGE"' EXIT

cp "$RECEIVE_SRC" "$LOCK_SRC" "$FORMAT_SRC" "$STAGE/"
chmod +x "$STAGE/cfn-proof-receive.py" "$STAGE/cfn-proof-lock.sh"

tar -cf - -C "$STAGE" . | ssh -- "$ALIAS" 'mkdir -p ~/.cfn-proof-lock && tar -xf - -C ~/.cfn-proof-lock'
# ssh joins its arguments into one string for the remote shell, so the path is
# quoted here; a "$1" positional would arrive empty (bug 2026-12-08, test R13).
ssh -- "$ALIAS" "bash ~/.cfn-proof-lock/cfn-proof-lock.sh install $(printf '%q' "$BARE_PATH")"
