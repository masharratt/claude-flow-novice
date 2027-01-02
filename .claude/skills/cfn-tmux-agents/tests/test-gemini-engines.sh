#!/usr/bin/env bash
# cfn-tmux-agents: Gemini engines via the Antigravity CLI (agy), 2026-12-07.
#
# gemini-neon / gemini-carbon run the official agy binary (~/.local/bin/agy)
# on the user's Google AI Ultra sign-in. Checks: both registry rows parse,
# the agy folder-trust text matches the spawn trust regex, "esc to cancel"
# (agy's busy footer) counts as working in tui_busy / tui_prompt_landed and is
# stripped by the fleet heartbeat filter, the dry-run prints the agy command
# behind the unset list, and a missing agy is refused (66) naming the binary.
# No real agy runs unless CFN_LIVE_AGY=1 (last section: one live lane on its
# own socket in a temp git dir, prompt "Reply with exactly: LANE-OK").
# Run: $HOME/.claude/skills/cfn-tmux-agents/tests/test-gemini-engines.sh

set -euo pipefail

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CFN="$(cd "$SKILL_DIR/../.." && pwd)"
# shellcheck source=../../../cfn-scripts/lib/safe-rm.sh
source "$CFN/cfn-scripts/lib/safe-rm.sh" || exit 1  # cfn_safe_rm_tmp
# shellcheck source=lib-sockets.sh
source "$SKILL_DIR/tests/lib-sockets.sh" || exit 1
tt_sock_init || exit 1
EXE="$SKILL_DIR/execute.sh"
SOCK="tagents-gemini-$$"
# The registry under test is THIS checkout's (a worktree must not read the
# live ~/.claude copy).
export TMUX_AGENTS_ENGINES_FILE="$CFN/cfn-config/engines.env"

TD=$(mktemp -d) || exit 1
PASS=0 FAIL=0 TOTAL=0
cleanup() {
  tmux -L "$SOCK" kill-server 2>/dev/null || true
  tmux -L "$SOCK-live" kill-server 2>/dev/null || true
  tt_sock_cleanup
  cfn_safe_rm_tmp "$TD"
}
trap cleanup EXIT
ok()  { TOTAL=$((TOTAL+1)); PASS=$((PASS+1)); echo "  PASS: $1"; }
bad() { TOTAL=$((TOTAL+1)); FAIL=$((FAIL+1)); echo "  FAIL: $1"; }

echo "== cfn-tmux-agents gemini engines =="

GEM_UNSET_MUST="GEMINI_API_KEY AGY_ADC_AUTH GOOGLE_GEMINI_BASE_URL GOOGLE_CLOUD_QUOTA_PROJECT AIRTABLE_API_KEY ATTIO_API_KEY DATABASE_URL SUPABASE_SERVICE_ROLE_KEY OPENAI_API_KEY ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN AWS_SECRET_ACCESS_KEY PGPASSWORD"

field() { bash -c '. "$1/lib/common.sh" >/dev/null 2>&1; . "$1/lib/engines.sh" >/dev/null 2>&1; _ta_engine_field "$2" "$3"' _ "$SKILL_DIR" "$1" "$2"; }

# 1. registry: both rows parse with the agreed fields
for eng in gemini-neon gemini-carbon; do
  tier=${eng#gemini-}
  b=$(field "$eng" 2 || true); a=$(field "$eng" 3 || true); s=$(field "$eng" 4 || true)
  u=$(field "$eng" 5 || true); k=$(field "$eng" 6 || true); r=$(field "$eng" 7 || true)
  [ "$b" = agy ] && ok "$eng bin agy" || bad "$eng bin: '$b'"
  [ "$a" = "--model gemini-4-$tier-high --dangerously-skip-permissions" ] && ok "$eng args" || bad "$eng args: '$a'"
  [ "$s" = "CFN_ROLE=worker" ] && ok "$eng set CFN_ROLE=worker" || bad "$eng set: '$s'"
  [ "$k" = Enter ] && ok "$eng trust_keys Enter" || bad "$eng trust_keys: '$k'"
  [ "$r" = "Antigravity CLI" ] && ok "$eng banner regex" || bad "$eng banner: '$r'"
  missing=""
  for v in $GEM_UNSET_MUST; do case ",$u," in *",$v,"*) ;; *) missing+=" $v" ;; esac; done
  [ -z "$missing" ] && ok "$eng unset list holds billing + data + provider keys" || bad "$eng unset missing=[$missing]"
