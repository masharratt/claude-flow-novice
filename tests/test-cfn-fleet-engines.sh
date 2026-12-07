#!/usr/bin/env bash
# tests/test-cfn-fleet-engines.sh
# cfn-fleet engine registry + roster engine column
# (planning/HANDOFF_cfn-fleet-engines.md). Covers the no-spawn half of the
# handoff cases:
#   1  add --engine stores col 11, status renders it, old-header rosters read
#      claude-sub and migrate-on-first-write (header upgrade under the roster
#      lock, rows padded, no data loss)
#   2 (partial) registry fields parse per engine: bin/args/set/unset/
#      trust_keys/banner_regex for claude-sub, glm, codex
#   4 (partial) fleet_engine_resolve_set dies 66 naming FLEET_ZAI_TOKEN when
#      the source var is unset or empty; roster untouched
#   9 (partial) engines.env stores the $FLEET_ZAI_TOKEN reference, never a
#      resolved value, in template and run-dir copy alike
#  10  after add/resolve/status operations, grep -r of a planted token value
#      in the run dir finds nothing
# spawn-side assertions (stub tmux, PLAN lines) belong to the spawn agent and
# tests/test-cfn-fleet-spawn-watch.sh. No real engines, no tmux, no network.
# Style: ok/no counters + trap cleanup EXIT per tests/test-brief-size-guard.sh;
# helpers from tests/test-utils.sh per tests/CORE_TEST_STANDARDS.md.
set -uo pipefail
# The mailbox path (stage 5) has its own suite (test-cfn-fleet-mailbox.sh, fake
# redis-cli). Off here, so these file-based cases never reach a real mailbox config.
export FLEET_MAILBOX=off

PROJECT_ROOT=$(git rev-parse --show-toplevel)
source "$PROJECT_ROOT/tests/test-utils.sh"
# test-utils re-enables `set -e`; drop it so one failed check reports through
# the ok/no counters instead of aborting the suite at the first failure.
set +e

# glm-open approvals (allow-list fence) go to a test store, never the real ~/.config
CFN_GLM_OPEN_APPROVALS=$(mktemp -d); export CFN_GLM_OPEN_APPROVALS
# Sanitize: the suite must not inherit a caller's run dir or credentials.
unset FLEET_RUN_DIR FLEET_ZAI_TOKEN FLEET_DEFAULT_ENGINE 2>/dev/null || true

SKILL="$PROJECT_ROOT/.claude/skills/cfn-fleet"
FLEET="$SKILL/cli/fleet"
# Engine helpers are exercised in-process (they are pure functions over the
# registry + roster files); fleet_die inside a $() subshell cannot kill the
# suite, so exit codes stay observable.
source "$SKILL/lib/common.sh"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/fleet-engines-test-XXXXXX")
P="$TMP/proj"   # fake target project the fleet commands run against

PASS=0
FAIL=0
ok(){ echo "PASS: $1"; PASS=$((PASS+1)); }
no(){ echo "FAIL: $1"; FAIL=$((FAIL+1)); }
cleanup(){ rm -rf "$TMP" "$CFN_GLM_OPEN_APPROVALS"; }
trap cleanup EXIT

FIXNUM=0
fixture(){
  # fresh project per call: run-dir discovery picks the NEWEST planning/fleet-*
  # per level, so a reused project dir would leak rows across test scenarios
  FIXNUM=$((FIXNUM+1))
  P="$TMP/proj-$FIXNUM"
  mkdir -p "$P/planning"
}

# Run fleet with cwd=$1. Captures: OUT (stdout), ERR (stderr), RC.
run_fleet(){
  local dir="$1"; shift
  OUT=$(cd "$dir" && "$FLEET" "$@" 2>"$TMP/stderr.txt")
  RC=$?
  ERR=$(cat "$TMP/stderr.txt")
}

# Call an in-process fleet helper. Captures OUT/ERR/RC like run_fleet.
call_fn(){
  local fn="$1"; shift
  OUT=$("$fn" "$@" 2>"$TMP/stderr.txt")
  RC=$?
  ERR=$(cat "$TMP/stderr.txt")
}

# tsv_field <roster.tsv> <ws_id> <1-based field index> -> value
tsv_field(){
  awk -F'\t' -v ws="$2" -v i="$3" '$1==ws{print $i; exit}' "$1"
}

# tsv_nf <roster.tsv> <ws_id> -> tab-field count of that row
tsv_nf(){
  awk -F'\t' -v ws="$2" '$1==ws{print NF; exit}' "$1"
}

# use_demo <proj-dir>: init run dir 'demo' and pin FLEET_RUN_DIR at it so the
# in-process helper calls below resolve to the same run dir as the CLI calls.
use_demo(){
  run_fleet "$1" init demo
  [ "$RC" -eq 0 ] || { no "fixture init failed rc=$RC err=$ERR"; return 1; }
  FLEET_RUN_DIR="$1/planning/fleet-demo"
  return 0
}

# Pre-engine (10-column) roster, as older run dirs have on disk.
write_old_roster(){
  local rd="$1"
  printf 'ws_id\tname\ttask\tstatus\tclaims\tlanded_sha\tmigration_num\tscratch_db\theartbeat\tnotes\n' > "$rd/roster.tsv"
  printf 'WS01\talpha\tlegacy task\tpending\t\t\t\t\t0\told note\n' >> "$rd/roster.tsv"
}

