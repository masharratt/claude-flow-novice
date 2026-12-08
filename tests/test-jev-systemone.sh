#!/usr/bin/env bash
# tests/test-jev-systemone.sh
# Phase CI :: generic Jev systemone caller (Jev vote-triage shadow pilot, Phase 1)
# Verifies .claude/cfn-scripts/jev-systemone.sh: one POST to /v1/systemone with
# a Bearer header and a body carrying model + questions, {answers,usage} JSON
# on stdout, key resolution (env first, then settings.local.json), and the
# exit contract 0 ok / 2 no key / 3 http-or-parse error, exactly one stderr
# line on failure, key value never printed.
#
# curl is stubbed on PATH (fleet dashboard idiom): argv logged to a file, rc
# scripted via JEV_CURL_RC, response body served from the file named by
# JEV_CURL_BODY_FILE. The script under test is copied into a fake repo root so
# the settings fallback is isolated from this repo's real settings.local.json.
# Fully offline; no network.
set -euo pipefail
PROJECT_ROOT=$(git rev-parse --show-toplevel)
source "$PROJECT_ROOT/tests/test-utils.sh"

SCRIPT="$PROJECT_ROOT/.claude/cfn-scripts/jev-systemone.sh"
TEST_TMP=$(mktemp -d -t jev-systemone.XXXXXX)
CURL_LOG="$TEST_TMP/curl-calls.log"
STDERR_FILE="$TEST_TMP/stderr.txt"
FAKE_ROOT="$TEST_TMP/root"

cleanup() {
    rm -rf "$TEST_TMP"
}
trap cleanup EXIT

# Stub curl: log argv; rc via JEV_CURL_RC; on rc 0 serve the body file named
# by JEV_CURL_BODY_FILE (mirrors curl --fail, which returns no body on error).
mkdir -p "$TEST_TMP/bin"
cat > "$TEST_TMP/bin/curl" <<'STUB'
#!/usr/bin/env bash
# test stub for curl: log argv, scripted rc via JEV_CURL_RC, response body
# served from the file named by JEV_CURL_BODY_FILE
printf 'curl %s\n' "$*" >> "${JEV_CURL_LOG:-/dev/null}"
# keep a copy of a --data-binary @file body (the caller deletes its temp file)
prev=
for a in "$@"; do
    if [ "$prev" = "--data-binary" ] && [ "${a#@}" != "$a" ] && [ -n "${JEV_CURL_BODY_COPY:-}" ]; then
        cp "${a#@}" "$JEV_CURL_BODY_COPY"
    fi
    prev=$a
done
if [ "${JEV_CURL_RC:-0}" = "0" ] && [ -n "${JEV_CURL_BODY_FILE:-}" ]; then
    cat "${JEV_CURL_BODY_FILE}"
fi
exit "${JEV_CURL_RC:-0}"
STUB
chmod +x "$TEST_TMP/bin/curl"
export PATH="$TEST_TMP/bin:$PATH"
export JEV_CURL_LOG="$CURL_LOG"

log_step "GIVEN the generic Jev systemone caller"

if [ ! -f "$SCRIPT" ]; then
    log_error "FAIL: caller script not found: $SCRIPT"
    exit 1
fi
assert_success "caller script parses (bash -n)" bash -n "$SCRIPT"

# Isolated fake repo root: the settings fallback must not see the real key.
mkdir -p "$FAKE_ROOT/.claude/cfn-scripts"
cp "$SCRIPT" "$FAKE_ROOT/.claude/cfn-scripts/jev-systemone.sh"
mkdir -p "$FAKE_ROOT/.claude/cfn-scripts/lib"
cp "$PROJECT_ROOT/.claude/cfn-scripts/lib/jev-multipart.py" "$FAKE_ROOT/.claude/cfn-scripts/lib/"
CALLER="$FAKE_ROOT/.claude/cfn-scripts/jev-systemone.sh"
chmod +x "$CALLER"

GOOD_BODY="$TEST_TMP/good-body.json"
cat > "$GOOD_BODY" <<'EOF'
{"answers":{"S001":{"choice":"implement_now","confidence":0.92,"probabilities":{"implement_now":0.92,"needs_panel":0.06,"reject":0.02}}},"usage":{"input_tokens":141}}
EOF