done
printf '%s\n' "Antigravity CLI 1.5.25" | grep -Eq -- "$(field gemini-neon 7)" \
  && ok "banner regex matches the measured banner" || bad "banner regex misses 'Antigravity CLI 1.5.25'"

# 2. trust regex (bin kind agy) matches the measured first-run screen
TRE=$(bash -c '. "$1/lib/common.sh" >/dev/null 2>&1; _ta_trust_re agy' _ "$SKILL_DIR")
for line in "Do you trust the contents of this project?" "> Yes, I trust this folder"; do
  [ -n "$TRE" ] && printf '%s\n' "$line" | grep -Eq -- "$TRE" && ok "trust regex matches: $line" || bad "trust regex '$TRE' misses: $line"
done
CRE=$(bash -c '. "$1/lib/common.sh" >/dev/null 2>&1; _ta_trust_re claude' _ "$SKILL_DIR")
[ "$CRE" = "Do you trust the files in this folder|Yes, I trust this folder" ] && ok "claude trust regex unchanged" || bad "claude trust regex changed: '$CRE'"

# 3. busy detection: "esc to cancel" (agy) is working; idle footer and a
# Claude modal's "Esc to cancel" are not (behaviour for other engines kept)
. "$CFN/cfn-scripts/lib/tui-prompt.sh"
tui_busy $'Thinking\nauto · Gemini 4 Neon · low   esc to cancel' && ok "tui_busy: agy 'esc to cancel' footer is working" || bad "tui_busy misses agy busy footer"
! tui_busy $'> \n? for shortcuts      auto · Gemini 4 Neon · low' && ok "tui_busy: agy idle footer is not working" || bad "agy idle footer read as busy"
! tui_busy $'Pick one\n❯ 1. Yes\nEnter to confirm · Esc to cancel' && ok "tui_busy: Claude modal 'Esc to cancel' still not working" || bad "Claude modal now reads as busy"
tui_busy '✻ Thinking… (esc to interrupt)' && ok "tui_busy: claude 'esc to interrupt' still working" || bad "claude busy line lost"
# a fake pane: footer busy; the first prompt counts as landed via the working line
FP="$TD/fake-agy-pane.sh"
printf '#!/usr/bin/env bash\nprintf "Antigravity CLI 1.5.25\\n\\n  Working on it\\n\\n> \\n auto · Gemini 4 Neon · low   esc to cancel\\n"\nexec sleep 60\n' > "$FP"; chmod +x "$FP"
tmux -L "$SOCK" new-session -d -s busy -x 120 -y 20 "$FP"
sleep 0.6
SCR=$(_tui_screen "$SOCK" busy)
tui_busy "$SCR" && ok "fake agy pane reads busy" || bad "fake agy pane not busy: ${SCR:0:200}"
tui_prompt_landed "$SOCK" busy "some prompt never typed" && ok "tui_prompt_landed: agy busy footer counts as landed" || bad "agy busy footer not landed"
# heartbeat ticker strips the hint so a frozen pane whose footer toggles hashes equal
. "$SKILL_DIR/../cfn-fleet/lib/heartbeat-ticker.sh"
F1=$(printf 'answer text\n auto · Gemini 4 Neon · low   esc to cancel\n' | _fleet_tick_filter)
F2=$(printf 'answer text\n auto · Gemini 4 Neon · low\n' | _fleet_tick_filter)
[ "$F1" = "$F2" ] && ok "heartbeat filter strips 'esc to cancel'" || bad "heartbeat filter kept it: '$F1' vs '$F2'"