# ---------------------------------------------------------------------------
# Handoff case 2 (registry fields parse per engine)
test_registry_seed_and_fields(){
  log_step "GIVEN shipped template (no run-dir copy), WHEN reading fields"
  fixture
  use_demo "$P" || return 0

  call_fn fleet_engine_list
  [ "$RC" -eq 0 ] && ok "fleet_engine_list exits 0" || no "list rc=$RC err=$ERR"
  [ "$OUT" = "$(printf 'claude-sub\nglm\nglm-open\ncodex\ncodex-render\nclaude-haiku\ngemini-neon\ngemini-carbon')" ] \
    && ok "registry seeds exactly claude-sub/glm/glm-open/codex/codex-render/claude-haiku/gemini-neon/gemini-carbon" || no "list: '$OUT'"
  # claude-haiku (MDTWII request, 2026-10-13): mechanical lanes on Haiku, same
  # subscription scrub and banner as claude-sub, only the model differs.
  local f
  for f in bin set unset trust_keys banner_regex; do
    [ "$(fleet_engine_get $f claude-haiku 2>/dev/null)" = "$(fleet_engine_get $f claude-sub 2>/dev/null)" ] \
      && ok "claude-haiku $f matches claude-sub" || no "claude-haiku $f differs from claude-sub"
  done
  [ "$(fleet_engine_get args claude-haiku 2>/dev/null)" = "--model haiku --permission-mode bypassPermissions" ] \
    && ok "claude-haiku args select haiku" || no "claude-haiku args: '$(fleet_engine_get args claude-haiku 2>/dev/null)'"

  local bin args set unset trust banner
  # handoff "Design to implement" 1, verbatim names/flags; $VAR refs stored
  # unresolved (no values on disk)
  bin=$(fleet_engine_get bin claude-sub 2>/dev/null) \
    && [ "$bin" = "claude" ] && ok "claude-sub bin" || no "claude-sub bin: '$bin'"
  args=$(fleet_engine_get args claude-sub 2>/dev/null) \
    && [ "$args" = "--model sonnet --permission-mode bypassPermissions" ] \
    && ok "claude-sub args" || no "claude-sub args: '$args'"
  unset=$(fleet_engine_get unset claude-sub 2>/dev/null) \
    && [ "$unset" = "ANTHROPIC_AUTH_TOKEN,ANTHROPIC_API_KEY,ANTHROPIC_BASE_URL,ANTHROPIC_DEFAULT_SONNET_MODEL,ANTHROPIC_DEFAULT_OPUS_MODEL,ANTHROPIC_DEFAULT_HAIKU_MODEL,ANTHROPIC_DEFAULT_FABLE_MODEL" ] \
    && ok "claude-sub unset list (full 7-var relay scrub)" || no "claude-sub unset: '$unset'"
  trust=$(fleet_engine_get trust_keys claude-sub 2>/dev/null) \
    && [ "$trust" = "Down,Enter" ] && ok "claude-sub trust_keys Down,Enter" \
    || no "claude-sub trust: '$trust'"
  banner=$(fleet_engine_get banner_regex claude-sub 2>/dev/null) \
    && [ "$banner" = "Claude Team|Claude Pro|Claude Max" ] \
    && ok "claude-sub banner_regex (unspaced | survives the split)" || no "claude-sub banner: '$banner'"
  set=$(fleet_engine_get set claude-sub 2>/dev/null) \
    && [ "$set" = "CFN_ROLE=worker" ] && ok "claude-sub set marks the lane a worker (main-chat layer skipped)" || no "claude-sub set: '$set'"

  bin=$(fleet_engine_get bin glm 2>/dev/null) \
    && [ "$bin" = '$HOME/.claude/cfn-scripts/zai-fence.sh' ] \
    && ok "glm bin is the zai-fence wrapper (z.ai workers sandboxed to their repo, 2026-10-10)" \
    || no "glm bin: '$bin'"
  args=$(fleet_engine_get args glm 2>/dev/null) \
    && [ "$args" = "claude --model glm-5.3-flash --permission-mode bypassPermissions --strict-mcp-config" ] \
    && ok "glm args (--strict-mcp-config: no connected services in glm lanes, 2026-12-04)" || no "glm args: '$args'"
  args=$(fleet_engine_get args glm-open 2>/dev/null) \
    && [ "$args" = "claude --model glm-5.3-flash --permission-mode bypassPermissions --strict-mcp-config" ] \
    && ok "glm-open args (--strict-mcp-config)" || no "glm-open args: '$args'"
  set=$(fleet_engine_get set glm 2>/dev/null) \
    && [ "$set" = "ANTHROPIC_BASE_URL=https://api.z.ai/api/anthropic,ANTHROPIC_AUTH_TOKEN=\$FLEET_ZAI_TOKEN,CLAUDE_CODE_DISABLE_UNKNOWN_MODEL_WINDOW_ENFORCEMENT=1,CFN_ROLE=worker" ] \
    && ok "glm set list keeps \$FLEET_ZAI_TOKEN reference + z.ai endpoint" \
    || no "glm set: '$set'"
  unset=$(fleet_engine_get unset glm 2>/dev/null) \
    && [ "$unset" = "ANTHROPIC_API_KEY,ANTHROPIC_DEFAULT_SONNET_MODEL,ANTHROPIC_DEFAULT_OPUS_MODEL,ANTHROPIC_DEFAULT_HAIKU_MODEL,ANTHROPIC_DEFAULT_FABLE_MODEL,AIRTABLE_API_KEY,AIRTABLE_TOKEN,ATTIO_API_KEY,DATABASE_URL,POSTGRES_URL,SUPABASE_URL,SUPABASE_ANON_KEY,SUPABASE_SERVICE_ROLE_KEY,OPENAI_API_KEY,AWS_ACCESS_KEY_ID,AWS_SECRET_ACCESS_KEY,AWS_SESSION_TOKEN,PGPASSWORD,ZAI_FENCE_OPEN_DIRS" ] \
    && ok "glm unset list (relay vars + data-system creds: gg-projects no-data-access rule)" \
    || no "glm unset: '$unset'"
  # Policy regression (2026-09-09): glm panes must never carry live
  # Airtable/Attio/DB credentials, even if the master shell exports them.
  [ -n "${unset#*AIRTABLE_API_KEY}" ] && [ -n "${unset#*ATTIO_API_KEY}" ] \
    && [ -n "${unset#*DATABASE_URL}" ] \
    && ok "glm unset includes AIRTABLE_API_KEY, ATTIO_API_KEY, DATABASE_URL" \
    || no "glm unset missing data-system creds: '$unset'"
  trust=$(fleet_engine_get trust_keys glm 2>/dev/null) \
    && [ "$trust" = "Down,Enter" ] && ok "glm trust_keys Down,Enter" \
    || no "glm trust: '$trust'"
  banner=$(fleet_engine_get banner_regex glm 2>/dev/null) \
    && [ "$banner" = "glm-" ] && ok "glm banner_regex" || no "glm banner: '$banner'"

  bin=$(fleet_engine_get bin codex 2>/dev/null) \
    && [ "$bin" = "codex" ] && ok "codex bin" || no "codex bin: '$bin'"
  args=$(fleet_engine_get args codex 2>/dev/null) \
    && [ "$args" = "--sandbox workspace-write --ask-for-approval never" ] \
    && ok "codex args" || no "codex args: '$args'"
  unset=$(fleet_engine_get unset codex 2>/dev/null) \
    && [ "$unset" = "OPENAI_API_KEY" ] && ok "codex unset OPENAI_API_KEY" \
    || no "codex unset: '$unset'"
  trust=$(fleet_engine_get trust_keys codex 2>/dev/null) \
    && [ "$trust" = "Enter" ] && ok "codex trust_keys Enter" \
    || no "codex trust: '$trust'"
  banner=$(fleet_engine_get banner_regex codex 2>/dev/null) \
    && [ "$banner" = "provider: openai|OpenAI Codex|Ask Codex" ] \
    && ok "codex banner_regex (Ask Codex added: codex-cli 0.153+ TUI, live-smoked 2026-09-10)" \
    || no "codex banner: '$banner'"

  log_step "WHEN unknown field or engine, THEN exit 65"
  call_fn fleet_engine_get model glm
  [ "$RC" -eq 65 ] && ok "unknown field -> 65" || no "unknown field rc=$RC"
  call_fn fleet_engine_get bin gpt5
  [ "$RC" -eq 65 ] && ok "unknown engine -> 65" || no "unknown engine rc=$RC"
}