BAD_BODY="$TEST_TMP/bad-body.json"
printf '<html>502 gone fishing</html>' > "$BAD_BODY"

# request NAME: stdin JSON for the caller, one choice question named NAME.
request() {
    printf '{"state":{"manifest":"m-001.json","note":"shadow"},"questions":{"%s":{"type":"choice","instructions":"Triage this suggestion.","criteria":{"implement_now":"clear cut","needs_panel":"ambiguous","reject":"not worth doing"}}}}' "$1"
}

# run_caller INPUT: run the caller, capture OUT/ERR/RC without tripping set -e.
run_caller() {
    RC=0
    OUT=$(printf '%s' "$1" | "$CALLER" 2>"$STDERR_FILE") || RC=$?
    ERR=$(cat "$STDERR_FILE")
}

# reset_case: neutral env between cases, empty stderr file, truncated log.
reset_case() {
    : > "$STDERR_FILE"
    : > "$CURL_LOG"
    unset TYPESAFE_API_KEY || true
    unset JEV_MODEL || true
    unset JEV_CURL_RC || true
    unset JEV_CURL_BODY_FILE || true
}

log_step "CASE happy path: env key, valid response"
reset_case
export TYPESAFE_API_KEY=test-key-env-123
export JEV_CURL_BODY_FILE="$GOOD_BODY"
run_caller "$(request S001)"
assert_equals "0" "$RC" "happy path exits 0"
assert_contains "$OUT" '"choice":"implement_now"' "stdout carries the answer choice"
assert_contains "$OUT" '"confidence":0.92' "stdout carries the confidence"
assert_contains "$OUT" '"input_tokens":141' "stdout carries usage.input_tokens"
assert_contains "$(cat "$CURL_LOG")" "-X POST" "single POST method"
assert_contains "$(cat "$CURL_LOG")" "https://api.typesafe.ai/v1/systemone" "endpoint is /v1/systemone"
assert_contains "$(cat "$CURL_LOG")" "authorization: Bearer test-key-env-123" "Bearer header carries the env key"
assert_contains "$(cat "$CURL_LOG")" "content-type: application/json" "json content type"
assert_contains "$(cat "$CURL_LOG")" '"model":"jev-latest"' "default model in body"
assert_contains "$(cat "$CURL_LOG")" '"questions":{' "questions object in body"
assert_contains "$(cat "$CURL_LOG")" '"S001"' "question key in body"
assert_not_contains "$ERR" "test-key-env-123" "key value never on stderr"
assert_equals "" "$ERR" "no stderr noise on success"

log_step "CASE model override: JEV_MODEL replaces the default model"
reset_case
export TYPESAFE_API_KEY=test-key-env-123
export JEV_CURL_BODY_FILE="$GOOD_BODY"
export JEV_MODEL="jev-beta"
run_caller "$(request S001)"
assert_equals "0" "$RC" "model override exits 0"
assert_contains "$(cat "$CURL_LOG")" '"model":"jev-beta"' "JEV_MODEL lands in the body"

log_step "CASE key absent in both env and settings"
reset_case
rm -f "$FAKE_ROOT/.claude/settings.local.json"
run_caller "$(request S001)"
assert_equals "2" "$RC" "missing key exits 2"
assert_equals "" "$OUT" "no stdout on missing key"
STDERR_N=$(( $(wc -l < "$STDERR_FILE") ))
if [ "$STDERR_N" != "1" ]; then
    printf 'stderr content (%s lines) for missing-key case:\n%s\n---\n' \
        "$STDERR_N" "$(cat "$STDERR_FILE")" >&2
fi
assert_equals "1" "$STDERR_N" "exactly one stderr line on missing key"
assert_equals "0" "$(( $(wc -l < "$CURL_LOG") ))" "no curl call without a key"