# 4. dry-run prints the agy command behind the unset list (agy on PATH)
mkdir -p "$TD/bin" "$TD/home/.claude"
printf '#!/bin/sh\necho fake agy\n' > "$TD/bin/agy"; chmod +x "$TD/bin/agy"
OUT=$(cd "$TD" && env HOME="$TD/home" PATH="$TD/bin:$PATH" "$EXE" spawn gdry --engine gemini-neon --cwd "$TD" --dry-run --socket "$SOCK" 2>&1) || true
case "$OUT" in *"$TD/bin/agy --model gemini-4-neon-high --dangerously-skip-permissions"*) ok "dry-run execs the resolved agy with the neon args" ;; *) bad "dry-run lacks agy command: ${OUT:0:400}" ;; esac
missing=""
for v in GEMINI_API_KEY AGY_ADC_AUTH GOOGLE_GEMINI_BASE_URL GOOGLE_CLOUD_QUOTA_PROJECT DATABASE_URL; do
  grep -Eq "unset [A-Z_ ]*\\b$v\\b" <<<"$OUT" || missing+=" $v"
done
[ -z "$missing" ] && ok "dry-run pane command unsets the gemini list" || bad "dry-run unset missing=[$missing]"
grep -q -- '--settings' <<<"$OUT" && bad "agy lane got claude --settings" || ok "agy lane carries no claude --settings"
OUT=$(cd "$TD" && env HOME="$TD/home" PATH="$TD/bin:$PATH" "$EXE" spawn gdry2 --engine gemini-carbon --cwd "$TD" --dry-run --socket "$SOCK" 2>&1) || true
case "$OUT" in *"agy --model gemini-4-carbon-high --dangerously-skip-permissions"*) ok "carbon dry-run args" ;; *) bad "carbon dry-run: ${OUT:0:300}" ;; esac

# 4b. a gemini lane gets a worker outbox like a claude lane (2027-01-02: MDTWII's
#     lane broker refused three lanes that had no TMUX_AGENTS_OUTBOX)
OUT=$(cd "$TD" && env HOME="$TD/home" PATH="$TD/bin:$PATH" TMUX_AGENTS_OUTBOX_ROOT="$TD/out" "$EXE" spawn gbox --engine gemini-neon --cwd "$TD" --dry-run --socket "$SOCK" 2>&1) || true
case "$OUT" in *"TMUX_AGENTS_OUTBOX=$TD/out/$SOCK/gbox"*) ok "dry-run names the lane's outbox" ;; *) bad "dry-run has no outbox: ${OUT:0:300}" ;; esac
case "$OUT" in *"claude worker"*) bad "dry-run calls an agy lane a claude worker" ;; *) ok "dry-run does not call it a claude worker" ;; esac
[ ! -e "$TD/out/$SOCK/gbox" ] && ok "dry-run makes no folder" || bad "dry-run made the outbox folder"
mkdir -p "$TD/livebin"
cat > "$TD/livebin/agy" <<'EOF'
#!/bin/sh
printf 'ok\n' > "$TMUX_AGENTS_OUTBOX/seen"
echo "Antigravity CLI 1.5.25"
exec sleep 60
EOF
chmod +x "$TD/livebin/agy"
LOUT=$(cd "$TD" && env HOME="$TD/home" PATH="$TD/livebin:$PATH" TMUX_AGENTS_OUTBOX_ROOT="$TD/out" "$EXE" spawn gboxl --engine gemini-neon --cwd "$TD" --socket "$SOCK" 2>&1) || true
for _ in $(seq 1 20); do [ -e "$TD/out/$SOCK/gboxl/seen" ] && break; sleep 0.25; done
[ -e "$TD/out/$SOCK/gboxl/seen" ] && ok "spawned lane writes into its outbox" || bad "spawned lane has no outbox: ${LOUT:0:400}"
[ "$(stat -c %a "$TD/out/$SOCK/gboxl" 2>/dev/null || stat -f %Lp "$TD/out/$SOCK/gboxl" 2>/dev/null)" = 700 ] && ok "outbox is mode 700" || bad "outbox is not mode 700"
case "$LOUT" in *"sandbox=none outbox=$TD/out/$SOCK/gboxl"*) ok "spawn note: no sandbox, outbox named" ;; *) bad "spawn note: ${LOUT:0:400}" ;; esac
tmux -L "$SOCK" kill-session -t gboxl 2>/dev/null || true