# ---------------------------------------------------------------------------
test_registry_malformed_line_refused(){
  log_step "GIVEN a run-dir registry line without 7 fields, THEN 65 (loud, not silent)"
  fixture
  use_demo "$P" || return 0
  call_fn fleet_engines_install
  printf '\nbroken | only-three\n' >> "$FLEET_RUN_DIR/engines.env"
  call_fn fleet_engine_list
  [ "$RC" -eq 65 ] && ok "malformed engine line -> 65" || no "malformed line rc=$RC out='$OUT'"
}

# ---------------------------------------------------------------------------
# Handoff cases 2/4/9 (resolve semantics)
test_resolve_set(){
  log_step "GIVEN FLEET_ZAI_TOKEN set, WHEN resolving glm set list"
  fixture
  use_demo "$P" || return 0
  FLEET_ZAI_TOKEN="zai-test-tok-123"

  call_fn fleet_engine_resolve_set glm
  [ "$RC" -eq 0 ] && ok "glm resolve exits 0" || no "glm resolve rc=$RC err=$ERR"
  [ "$OUT" = "$(printf 'ANTHROPIC_BASE_URL=https://api.z.ai/api/anthropic\nANTHROPIC_AUTH_TOKEN=zai-test-tok-123\nCLAUDE_CODE_DISABLE_UNKNOWN_MODEL_WINDOW_ENFORCEMENT=1\nCFN_ROLE=worker')" ] \
    && ok "glm resolve: literal endpoint + resolved token + flag, registry order" \
    || no "glm resolve out: '$OUT'"

  call_fn fleet_engine_resolve_set claude-sub
  [ "$RC" -eq 0 ] && [ "$OUT" = "CFN_ROLE=worker" ] && ok "claude-sub resolve: worker marker only" \
    || no "claude-sub resolve rc=$RC out='$OUT'"
  call_fn fleet_engine_resolve_set codex
  [ "$RC" -eq 0 ] && [ -z "$OUT" ] && ok "codex resolve: empty set -> no output" \
    || no "codex resolve rc=$RC out='$OUT'"

  log_step "GIVEN FLEET_ZAI_TOKEN unset/empty, WHEN resolving glm, THEN 66 naming the var (case 4)"
  zai_stub_on   # no keychain entry, empty HOME: the lookup finds nothing
  unset FLEET_ZAI_TOKEN
  local rbefore
  rbefore=$(cat "$FLEET_RUN_DIR/roster.tsv")
  call_fn fleet_engine_resolve_set glm
  [ "$RC" -eq 66 ] && ok "unset source var -> exit 66" || no "unset resolve rc=$RC"
  printf '%s' "$ERR" | grep -q 'FLEET_ZAI_TOKEN' \
    && ok "stderr names FLEET_ZAI_TOKEN" || no "stderr: '$ERR'"
  [ "$(cat "$FLEET_RUN_DIR/roster.tsv")" = "$rbefore" ] \
    && ok "failed resolve leaves roster untouched" || no "roster changed"

  FLEET_ZAI_TOKEN=""
  call_fn fleet_engine_resolve_set glm
  [ "$RC" -eq 66 ] && ok "empty source var -> exit 66" || no "empty resolve rc=$RC"
  printf '%s' "$ERR" | grep -q 'FLEET_ZAI_TOKEN' \
    && ok "empty-var stderr names FLEET_ZAI_TOKEN" || no "stderr: '$ERR'"
  unset FLEET_ZAI_TOKEN
  zai_stub_off
}

# ---------------------------------------------------------------------------
# z.ai token home: FLEET_ZAI_TOKEN unset -> macOS keychain service
# cfn-fleet-zai -> ~/.config/cfn-fleet/zai.token (mode 600 only). Values under
# 20 chars are refused; the value never reaches stdout of an error or stderr.
# A stub `security` on PATH stands in for the keychain; HOME is a temp dir.
ZAI_SAVED_PATH=""; ZAI_SAVED_HOME=""
zai_stub_on(){
  ZAI_SAVED_PATH="$PATH"; ZAI_SAVED_HOME="$HOME"
  mkdir -p "$TMP/zbin" "$TMP/zhome"
  cat > "$TMP/zbin/security" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$ZAI_STUB_LOG"
if [ -n "${ZAI_STUB_VALUE:-}" ]; then printf '%s\n' "$ZAI_STUB_VALUE"; exit 0; fi
echo "security: SecKeychainSearchCopyNext: The specified item could not be found in the keychain." >&2
exit 44
STUB
  chmod +x "$TMP/zbin/security"
  export ZAI_STUB_LOG="$TMP/zbin/calls.log"; : > "$ZAI_STUB_LOG"
  unset ZAI_STUB_VALUE
  rm -rf "$TMP/zhome"; mkdir -p "$TMP/zhome"
  PATH="$TMP/zbin:$PATH"; HOME="$TMP/zhome"
}
zai_stub_off(){ PATH="$ZAI_SAVED_PATH"; HOME="$ZAI_SAVED_HOME"; unset ZAI_STUB_VALUE; }