log_step "CASE settings fallback: key from settings.local.json when env unset"
reset_case
printf '{"env":{"TYPESAFE_API_KEY":"test-key-settings-456"}}' > "$FAKE_ROOT/.claude/settings.local.json"
export JEV_CURL_BODY_FILE="$GOOD_BODY"
run_caller "$(request S001)"
assert_equals "0" "$RC" "settings fallback exits 0"
assert_contains "$(cat "$CURL_LOG")" "authorization: Bearer test-key-settings-456" "Bearer header carries the settings key"
assert_not_contains "$ERR" "test-key-settings-456" "settings key value never on stderr"

log_step "CASE HTTP 500"
reset_case
export TYPESAFE_API_KEY=test-key-env-123
export JEV_CURL_RC=500
run_caller "$(request S001)"
assert_equals "3" "$RC" "HTTP failure exits 3"
assert_equals "" "$OUT" "no stdout on HTTP failure"
assert_equals "1" "$(( $(wc -l < "$STDERR_FILE") ))" "exactly one stderr line on HTTP failure"

log_step "CASE malformed JSON response"
reset_case
export TYPESAFE_API_KEY=test-key-env-123
export JEV_CURL_BODY_FILE="$BAD_BODY"
run_caller "$(request S001)"
assert_equals "3" "$RC" "malformed response exits 3"
assert_equals "" "$OUT" "no stdout on malformed response"
assert_equals "1" "$(( $(wc -l < "$STDERR_FILE") ))" "exactly one stderr line on malformed response"

log_step "CASE invalid stdin: questions object missing"
reset_case
export TYPESAFE_API_KEY=test-key-env-123
run_caller '{"state":{}}'
assert_equals "3" "$RC" "stdin without questions exits 3"
assert_equals "0" "$(( $(wc -l < "$CURL_LOG") ))" "no curl call on invalid stdin"

# --- image requests (2026-12-08, MDTWII asset tagging) ---------------------------
# jpeg FILE W H [sof]: a synthetic JPEG header with a SOF0 (baseline, default) or
# SOF2 (progressive) frame of W x H. The caller only reads the frame header.
jpeg() {
    python3 - "$1" "$2" "$3" "${4:-192}" <<'PY'
import sys
path, w, h, sof = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
frame = bytes([0xFF, sof, 0, 17, 8]) + h.to_bytes(2, "big") + w.to_bytes(2, "big") + bytes([3] + [1, 0x11, 0] * 3)
if sof != 192:  # a later baseline frame must not rescue a non-baseline image
    frame += bytes([0xFF, 192, 0, 17, 8]) + h.to_bytes(2, "big") + w.to_bytes(2, "big") + bytes([3] + [1, 0x11, 0] * 3)
open(path, "wb").write(b"\xff\xd8" + frame + b"\x00" * 64 + b"\xff\xd9")
PY
}
IMG_OK="$TEST_TMP/ok.jpg";   jpeg "$IMG_OK" 512 512
IMG_SMALL="$TEST_TMP/small.jpg"; jpeg "$IMG_SMALL" 256 256
IMG_PROG="$TEST_TMP/prog.jpg";   jpeg "$IMG_PROG" 512 512 194
export JEV_CURL_BODY_COPY="$TEST_TMP/last-body"
image_request() { # FILE [REF]
    local ref=${2:-thumb1}
    printf '{"state":{"thumbnail":"%s"},"assets":{"%s":{"type":"image","file":"%s"}},"questions":{"material_main":{"type":"choice","instructions":"Which material is visible in thumbnail?","criteria":{"brick":"Fired clay bricks","none_or_unclear":"unclear"}}}}' "$ref" "$ref" "$1"
}
IMG_BODY="$TEST_TMP/img-body.json"
printf '{"model":"jev-1.14.0","answers":{"material_main":{"type":"choice","choice":"brick","confidence":1.0}},"usage":{"input_tokens":1106,"output_tokens":49}}' > "$IMG_BODY"