# 5. binary lookup: agy only in ~/.local/bin (not on PATH) is found there
NOAGY_PATH=$(printf '%s' "$PATH" | tr ':' '\n' | while IFS= read -r d; do [ -x "$d/agy" ] || printf '%s:' "$d"; done)
NOAGY_PATH=${NOAGY_PATH%:}
mkdir -p "$TD/home2/.local/bin"; cp "$TD/bin/agy" "$TD/home2/.local/bin/agy"
OUT=$(cd "$TD" && env HOME="$TD/home2" PATH="$NOAGY_PATH" "$EXE" spawn gloc --engine gemini-neon --cwd "$TD" --dry-run --socket "$SOCK" 2>&1) || true
case "$OUT" in *"$TD/home2/.local/bin/agy --model"*) ok "agy found in ~/.local/bin when PATH lacks it" ;; *) bad "~/.local/bin fallback: ${OUT:0:300}" ;; esac

# 6. missing agy: real spawn refused 66 before tmux, message names agy
RC=0; OUT=$(cd "$TD" && env HOME="$TD/home" PATH="$NOAGY_PATH" "$EXE" spawn gmiss --engine gemini-neon --cwd "$TD" --socket "$SOCK" 2>&1) || RC=$?
[ "$RC" = 66 ] && ok "missing agy exits 66" || bad "missing agy rc=$RC: ${OUT:0:300}"
case "$OUT" in *"'agy'"*"not found"*) ok "refusal names the agy binary" ;; *) bad "refusal text: ${OUT:0:300}" ;; esac
tmux -L "$SOCK" has-session -t gmiss 2>/dev/null && bad "missing agy still made a session" || ok "no session left for missing agy"

# 7. LIVE (CFN_LIVE_AGY=1): one real gemini-neon lane, own socket, temp git dir
if [ "${CFN_LIVE_AGY:-0}" = 1 ]; then
  LD="$TD/live-repo"; mkdir -p "$LD"; git -C "$LD" init -q
  LS="$SOCK-live"
  RC=0
  OUT=$(cd "$LD" && TMUX_AGENTS_BANNER_TIMEOUT=60 TMUX_AGENTS_TRUST_TIMEOUT=30 \
    "$EXE" spawn gemlive --engine gemini-neon --cwd "$LD" --socket "$LS" \
    --prompt "Reply with exactly: LANE-OK" 2>&1) || RC=$?
  [ "$RC" = 0 ] && ok "live: spawn gemini-neon rc 0" || bad "live: spawn rc=$RC: ${OUT:0:600}"
  got=0
  for _ in $(seq 1 90); do
    # the reply, not the echoed prompt: a LANE-OK line without "Reply with"
    if tmux -L "$LS" capture-pane -p -S -200 -t gemlive 2>/dev/null | grep -v 'Reply with' | grep -q 'LANE-OK'; then got=1; break; fi
    sleep 2
  done
  [ "$got" = 1 ] && ok "live: gemini-neon replied LANE-OK" \
    || bad "live: no LANE-OK; pane: $(tmux -L "$LS" capture-pane -p -t gemlive 2>/dev/null | tail -n 15)"
  "$EXE" kill gemlive --socket "$LS" >/dev/null 2>&1 || true
  tmux -L "$LS" has-session -t gemlive 2>/dev/null && bad "live: session survived kill" || ok "live: session killed"
else
  echo "  SKIP: live agy lane (set CFN_LIVE_AGY=1)"
fi

echo "gemini-engines: $PASS passed, $FAIL failed ($TOTAL total)"
[ "$FAIL" -eq 0 ]