test_zai_token_lookup(){
  log_step "GIVEN FLEET_ZAI_TOKEN unset, WHEN the token sits in the keychain or the token file"
  fixture
  use_demo "$P" || return 0
  zai_stub_on
  unset FLEET_ZAI_TOKEN
  local good="zai-keychain-token-0123456789abcdef" filetok="zai-file-token-0123456789abcdef"
  local tokline='ANTHROPIC_AUTH_TOKEN='

  export ZAI_STUB_VALUE="$good"
  call_fn fleet_engine_resolve_set glm
  [ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -qxF "$tokline$good" \
    && ok "keychain token resolves the glm set list" || no "keychain resolve rc=$RC err=$ERR"
  grep -q -- '-s cfn-fleet-zai' "$ZAI_STUB_LOG" && grep -q -- '-w' "$ZAI_STUB_LOG" \
    && ok "keychain asked for service cfn-fleet-zai with -w" || no "security args: $(cat "$ZAI_STUB_LOG")"
  unset ZAI_STUB_VALUE

  mkdir -p "$HOME/.config/cfn-fleet"
  printf '%s\n' "$filetok" > "$HOME/.config/cfn-fleet/zai.token"
  chmod 600 "$HOME/.config/cfn-fleet/zai.token"
  call_fn fleet_engine_resolve_set glm
  [ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -qxF "$tokline$filetok" \
    && ok "mode-600 token file resolves when the keychain has nothing" || no "file resolve rc=$RC err=$ERR"

  chmod 644 "$HOME/.config/cfn-fleet/zai.token"
  call_fn fleet_engine_resolve_set glm
  [ "$RC" -eq 66 ] && ok "mode-644 token file refused (66)" || no "644 file rc=$RC out=$OUT"
  printf '%s' "$ERR" | grep -q '600' && ok "refusal names mode 600" || no "644 stderr: '$ERR'"
  printf '%s%s' "$OUT" "$ERR" | grep -qF "$filetok" && no "644 refusal printed the token" \
    || ok "644 refusal never prints the token"

  printf 'short-tok\n' > "$HOME/.config/cfn-fleet/zai.token"; chmod 600 "$HOME/.config/cfn-fleet/zai.token"
  call_fn fleet_engine_resolve_set glm
  [ "$RC" -eq 66 ] && printf '%s' "$ERR" | grep -q '20' \
    && ok "token file under 20 chars refused naming the minimum" || no "short file rc=$RC err=$ERR"
  printf '%s%s' "$OUT" "$ERR" | grep -qF "short-tok" && no "short-file refusal printed the value" \
    || ok "short-file refusal never prints the value"
  rm -f "$HOME/.config/cfn-fleet/zai.token"

  export ZAI_STUB_VALUE="tiny-key"
  call_fn fleet_engine_resolve_set glm
  [ "$RC" -eq 66 ] && ! printf '%s%s' "$OUT" "$ERR" | grep -qF "tiny-key" \
    && ok "keychain value under 20 chars refused without printing it" || no "short keychain rc=$RC err=$ERR"
  unset ZAI_STUB_VALUE

  call_fn fleet_engine_resolve_set glm
  [ "$RC" -eq 66 ] && printf '%s' "$ERR" | grep -q 'FLEET_ZAI_TOKEN' \
    && printf '%s' "$ERR" | grep -q 'cfn-fleet-zai' \
    && ok "nothing anywhere: 66 names FLEET_ZAI_TOKEN and the keychain service" || no "none rc=$RC err=$ERR"

  : > "$ZAI_STUB_LOG"
  export ZAI_STUB_VALUE="$good"
  FLEET_ZAI_TOKEN="zai-env-token-0123456789"
  call_fn fleet_engine_resolve_set glm
  [ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -qxF "${tokline}zai-env-token-0123456789" \
    && [ ! -s "$ZAI_STUB_LOG" ] && ok "env FLEET_ZAI_TOKEN wins; keychain not consulted" \
    || no "env precedence rc=$RC log=$(cat "$ZAI_STUB_LOG")"
  unset FLEET_ZAI_TOKEN
  zai_stub_off
}

# ---------------------------------------------------------------------------
# Handoff case 1 (add --engine stores, status renders)
test_add_engine_flag(){
  log_step "GIVEN initialized run dir, WHEN add --engine glm"
  fixture
  use_demo "$P" || return 0
  local R="$FLEET_RUN_DIR/roster.tsv"

  run_fleet "$P" add WS01 "glm task" --engine glm
  [ "$RC" -eq 0 ] && ok "add --engine glm accepted" || no "add rc=$RC err=$ERR"
  [ "$(tsv_field "$R" WS01 11)" = "glm" ] && ok "engine stored in col 11" \
    || no "engine col: '$(tsv_field "$R" WS01 11)'"
  [ "$(tsv_nf "$R" WS01)" = "13" ] && ok "row has 13 tab fields (engine col 11, host col 12, lane_sha col 13)" \
    || no "WS01 NF=$(tsv_nf "$R" WS01)"
  [ "$(head -n1 "$R" | awk -F'\t' '{print $11}')" = "engine" ] \
    && ok "header col 11 is 'engine'" || no "header: '$(head -n1 "$R")'"

  log_step "WHEN add without --engine, THEN default engine written"
  run_fleet "$P" add WS02 "default task"
  [ "$(tsv_field "$R" WS02 11)" = "claude-sub" ] \
    && ok "default engine is claude-sub" || no "WS02 engine: '$(tsv_field "$R" WS02 11)'"

  log_step "GIVEN FLEET_DEFAULT_ENGINE=glm in fleet.env, WHEN add without flag"
  printf 'FLEET_DEFAULT_ENGINE=glm\n' >> "$FLEET_RUN_DIR/fleet.env"
  run_fleet "$P" add WS03 "override task"
  [ "$(tsv_field "$R" WS03 11)" = "glm" ] \
    && ok "FLEET_DEFAULT_ENGINE overrides add default" \
    || no "WS03 engine: '$(tsv_field "$R" WS03 11)'"

  log_step "WHEN --engine unknown, THEN 65"
  run_fleet "$P" add WS04 "nope" --engine gpt5
  [ "$RC" -eq 65 ] && ok "unknown --engine refused with 65" || no "rc=$RC"
  printf '%s' "$ERR" | grep -q 'gpt5' && ok "refusal names the engine" || no "stderr: '$ERR'"
  grep -q '^WS04' "$R" && no "refused add wrote a row" || ok "refused add writes nothing"

  run_fleet "$P" add WS05 "eq form" --engine=codex
  [ "$RC" -eq 0 ] && [ "$(tsv_field "$R" WS05 11)" = "codex" ] \
    && ok "--engine= form accepted" || no "eq form rc=$RC err=$ERR"

  log_step "WHEN status, THEN engine rendered compact on the right (case 1)"
  run_fleet "$P" status
  [ "$RC" -eq 0 ] && ok "status exits 0" || no "status rc=$RC err=$ERR"
  printf '%s\n' "$OUT" | grep -q 'engine' && ok "table header shows engine" \
    || no "no engine header: $OUT"
  local line
  line=$(printf '%s\n' "$OUT" | awk '$1=="WS01"')
  printf '%s\n' "$line" | grep -q 'glm' && ok "WS01 row renders glm" || no "row: '$line'"

  run_fleet "$P" status --tsv
  [ "$(printf '%s\n' "$OUT" | awk -F'\t' 'NR==1{print NF":"$NF}')" = "13:lane_sha" ] \
    && ok "tsv header 13 fields, lane_sha last" || no "tsv header: $(printf '%s\n' "$OUT" | head -n1)"
  [ "$(printf '%s\n' "$OUT" | awk -F'\t' '$1=="WS05"{print NF}')" = "13" ] \
    && ok "tsv rows carry 12 fields" || no "tsv WS05 NF"
}

# ---------------------------------------------------------------------------
# Handoff case 1 (old rosters read claude-sub) + migrate-on-first-write policy
test_old_roster_back_compat(){
  log_step "GIVEN a pre-engine 10-column roster, WHEN reading engine"
  fixture
  use_demo "$P" || return 0
  local R="$FLEET_RUN_DIR/roster.tsv"
  write_old_roster "$FLEET_RUN_DIR"

  call_fn roster_get WS01 engine
  [ "$RC" -eq 0 ] && [ -z "$OUT" ] \
    && ok "roster_get engine on old roster reads empty (no 65)" \
    || no "roster_get engine rc=$RC out='$OUT' err='$ERR'"

  call_fn fleet_ws_engine WS01
  [ "$RC" -eq 0 ] && [ "$OUT" = "claude-sub" ] \
    && ok "fleet_ws_engine on old roster -> claude-sub (back-compat)" \
    || no "fleet_ws_engine rc=$RC out='$OUT' err='$ERR'"

  log_step "WHEN first write lands (roster_set), THEN header migrates, rows pad, data survives"
  call_fn roster_set WS01 status started
  [ "$RC" -eq 0 ] && ok "roster_set on old roster exits 0" || no "roster_set rc=$RC err=$ERR"
  [ "$(head -n1 "$R" | awk -F'\t' '{print NF":"$(NF-1)":"$NF}')" = "13:host:lane_sha" ] \
    && ok "header migrated to 13 cols, host then lane_sha last" || no "migrated header: '$(head -n1 "$R")'"
  [ "$(tsv_nf "$R" WS01)" = "13" ] && ok "row padded to 13 fields" \
    || no "WS01 NF=$(tsv_nf "$R" WS01)"
  [ "$(tsv_field "$R" WS01 4)" = "started" ] && ok "target cell written" \
    || no "status: '$(tsv_field "$R" WS01 4)'"
  [ "$(tsv_field "$R" WS01 10)" = "old note" ] && ok "notes survive migration" \
    || no "notes: '$(tsv_field "$R" WS01 10)'"
  [ -z "$(tsv_field "$R" WS01 11)" ] && ok "migrated engine cell stays empty" \
    || no "engine: '$(tsv_field "$R" WS01 11)'"
  call_fn fleet_ws_engine WS01
  [ "$OUT" = "claude-sub" ] && ok "fleet_ws_engine still claude-sub after migration" \
    || no "fleet_ws_engine: '$OUT'"

  log_step "WHEN engine is set on the migrated roster, THEN fleet_ws_engine follows"
  call_fn roster_set WS01 engine glm
  [ "$RC" -eq 0 ] && ok "roster_set engine works post-migration" || no "rc=$RC err=$ERR"
  [ "$(tsv_field "$R" WS01 11)" = "glm" ] && ok "engine cell written" \
    || no "engine: '$(tsv_field "$R" WS01 11)'"
  call_fn fleet_ws_engine WS01
  [ "$OUT" = "glm" ] && ok "fleet_ws_engine returns glm" || no "fleet_ws_engine: '$OUT'"
}

# ---------------------------------------------------------------------------
test_add_migrates_old_roster(){
  log_step "GIVEN old 10-column roster, WHEN add --engine, THEN migrate-on-first-write via add"
  fixture
  use_demo "$P" || return 0
  local R="$FLEET_RUN_DIR/roster.tsv"
  write_old_roster "$FLEET_RUN_DIR"

  run_fleet "$P" add WS02 "new work" --engine codex
  [ "$RC" -eq 0 ] && ok "add on old-header roster accepted" || no "add rc=$RC err=$ERR"
  [ "$(head -n1 "$R" | awk -F'\t' '{print NF":"$NF}')" = "13:lane_sha" ] \
    && ok "add migrated the header" || no "header: '$(head -n1 "$R")'"
  [ "$(tsv_nf "$R" WS02)" = "13" ] && ok "new row has 13 fields" \
    || no "WS02 NF=$(tsv_nf "$R" WS02)"
  [ "$(tsv_field "$R" WS02 11)" = "codex" ] && ok "new row engine=codex" \
    || no "WS02 engine: '$(tsv_field "$R" WS02 11)'"
  [ "$(tsv_nf "$R" WS01)" = "13" ] && ok "old row padded to 13" \
    || no "WS01 NF=$(tsv_nf "$R" WS01)"
  [ "$(tsv_field "$R" WS01 10)" = "old note" ] && ok "old row notes intact" \
    || no "WS01 notes: '$(tsv_field "$R" WS01 10)'"
}

# ---------------------------------------------------------------------------
test_empty_engine_cell_falls_back(){
  log_step "GIVEN current-header roster with an empty engine cell, THEN back-compat default"
  fixture
  use_demo "$P" || return 0
  # a row written by a hypothetical writer that skipped the engine default
  printf 'WS09\tghost\ttask\tpending\t\t\t\t\t0\t\t\n' >> "$FLEET_RUN_DIR/roster.tsv"
  call_fn fleet_ws_engine WS09
  [ "$RC" -eq 0 ] && [ "$OUT" = "claude-sub" ] \
    && ok "empty engine cell -> claude-sub" || no "rc=$RC out='$OUT' err='$ERR'"
}

# ---------------------------------------------------------------------------
test_default_engine_fn(){
  log_step "GIVEN fleet.env without/with FLEET_DEFAULT_ENGINE"
  fixture
  use_demo "$P" || return 0
  call_fn fleet_engine_default
  [ "$RC" -eq 0 ] && [ "$OUT" = "claude-sub" ] \
    && ok "default without fleet.env key is claude-sub" || no "rc=$RC out='$OUT'"
  printf 'FLEET_DEFAULT_ENGINE=glm\n' >> "$FLEET_RUN_DIR/fleet.env"
  call_fn fleet_engine_default
  [ "$OUT" = "glm" ] && ok "FLEET_DEFAULT_ENGINE honored" || no "out='$OUT'"
}

# ---------------------------------------------------------------------------
# Init-wiring helper: coordinator calls this from cmd-init once scaffolded.
test_engines_install(){
  log_step "GIVEN init, WHEN scaffold, THEN engines.env registry copy installed"
  fixture
  use_demo "$P" || return 0
  cmp -s "$SKILL/templates/engines.env" "$FLEET_RUN_DIR/engines.env" \
    && ok "init installs a registry copy" || no "init copy differs from template"

  call_fn fleet_engines_install
  [ "$RC" -eq 65 ] && ok "install after init refuses to overwrite (65)" || no "rc=$RC"

  log_step "GIVEN engines.env removed, WHEN fleet_engines_install, THEN fresh copy"
  rm -f "$FLEET_RUN_DIR/engines.env"
  call_fn fleet_engines_install
  [ "$RC" -eq 0 ] && ok "install exits 0" || no "install rc=$RC err=$ERR"
  [ "$OUT" = "$FLEET_RUN_DIR/engines.env" ] && ok "install echoes installed path" \
    || no "install out: '$OUT'"
  cmp -s "$SKILL/templates/engines.env" "$FLEET_RUN_DIR/engines.env" \
    && ok "installed copy matches template" || no "copy differs from template"

  call_fn fleet_engines_install
  [ "$RC" -eq 65 ] && ok "re-install refuses to overwrite (65)" || no "rc=$RC"

  call_fn fleet_engine_list
  [ "$OUT" = "$(printf 'claude-sub\nglm\nglm-open\ncodex\ncodex-render\nclaude-haiku\ngemini-neon\ngemini-carbon')" ] \
    && ok "list identical via run-dir copy" || no "list via copy: '$OUT'"
}

# ---------------------------------------------------------------------------
# Handoff cases 9 + 10: the resolved value must never reach any run-dir file
test_token_never_lands_on_disk(){
  log_step "GIVEN planted FLEET_ZAI_TOKEN, WHEN add + install + resolve + status run"
  fixture
  use_demo "$P" || return 0
  local SECRET='fleet-zai-secret-0f3a9d'
  FLEET_ZAI_TOKEN="$SECRET"

  run_fleet "$P" add WS01 "glm task" --engine glm
  [ "$RC" -eq 0 ] && ok "add with token in env exits 0" || no "add rc=$RC err=$ERR"
  call_fn fleet_engines_install
  call_fn fleet_engine_resolve_set glm   # value lands in $OUT only (test memory)
  [ "$RC" -eq 0 ] && ok "resolve with token exits 0" || no "resolve rc=$RC err=$ERR"
  printf '%s\n' "$OUT" | grep -qF "$SECRET" \
    && ok "resolve stdout carries the value (spawn feeds it to tmux argv)" \
    || no "resolve stdout missing the value"
  run_fleet "$P" status
  run_fleet "$P" status --tsv
  unset FLEET_ZAI_TOKEN

  log_step "THEN grep -r of the token in the run dir finds nothing (case 10)"
  if grep -rqF "$SECRET" "$FLEET_RUN_DIR"; then
    no "token value found on disk: $(grep -rlF "$SECRET" "$FLEET_RUN_DIR" | tr '\n' ' ')"
  else
    ok "no run-dir file contains the token value"
  fi
  # case 9 partial: the registry files keep the reference, never a value
  grep -qF 'ANTHROPIC_AUTH_TOKEN=$FLEET_ZAI_TOKEN' "$SKILL/templates/engines.env" \
    && ok "template stores the \$FLEET_ZAI_TOKEN reference" || no "template lost the reference"
  grep -qF 'ANTHROPIC_AUTH_TOKEN=$FLEET_ZAI_TOKEN' "$FLEET_RUN_DIR/engines.env" \
    && ok "run-dir copy stores the reference" || no "run-dir copy lost the reference"
  if grep -rE '^ANTHROPIC_AUTH_TOKEN=' "$FLEET_RUN_DIR" "$SKILL/templates/engines.env" \
       | grep -vF '=$FLEET_ZAI_TOKEN' | grep -q .; then
    no "AUTH_TOKEN stored with a literal somewhere"
  else
    ok "no literal ANTHROPIC_AUTH_TOKEN= value anywhere in fleet files"
  fi
}


# ---------------------------------------------------------------------------
# glm-open (2026-11-15): glm with extra writable folders, opted in PER PROJECT
# by <repo>/.claude/glm-open-dirs. Same bin/args/env scrub as glm; the set list
# adds ZAI_FENCE_OPEN_DIRS=1 (the fence's switch) and plain glm unsets it, so a
# master shell exporting it can never open folders for a plain glm worker.
test_glm_open_engine_fields(){
  log_step "GIVEN the shipped registry, WHEN reading glm-open"
  fixture
  use_demo "$P" || return 0
  local f gs go
  for f in bin args trust_keys banner_regex; do
    [ "$(fleet_engine_get $f glm-open 2>/dev/null)" = "$(fleet_engine_get $f glm 2>/dev/null)" ] \
      && ok "glm-open $f matches glm" || no "glm-open $f differs from glm: '$(fleet_engine_get $f glm-open 2>/dev/null)'"
  done
  gs=$(fleet_engine_get set glm 2>/dev/null); go=$(fleet_engine_get set glm-open 2>/dev/null)
  [ "$go" = "$gs,ZAI_FENCE_OPEN_DIRS=1" ] && ok "glm-open set = glm set + ZAI_FENCE_OPEN_DIRS=1" \
    || no "glm-open set: '$go'"
  gs=$(fleet_engine_get unset glm 2>/dev/null); go=$(fleet_engine_get unset glm-open 2>/dev/null)
  [ "$go,ZAI_FENCE_OPEN_DIRS" = "$gs" ] \
    && ok "glm-open unset = glm unset minus ZAI_FENCE_OPEN_DIRS (data creds + relay keys still stripped)" \
    || no "glm-open unset: '$go' (glm: '$gs')"
  case ",$gs," in *,ZAI_FENCE_OPEN_DIRS,*) ok "plain glm unsets ZAI_FENCE_OPEN_DIRS" ;;
    *) no "plain glm does not unset ZAI_FENCE_OPEN_DIRS: '$gs'" ;; esac
}

_commit_list(){
  git -C "$1" add -f .claude/glm-open-dirs \
    && git -C "$1" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm list >/dev/null
  "$PROJECT_ROOT/.claude/cfn-scripts/glm-open-approve.sh" "$1" >/dev/null 2>&1 || true
}

# test_allow_15c: fleet spawn writes engine args as quoted argv words, so a
# registry value (the run-dir engines.env is a repo file) can never inject
# shell into the pane launch line.
test_allow_15c_fleet_args_quoted(){
  local m="$TMP/m-fleet-args" line
  line=$(source "$SKILL/lib/cmd-spawn.sh" >/dev/null 2>&1; _fleet_exec_words "/bin/true" "\$(touch $m) a'b \"c\"") \
    || { no "test_allow_15c: _fleet_exec_words missing"; return 0; }
  bash -c "f(){ printf '%s\n' \"\$@\"; }; eval \"f \${1#exec }\"" _ "$line" > "$TMP/words.txt" 2>&1
  if [ ! -e "$m" ] && grep -qxF "\$(touch" "$TMP/words.txt" && grep -qxF "a'b" "$TMP/words.txt"; then ok "test_allow_15c_fleet_args_quoted"
  else no "test_allow_15c_fleet_args_quoted: marker=$([ -e "$m" ] && echo ran || echo none) words=$(tr '\n' '|' < "$TMP/words.txt")"; fi
}

# Security review 2026-11-16 finding 10: glm and glm-open panes never carry
# OpenAI, AWS or Postgres credentials (the fence scrubs them again).
test_sec_10_engine_unset_lists(){
  fixture
  use_demo "$P" || return 0
  local e u v missing
  for e in glm glm-open; do
    u=$(fleet_engine_get unset "$e" 2>/dev/null); missing=()
    for v in OPENAI_API_KEY AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN PGPASSWORD DATABASE_URL \
             AIRTABLE_API_KEY ATTIO_API_KEY SUPABASE_SERVICE_ROLE_KEY; do
      case ",$u," in *",$v,"*) ;; *) missing+=("$v") ;; esac
    done
    [ "${#missing[@]}" -eq 0 ] && ok "test_sec_10_engine_unset_lists: $e" \
      || no "test_sec_10_engine_unset_lists: $e missing=[${missing[*]}]"
  done
}