log_step "CASE image: one multipart POST with the image header"
reset_case; rm -f "$JEV_CURL_BODY_COPY"
export TYPESAFE_API_KEY=test-key-env-123
export JEV_CURL_BODY_FILE="$IMG_BODY"
run_caller "$(image_request "$IMG_OK")"
assert_equals "0" "$RC" "image request exits 0"
assert_equals "" "$ERR" "no stderr on image success"
assert_contains "$OUT" '"choice":"brick"' "image answer on stdout"
assert_contains "$OUT" '"model":"jev-1.14.0"' "resolved model kept on image responses"
assert_contains "$(cat "$CURL_LOG")" "TypeSafe-Danger-Zone-Images: true" "image header sent"
assert_contains "$(cat "$CURL_LOG")" "content-type: multipart/form-data; boundary=" "multipart content type"
assert_contains "$(cat "$CURL_LOG")" "--max-time 4" "default timeout unchanged"
assert_equals "1" "$(( $(wc -l < "$CURL_LOG") ))" "exactly one POST"
BODY_TXT=$(LC_ALL=C tr -c '[:print:]\n' '.' < "$JEV_CURL_BODY_COPY" 2>/dev/null || true)
assert_contains "$BODY_TXT" 'name="request"' "first part is the JSON request"
assert_contains "$BODY_TXT" '"assets": {"thumb1": {"type": "image", "part": "thumb1"}}' "request names the image part"
assert_contains "$BODY_TXT" 'name="thumb1"; filename=' "image part present"
assert_not_contains "$BODY_TXT" "$IMG_OK" "local file path never sent"
FIRST=$(grep -an 'name=' "$JEV_CURL_BODY_COPY" | head -1)
assert_contains "$FIRST" 'name="request"' "JSON part comes before the image"

log_step "CASE image: JEV_MAX_TIME raises the timeout"
reset_case
export TYPESAFE_API_KEY=test-key-env-123 JEV_CURL_BODY_FILE="$IMG_BODY" JEV_MAX_TIME=20
run_caller "$(image_request "$IMG_OK")"
unset JEV_MAX_TIME
assert_equals "0" "$RC" "JEV_MAX_TIME=20 exits 0"
assert_contains "$(cat "$CURL_LOG")" "--max-time 20" "timeout from JEV_MAX_TIME"

log_step "CASE image: rejected before any send"
for bad in small prog relative missing badref unused; do
    reset_case
    export TYPESAFE_API_KEY=test-key-env-123 JEV_CURL_BODY_FILE="$IMG_BODY"
    case $bad in
        small)    in=$(image_request "$IMG_SMALL") ;;
        prog)     in=$(image_request "$IMG_PROG") ;;
        relative) in=$(image_request "ok.jpg") ;;
        missing)  in=$(image_request "$TEST_TMP/nope.jpg") ;;
        badref)   in=$(image_request "$IMG_OK" 'request') ;;
        unused)   in=$(image_request "$IMG_OK" | sed 's/"thumbnail":"thumb1"/"thumbnail":"other"/') ;;
    esac
    run_caller "$in"
    assert_equals "3" "$RC" "image $bad exits 3"
    assert_equals "0" "$(( $(wc -l < "$CURL_LOG") ))" "image $bad: no curl call"
    assert_equals "1" "$(( $(wc -l < "$STDERR_FILE") ))" "image $bad: one stderr line"
done

log_step "CASE stdin over 1 MiB is refused, not truncated"
reset_case
export TYPESAFE_API_KEY=test-key-env-123
BIG=$(python3 -c 'print("{\"state\":{\"x\":\"" + "a"*1100000 + "\"},\"questions\":{}}")')
run_caller "$BIG"
assert_equals "3" "$RC" "oversized stdin exits 3"
assert_equals "0" "$(( $(wc -l < "$CURL_LOG") ))" "oversized stdin: no curl call"

log_step "CASE invalid JEV_MAX_TIME"
reset_case
export TYPESAFE_API_KEY=test-key-env-123 JEV_MAX_TIME=abc
run_caller "$(request S001)"
unset JEV_MAX_TIME
assert_equals "3" "$RC" "invalid JEV_MAX_TIME exits 3"

log_step "CASE text path output unchanged (no model key)"
reset_case
export TYPESAFE_API_KEY=test-key-env-123 JEV_CURL_BODY_FILE="$GOOD_BODY"
run_caller "$(request S001)"
assert_not_contains "$OUT" '"model"' "text output keeps the {answers,usage} shape"
assert_not_contains "$(cat "$CURL_LOG")" "Danger-Zone" "text path sends no image header"

print_test_summary