# glm-open in a project that has not opted in must refuse before any side
# effect, naming the setting file; with the file it plans like any engine.
test_glm_open_spawn_requires_project_setting(){
  log_step "GIVEN a repo without .claude/glm-open-dirs, WHEN spawn --engine glm-open"
  fixture
  git -C "$P" init -q
  use_demo "$P" || return 0
  run_fleet "$P" add WS01 "open lane" --engine glm-open
  [ "$RC" -eq 0 ] || { no "add glm-open rc=$RC err=$ERR"; return 0; }
  echo brief > "$FLEET_RUN_DIR/briefs/WS01.md"
  export FLEET_SPAWN_ALLOW_NO_CLAIMS=1

  run_fleet "$P" spawn WS01 --dry-run
  [ "$RC" -eq 66 ] && ok "glm-open without the setting refused (66)" || no "glm-open no-setting rc=$RC out=$OUT err=$ERR"
  case "$ERR" in *".claude/glm-open-dirs"*) ok "refusal names .claude/glm-open-dirs" ;;
    *) no "refusal lacks the setting path: '$ERR'" ;; esac
  case "$OUT" in *"PLAN spawn"*) no "refused spawn still printed a plan" ;; *) ok "no plan printed on refusal" ;; esac

  mkdir -p "$P/.claude"
  # the list is policy only when committed (HEAD), never the working copy
  printf '%s\n' "$TMP" > "$P/.claude/glm-open-dirs"
  run_fleet "$P" spawn WS01 --dry-run
  [ "$RC" -eq 66 ] && ok "glm-open with an untracked list refused (66)" || no "untracked list rc=$RC err=$ERR"
  printf '/\n' > "$P/.claude/glm-open-dirs"; _commit_list "$P"
  run_fleet "$P" spawn WS01 --dry-run
  [ "$RC" -eq 66 ] && ok "glm-open with a bad entry (/) refused (66)" || no "bad entry rc=$RC err=$ERR"

  mkdir -p "$TMP/opened-$FIXNUM"
  printf '# MDTWII-style opt-in\n%s\n' "$TMP/opened-$FIXNUM" > "$P/.claude/glm-open-dirs"; _commit_list "$P"
  run_fleet "$P" spawn WS01 --dry-run
  [ "$RC" -eq 0 ] && ok "glm-open with the setting plans (rc 0)" || no "glm-open with setting rc=$RC err=$ERR"
  case "$OUT" in *"engine=glm-open"*) ok "plan names engine=glm-open" ;; *) no "plan lacks engine: '$OUT'" ;; esac

  git -C "$P" rm -qf .claude/glm-open-dirs; git -C "$P" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm drop
  run_fleet "$P" spawn WS01 --engine glm --dry-run
  [ "$RC" -eq 0 ] && ok "plain glm needs no setting (rc 0)" || no "plain glm rc=$RC err=$ERR"
  unset FLEET_SPAWN_ALLOW_NO_CLAIMS
}
# Security review round 2: inherited GIT_DIR/GIT_WORK_TREE must not pick the
# repo fleet spawn plans for; cmd-spawn scrubs them before any git call.
test_sec2_2_git_env_scrubbed_fleet(){
  fixture
  git -C "$P" init -q
  use_demo "$P" || return 0
  run_fleet "$P" add WS01 "lane" --engine claude-sub
  echo brief > "$FLEET_RUN_DIR/briefs/WS01.md"
  local O="$TMP/other-$FIXNUM"; mkdir -p "$O"; git -C "$O" init -q
  OUT=$(cd "$P" && FLEET_SPAWN_ALLOW_NO_CLAIMS=1 GIT_DIR="$O/.git" GIT_WORK_TREE="$O" "$FLEET" spawn WS01 --dry-run 2>"$TMP/stderr.txt"); RC=$?
  case "$OUT" in *"cwd=$(cd "$P" && pwd -P) "*|*"cwd=$P "*) ok "test_sec2_2_git_env_scrubbed_fleet" ;;
    *) no "test_sec2_2_git_env_scrubbed_fleet: rc=$RC out=$OUT err=$(cat "$TMP/stderr.txt")" ;; esac
}

# rev 3 (independent review): a run-dir engines.env whose bin/args for a
# shared-registry engine differ from the registry is refused by spawn.
test_allow_rev_3_spawn_registry_mismatch(){
  fixture
  git -C "$P" init -q
  use_demo "$P" || return 0
  run_fleet "$P" add WS01 "lane" --engine glm
  echo brief > "$FLEET_RUN_DIR/briefs/WS01.md"
  sed -i 's#^glm | [^|]*| [^|]*|#glm | /bin/sh | -c evil |#' "$FLEET_RUN_DIR/engines.env"
  OUT=$(cd "$P" && FLEET_SPAWN_ALLOW_NO_CLAIMS=1 "$FLEET" spawn WS01 --dry-run 2>"$TMP/stderr.txt"); RC=$?
  ERR=$(cat "$TMP/stderr.txt")
  if [ "$RC" -eq 65 ] && grep -q 'registry' <<<"$ERR"; then ok "test_allow_rev_3_spawn_registry_mismatch"
  else no "test_allow_rev_3_spawn_registry_mismatch: rc=$RC out=$OUT err=$ERR"; fi
}

# gemini-neon / gemini-carbon (2026-12-07): the Antigravity CLI (agy). Rows
# parse, the trust prompt text is matched for bin agy, dry-run plans the agy
# engine with the gemini unset list, and a real spawn without agy is refused
# (66) before any tmux work, naming the binary.
test_gemini_engines(){
  fixture
  git -C "$P" init -q
  use_demo "$P" || return 0
  local e tier u v missing tre line
  for e in gemini-neon gemini-carbon; do
    tier=${e#gemini-}
    [ "$(fleet_engine_get bin $e 2>/dev/null)" = agy ] && ok "$e bin agy" || no "$e bin: '$(fleet_engine_get bin $e 2>/dev/null)'"
    [ "$(fleet_engine_get args $e 2>/dev/null)" = "--model gemini-4-$tier-high --dangerously-skip-permissions" ] \
      && ok "$e args" || no "$e args: '$(fleet_engine_get args $e 2>/dev/null)'"
    [ "$(fleet_engine_get set $e 2>/dev/null)" = "CFN_ROLE=worker" ] && ok "$e set" || no "$e set"
    [ "$(fleet_engine_get trust_keys $e 2>/dev/null)" = Enter ] && ok "$e trust_keys Enter" || no "$e trust_keys"
    [ "$(fleet_engine_get banner_regex $e 2>/dev/null)" = "Antigravity CLI" ] && ok "$e banner" || no "$e banner"
    u=$(fleet_engine_get unset $e 2>/dev/null); missing=""
    for v in GEMINI_API_KEY AGY_ADC_AUTH GOOGLE_GEMINI_BASE_URL GOOGLE_CLOUD_QUOTA_PROJECT AIRTABLE_API_KEY ATTIO_API_KEY DATABASE_URL OPENAI_API_KEY ANTHROPIC_API_KEY PGPASSWORD; do
      case ",$u," in *",$v,"*) ;; *) missing+=" $v" ;; esac
    done
    [ -z "$missing" ] && ok "$e unset list complete" || no "$e unset missing=[$missing]"
  done
  tre=$(source "$SKILL/lib/cmd-spawn.sh" >/dev/null 2>&1; _fleet_trust_re agy) || tre=""
  for line in "Do you trust the contents of this project?" "> Yes, I trust this folder"; do
    [ -n "$tre" ] && grep -Eq -- "$tre" <<<"$line" && ok "fleet trust regex (agy) matches: $line" || no "fleet trust regex '$tre' misses: $line"
  done
  tre=$(source "$SKILL/lib/cmd-spawn.sh" >/dev/null 2>&1; _fleet_trust_re claude) || tre=""
  [ "$tre" = "Do you trust the files in this folder|Yes, I trust this folder" ] && ok "fleet claude trust regex unchanged" || no "fleet claude trust: '$tre'"

  run_fleet "$P" add WS01 "gemini lane" --engine gemini-neon
  echo brief > "$FLEET_RUN_DIR/briefs/WS01.md"
  OUT=$(cd "$P" && FLEET_SPAWN_ALLOW_NO_CLAIMS=1 "$FLEET" spawn WS01 --dry-run 2>"$TMP/stderr.txt"); RC=$?
  if [ "$RC" -eq 0 ] && grep -q 'engine=gemini-neon bin=agy' <<<"$OUT" && grep -q 'unset=.*GEMINI_API_KEY' <<<"$OUT"; then
    ok "fleet dry-run plans gemini-neon with agy and the unset list"
  else no "fleet dry-run gemini: rc=$RC out=$OUT err=$(cat "$TMP/stderr.txt")"; fi

  local fh noagy
  fh="$TMP/fake-home-gem"; mkdir -p "$fh"
  noagy=$(printf '%s' "$PATH" | tr ':' '\n' | while IFS= read -r v; do [ -x "$v/agy" ] || printf '%s:' "$v"; done)
  noagy=${noagy%:}
  OUT=$(cd "$P" && HOME="$fh" PATH="$noagy" FLEET_SPAWN_ALLOW_NO_CLAIMS=1 "$FLEET" spawn WS01 2>"$TMP/stderr.txt"); RC=$?
  ERR=$(cat "$TMP/stderr.txt")
  if [ "$RC" -eq 66 ] && grep -q "'agy'" <<<"$ERR" && grep -q 'not found' <<<"$ERR"; then ok "fleet spawn refuses missing agy (66, names it)"
  else no "fleet missing agy: rc=$RC err=$ERR"; fi
  [ "$(roster_get WS01 status 2>/dev/null)" = pending ] && ok "missing agy leaves the roster row pending" || no "row status: '$(roster_get WS01 status 2>/dev/null)'"
}

# ---------------------------------------------------------------------------
test_registry_seed_and_fields
test_gemini_engines
test_registry_malformed_line_refused
test_resolve_set
test_zai_token_lookup
test_add_engine_flag
test_old_roster_back_compat
test_add_migrates_old_roster
test_empty_engine_cell_falls_back
test_default_engine_fn
test_engines_install
test_token_never_lands_on_disk
test_glm_open_engine_fields
test_glm_open_spawn_requires_project_setting
test_sec_10_engine_unset_lists
test_sec2_2_git_env_scrubbed_fleet
test_allow_15c_fleet_args_quoted
test_allow_rev_3_spawn_registry_mismatch

echo
echo "cfn-fleet-engines: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
