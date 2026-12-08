#!/usr/bin/env bash
# tests/test-cfn-schedule.sh
# Acceptance suite for cfn-schedule (F1-F2, A1, I1-I7, W1, D1-D6, H1).
# Runs the real CLI and real bin/cfn-job-run against isolated temp dirs and stubs.
set -euo pipefail
PROJECT_ROOT=$(git rev-parse --show-toplevel)
# shellcheck source=/dev/null
source "$PROJECT_ROOT/tests/test-utils.sh"

CLI="$PROJECT_ROOT/.claude/skills/cfn-schedule/cli/cfn-schedule"
RUNNER="$PROJECT_ROOT/.claude/skills/cfn-schedule/bin/cfn-job-run"
SAMPLE="$PROJECT_ROOT/.claude/skills/cfn-schedule/templates/jobs.sample.tsv"
DESK_ROWS="$PROJECT_ROOT/.claude/cfn-schedule/desk.tsv"
FIXTURES="$PROJECT_ROOT/tests/fixtures/cfn-schedule"
SELFCHECK_HOOK="$PROJECT_ROOT/.claude/skills/cfn-schedule/bin/cfn-schedule-sessionstart-check"

BASE_TMP=$(mktemp -d "${TMPDIR:-/tmp}/cfn-schedule-test-XXXXXX") || exit 1
cleanup() { cfn_safe_rm_tmp "$BASE_TMP" >/dev/null 2>&1 || true; }
trap cleanup EXIT

T0=1765065600 # 2025-12-07T00:00:00Z
MIN=60
HOUR=3600

# Non-fatal assertion helpers so every failure surfaces in one run.
eq()    { assert_equals "$1" "$2" "$3" || true; }
has()   { assert_contains "$1" "$2" "$3" || true; }
hasnt() { assert_not_contains "$1" "$2" "$3" || true; }
nonzero() {
    if [ "$1" -ne 0 ]; then
        eq nonzero nonzero "$2 (exit $1)"
    else
        eq nonzero "exit 0" "$2"
    fi
}

# cs <args>: run cfn-schedule CLI, capture OUT and RC without tripping set -e.
cs() { OUT=$("$CLI" "$@" 2>&1) && RC=0 || RC=$?; }
at() { export CFN_SCHEDULE_NOW=$((T0 + $1)); }

# fresh_env <name>: isolated state, crontab stubs, unit dir, systemctl stub, mail stub.
fresh_env() {
    local name=$1
    T="$BASE_TMP/$name"
    mkdir -p "$T/state" "$T/units" "$T/stub"
    : > "$T/crontab.live"
    : > "$T/crontab.writes"
    : > "$T/systemctl.log"
    : > "$T/mail.log"

    cat > "$T/stub/cron-read.sh" <<SH
#!/usr/bin/env bash
cat "$T/crontab.live"
SH
    cat > "$T/stub/cron-write.sh" <<SH
#!/usr/bin/env bash
count=0
[ -f "$T/crontab.write_count" ] && count=\$(cat "$T/crontab.write_count")
count=\$((count + 1))
printf '%s\n' "\$count" > "$T/crontab.write_count"
cat > "$T/crontab.live"
printf 'WRITE #%s\n' "\$count" >> "$T/crontab.writes"
SH
    cat > "$T/stub/systemctl.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$T/systemctl.log"
if [ "\${1:-}" = "is-active" ]; then
    unit="\${2:-}"
    if [ -f "$T/active.\$unit" ]; then
        cat "$T/active.\$unit"
        state=\$(cat "$T/active.\$unit")
        [ "\$state" = "active" ] && exit 0 || exit 3
    fi
    echo "active"
    exit 0
fi
exit 0
SH
    cat > "$T/stub/mail.sh" <<SH
#!/usr/bin/env bash
if [ -f "$T/mail.fail" ]; then
    echo "mail transport failed" >&2
    exit 1
fi
to="\${1:-}"; shift || true
kind=""
body=""
while [ \$# -gt 0 ]; do
    case "\$1" in
        --kind) kind="\${2:-}"; shift 2 ;;
        *) body="\$1"; shift ;;
    esac
done
printf 'TO=%s KIND=%s BODY=%s\n' "\$to" "\$kind" "\$(printf '%s' "\$body" | tr '\n' '|')" >> "$T/mail.log"
SH
    chmod +x "$T/stub/"*.sh

    export CFN_SCHEDULE_STATE="$T/state"
    export CFN_SCHEDULE_UNIT_DIR="$T/units"
    export CFN_SCHEDULE_CRONTAB_READ="$T/stub/cron-read.sh"
    export CFN_SCHEDULE_CRONTAB_WRITE="$T/stub/cron-write.sh"
    export CFN_SCHEDULE_SYSTEMCTL="$T/stub/systemctl.sh"
    export CFN_SCHEDULE_MAIL_CMD="$T/stub/mail.sh"
    export CFN_SCHEDULE_HOST="desktop"
    export CFN_SCHEDULE_HOME="$T/home"
    export CFN_SCHEDULE_REMAIL="6h"
    export CFN_SCHEDULE_NOW="$T0"
    mkdir -p "$T/home"
}

write_count() {
    if [ -f "$T/crontab.write_count" ]; then
        cat "$T/crontab.write_count"
    else
        echo 0
    fi
}

mail_count() {
    if [ -f "$T/mail.log" ]; then
        grep -c '^TO=' "$T/mail.log" || true
    else
        echo 0
    fi
}

# ---------------------------------------------------------------- F1 parse
test_f1_parse() {
    log_step "F1 parse: sample loads and invalid rows are refused with exit 2 and line number"
    fresh_env f1

    export CFN_SCHEDULE_FILES="$SAMPLE"
    cs check
    eq 0 "$RC" "F1 sample loads with exit 0"

    export CFN_SCHEDULE_FILES="$DESK_ROWS"
    cs check
    eq 0 "$RC" "F1 desk.tsv loads with exit 0"

    # 1. bad name (line 3)
    cat > "$T/bad-name.tsv" <<'TSV'
#cfn-schedule v1 source=test-f1
@host desktop tag=desk
Bad_Name	desktop	cron	*/5 * * * *	/bin/bash /opt/foo.sh	michael/me	10m	stamp	-
TSV
    CFN_SCHEDULE_FILES="$T/bad-name.tsv" cs check
    eq 2 "$RC" "F1 bad name exits 2"
    has "$OUT" ":3" "F1 bad name reports line 3"

    # 2. duplicate across two files
    cat > "$T/dup1.tsv" <<'TSV'
#cfn-schedule v1 source=dup-a
@host desktop tag=desk
same-job	desktop	cron	*/5 * * * *	/bin/bash /opt/a.sh	michael/me	10m	stamp	-
TSV
    cat > "$T/dup2.tsv" <<'TSV'
#cfn-schedule v1 source=dup-b
@host desktop tag=desk
same-job	desktop	cron	*/5 * * * *	/bin/bash /opt/b.sh	michael/me	10m	stamp	-
TSV
    CFN_SCHEDULE_FILES="$T/dup1.tsv:$T/dup2.tsv" cs check
    eq 2 "$RC" "F1 duplicate across two files exits 2"
    has "$OUT" ":3" "F1 duplicate reports line 3"

    # 3. unknown kind
    cat > "$T/bad-kind.tsv" <<'TSV'
#cfn-schedule v1 source=test-f1
@host desktop tag=desk
job-a	desktop	launchd	*/5 * * * *	/bin/bash /opt/a.sh	michael/me	10m	stamp	-
TSV
    CFN_SCHEDULE_FILES="$T/bad-kind.tsv" cs check
    eq 2 "$RC" "F1 unknown kind exits 2"
    has "$OUT" ":3" "F1 unknown kind reports line 3"

    # 4. unknown host
    cat > "$T/bad-host.tsv" <<'TSV'
#cfn-schedule v1 source=test-f1
@host desktop tag=desk
job-a	ghost	cron	*/5 * * * *	/bin/bash /opt/a.sh	michael/me	10m	stamp	-
TSV
    CFN_SCHEDULE_FILES="$T/bad-host.tsv" cs check
    eq 2 "$RC" "F1 unknown host exits 2"
    has "$OUT" ":3" "F1 unknown host reports line 3"

    # 5. bad window
    cat > "$T/bad-win.tsv" <<'TSV'
#cfn-schedule v1 source=test-f1
@host desktop tag=desk
job-a	desktop	cron	*/5 * * * *	/bin/bash /opt/a.sh	michael/me	90w	stamp	-
TSV
    CFN_SCHEDULE_FILES="$T/bad-win.tsv" cs check
    eq 2 "$RC" "F1 bad window exits 2"
    has "$OUT" ":3" "F1 bad window reports line 3"

    # 6. auto with OnCalendar=Mon *-*-* 02:00
    cat > "$T/bad-auto.tsv" <<'TSV'
#cfn-schedule v1 source=test-f1
@host desktop tag=desk
job-a	desktop	timer	OnCalendar=Mon *-*-* 02:00	/opt/a.sh	michael/me	auto	stamp	-
TSV
    CFN_SCHEDULE_FILES="$T/bad-auto.tsv" cs check
    eq 2 "$RC" "F1 unsupported OnCalendar with auto exits 2"
    has "$OUT" ":3" "F1 unsupported OnCalendar reports line 3"

    # 7. cron row with no script, m2 verb, or key
    cat > "$T/no-key.tsv" <<'TSV'
#cfn-schedule v1 source=test-f1
@host desktop tag=desk
job-a	desktop	cron	*/5 * * * *	echo hello world	michael/me	10m	stamp	-
TSV
    CFN_SCHEDULE_FILES="$T/no-key.tsv" cs check
    eq 2 "$RC" "F1 cron row without script/m2/key exits 2"
    has "$OUT" ":3" "F1 cron row without key reports line 3"

    # 8. 10th column
    cat > "$T/col10.tsv" <<'TSV'
#cfn-schedule v1 source=test-f1
@host desktop tag=desk
job-a	desktop	cron	*/5 * * * *	/bin/bash /opt/a.sh	michael/me	10m	stamp	-	extra
TSV
    CFN_SCHEDULE_FILES="$T/col10.tsv" cs check
    eq 2 "$RC" "F1 10th column exits 2"
    has "$OUT" ":3" "F1 10th column reports line 3"
}

# ---------------------------------------------------------------- F2 coverage
test_f2_coverage() {
    log_step "F2 coverage: fixture rows cover fixture crontab and units with zero UNLISTED/MISSING"
    fresh_env f2
    cp "$FIXTURES/crontab.desk" "$T/crontab.live"
    cp -r "$FIXTURES/units/." "$T/units/"

    export CFN_SCHEDULE_HOME="/home/masha"
    export CFN_SCHEDULE_FILES="$FIXTURES/rows.desk.tsv"
    cs inventory
    eq 0 "$RC" "F2 full fixture inventory exits 0"
    hasnt "$OUT" "UNLISTED" "F2 full fixture has no UNLISTED items"
    hasnt "$OUT" "MISSING" "F2 full fixture has no MISSING items"

    # Delete one row -> UNLISTED + exit 1
    grep -v '^wsl-cache-janitor	' "$FIXTURES/rows.desk.tsv" > "$T/rows-minus-one.tsv"
    export CFN_SCHEDULE_FILES="$T/rows-minus-one.tsv"
    cs inventory
    eq 1 "$RC" "F2 missing row makes inventory exit 1"
    has "$OUT" "UNLISTED" "F2 reports UNLISTED for removed row"
    has "$OUT" "wsl-cache-janitor" "F2 names the unlisted script"

    cs inventory --emit-rows
    eq 1 "$RC" "F2 --emit-rows still exits 1 when unlisted exist"
    has "$OUT" "wsl-cache-janitor" "F2 --emit-rows drafts a row for the unlisted line"
}

# ---------------------------------------------------------------- A1 windows
test_a1_windows() {
    log_step "A1 auto windows: cron and timer intervals plus grace"
    fresh_env a1
    cat > "$T/a1.tsv" <<'TSV'
#cfn-schedule v1 source=a1
@host desktop tag=desk
every-5m	desktop	cron	*/5 * * * *	/opt/a.sh	michael/me	auto	stamp	-
mwf-2am	desktop	cron	0 2 * * 1,3,5	/opt/b.sh	michael/me	auto	stamp	-
timer-1m	desktop	timer	OnBootSec=2min;OnUnitActiveSec=1min	/opt/c.sh	michael/me	auto	stamp	-
timer-weekly	desktop	timer	OnCalendar=weekly;Persistent=true;RandomizedDelaySec=30min	/opt/d.sh	michael/me	auto	stamp	-
TSV
    export CFN_SCHEDULE_FILES="$T/a1.tsv"
    cs export --json
    eq 0 "$RC" "A1 export --json exits 0"

    local wins
    wins=$(python3 -c '
import json, sys
data = json.loads(sys.stdin.read())
m = {r["name"]: r["window_seconds"] for r in data["rows"]}
print(m.get("every-5m"), m.get("mwf-2am"), m.get("timer-1m"), m.get("timer-weekly"))
' <<<"$OUT" 2>&1 || true)
    eq "600 285120 360 665280" "$wins" "A1 auto windows match: 10m, 79.2h, 6m, 7d+16.8h"
}

# ---------------------------------------------------------------- I1 dry install
test_i1_dry_install() {
    log_step "I1 dry install prints diff, exits 1, leaves crontab and units untouched"
    fresh_env i1
    printf '0 4 * * * /opt/keep.sh\n' > "$T/crontab.live"
    cat > "$T/i1.tsv" <<'TSV'
#cfn-schedule v1 source=i1
@host desktop tag=desk
job-one	desktop	cron	*/5 * * * *	/opt/job-one.sh	michael/me	auto	stamp	wrap=0
timer-one	desktop	timer	OnCalendar=daily	/opt/timer-one.sh	michael/me	auto	stamp	wrap=0
TSV
    export CFN_SCHEDULE_FILES="$T/i1.tsv"
    cs install
    eq 1 "$RC" "I1 dry install exits 1 when changes pending"
    has "$OUT" "# BEGIN CFN-SCHEDULE i1" "I1 dry diff shows managed block"
    has "$OUT" "timer-one" "I1 dry diff mentions timer unit"
    eq 0 "$(write_count)" "I1 crontab write stub untouched"
    eq "" "$(ls -A "$T/units")" "I1 unit directory untouched"
}

# ---------------------------------------------------------------- I2 apply
test_i2_apply() {
    log_step "I2 apply writes block, preserves foreign blocks/unmarked lines byte-for-byte, escapes % once, idempotent"
    fresh_env i2
    cat > "$T/crontab.live" <<'CRON'
# Unmarked comment stays exact
# BEGIN FOREIGN INSTALLER
0 2 * * 1,3,5 /bin/sh -c 'echo foreign'
# END FOREIGN INSTALLER
17 3 * * * /opt/unmarked-other.sh
CRON
    cp "$T/crontab.live" "$T/crontab.orig"

    cat > "$T/i2.tsv" <<'TSV'
#cfn-schedule v1 source=i2
@host desktop tag=desk
pct-job	desktop	cron	0 5 * * *	/opt/pct.sh --fmt +%Y-%m-%d --already +\%H	michael/me	26h	file:/tmp/pct.log	wrap=0
TSV
    export CFN_SCHEDULE_FILES="$T/i2.tsv"
    cs install --apply
    eq 0 "$RC" "I2 first install --apply exits 0"
    eq 1 "$(write_count)" "I2 first apply writes crontab once"

    local live
    live=$(cat "$T/crontab.live")
    has "$live" "# BEGIN CFN-SCHEDULE i2" "I2 block begin written"
    has "$live" "# END CFN-SCHEDULE i2" "I2 block end written"
    has "$live" '+\%Y-\%m-\%d --already +\%H' "I2 bare % escaped once and already-escaped \% not doubled"
    hasnt "$live" '+\\%H' "I2 no double-escaped \\%"

    # Exact byte-for-byte prefix preservation of foreign block + unmarked lines
    local prefix
    prefix=$(head -n 5 "$T/crontab.live")
    eq "$(cat "$T/crontab.orig")" "$prefix" "I2 foreign block and unmarked lines preserved byte-for-byte"

    # Second apply is a no-op
    cs install --apply
    eq 0 "$RC" "I2 second install --apply exits 0"
    eq 1 "$(write_count)" "I2 second apply performs no write"
}

# ---------------------------------------------------------------- I3 conflict + --adopt
test_i3_conflict_adopt() {
    log_step "I3 conflict gives exit 3 and no write; --adopt removes line and inserts block in one write"
    fresh_env i3
    cat > "$T/crontab.live" <<'CRON'
0 4 * * * /opt/keep-me.sh
*/10 * * * * git -C /opt/repo fetch -q origin main
CRON
    cat > "$T/i3.tsv" <<'TSV'
#cfn-schedule v1 source=i3
@host desktop tag=desk
repo-fetch	desktop	cron	*/10 * * * *	git -C /opt/repo fetch -q origin main	michael/me	20m	file:/tmp/fetch.log	key=git -C /opt/repo fetch;wrap=0
TSV
    export CFN_SCHEDULE_FILES="$T/i3.tsv"
    cs install --apply
    eq 3 "$RC" "I3 conflict without --adopt exits 3"
    eq 0 "$(write_count)" "I3 conflict performs no write"

    cs install --apply --adopt
    eq 0 "$RC" "I3 install --apply --adopt exits 0"
    eq 1 "$(write_count)" "I3 --adopt does removal and block insert in a single write"

    local live
    live=$(cat "$T/crontab.live")
    has "$live" "0 4 * * * /opt/keep-me.sh" "I3 unrelated unmarked line kept"
    has "$live" "# BEGIN CFN-SCHEDULE i3" "I3 block inserted"
    eq 1 "$(grep -c 'git -C /opt/repo fetch' "$T/crontab.live" || true)" "I3 old unmarked line removed (job appears once, inside block)"
}

# ---------------------------------------------------------------- I4 race
test_i4_race() {
    log_step "I4 race guard: changed live crontab on second read gives exit 6 and no write"
    fresh_env i4
    printf '0 4 * * * /opt/a.sh\n' > "$T/crontab.live"
    cat > "$T/stub/cron-race.sh" <<SH
#!/usr/bin/env bash
c=0
[ -f "$T/race.count" ] && c=\$(cat "$T/race.count")
c=\$((c + 1))
printf '%s\n' "\$c" > "$T/race.count"
if [ "\$c" -eq 1 ]; then
    cat "$T/crontab.live"
else
    cat "$T/crontab.live"
    echo "*/5 * * * * /opt/concurrent-edit.sh"
fi
SH
    chmod +x "$T/stub/cron-race.sh"
    export CFN_SCHEDULE_CRONTAB_READ="$T/stub/cron-race.sh"

    cat > "$T/i4.tsv" <<'TSV'
#cfn-schedule v1 source=i4
@host desktop tag=desk
new-job	desktop	cron	*/5 * * * *	/opt/new-job.sh	michael/me	10m	stamp	wrap=0
TSV
    export CFN_SCHEDULE_FILES="$T/i4.tsv"
    cs install --apply
    eq 6 "$RC" "I4 race exits 6"
    eq 0 "$(write_count)" "I4 race performs no write"
}

# ---------------------------------------------------------------- I5 systemd
test_i5_systemd() {
    log_step "I5 systemd: managed header, single daemon-reload, conflict on unmarked unit or .d/ override, safe removal"
    fresh_env i5
    cat > "$T/i5.tsv" <<'TSV'
#cfn-schedule v1 source=i5
@host desktop tag=desk
clean-a	desktop	timer	OnCalendar=*-*-* 05:30:00;Persistent=true	/opt/clean-a.sh	michael/me	auto	stamp	wrap=0
clean-b	desktop	timer	OnBootSec=2min;OnUnitActiveSec=5min	/opt/clean-b.sh	michael/me	auto	stamp	wrap=0
TSV
    export CFN_SCHEDULE_FILES="$T/i5.tsv"
    cs install --apply
    eq 0 "$RC" "I5 initial systemd apply exits 0"
    has "$(head -n1 "$T/units/clean-a.service")" "# managed-by: cfn-schedule source=i5 row=clean-a" "I5 service carries managed header"
    has "$(head -n1 "$T/units/clean-a.timer")" "# managed-by: cfn-schedule source=i5 row=clean-a" "I5 timer carries managed header"
    eq 1 "$(grep -c '^daemon-reload$' "$T/systemctl.log" || true)" "I5 daemon-reload called exactly once"
    has "$(cat "$T/systemctl.log")" "enable --now clean-a.timer" "I5 timer enabled"
    has "$(cat "$T/systemctl.log")" "enable --now clean-b.timer" "I5 second timer enabled"

    # Conflict: same-name unit without managed header
    cat > "$T/units/foreign-t.timer" <<'UNIT'
[Unit]
Description=Unmarked timer
[Timer]
OnCalendar=daily
UNIT
    cat > "$T/i5-conflict.tsv" <<'TSV'
#cfn-schedule v1 source=i5
@host desktop tag=desk
foreign-t	desktop	timer	OnCalendar=daily	/opt/foreign-t.sh	michael/me	auto	stamp	wrap=0
TSV
    export CFN_SCHEDULE_FILES="$T/i5-conflict.tsv"
    cs install --apply
    eq 3 "$RC" "I5 same-name unit without header gives exit 3"

    # Conflict: override .d/ folder on managed unit
    mkdir -p "$T/units/clean-a.service.d"
    printf '[Service]\nExecStart=\nExecStart=/opt/override.sh\n' > "$T/units/clean-a.service.d/override.conf"
    export CFN_SCHEDULE_FILES="$T/i5.tsv"
    cs install --apply
    eq 3 "$RC" "I5 override .d/ folder gives exit 3"
    cfn_safe_rm_tmp "$T/units/clean-a.service.d" "$T/units/foreign-t.timer"

    # Removed row: disable --now and delete ONLY files with managed header
    # Place a foreign file that should NOT be touched
    printf '[Unit]\nDescription=Keep me\n' > "$T/units/unrelated.service"
    : > "$T/systemctl.log"
    cat > "$T/i5-reduced.tsv" <<'TSV'
#cfn-schedule v1 source=i5
@host desktop tag=desk
clean-a	desktop	timer	OnCalendar=*-*-* 05:30:00;Persistent=true	/opt/clean-a.sh	michael/me	auto	stamp	wrap=0
TSV
    export CFN_SCHEDULE_FILES="$T/i5-reduced.tsv"
    cs install --apply
    eq 0 "$RC" "I5 removal apply exits 0"
    has "$(cat "$T/systemctl.log")" "disable --now clean-b.timer" "I5 removed row runs disable --now"
    eq "no" "$([ -e "$T/units/clean-b.timer" ] && echo yes || echo no)" "I5 managed clean-b.timer deleted"
    eq "no" "$([ -e "$T/units/clean-b.service" ] && echo yes || echo no)" "I5 managed clean-b.service deleted"
    eq "yes" "$([ -e "$T/units/clean-a.timer" ] && echo yes || echo no)" "I5 kept clean-a.timer intact"
    eq "yes" "$([ -e "$T/units/unrelated.service" ] && echo yes || echo no)" "I5 unmarked unrelated.service untouched"
}

# ---------------------------------------------------------------- I6 managed=0 and paused
test_i6_managed_and_paused() {
    log_step "I6 managed=0 never rendered; paused rows render as #PAUSED"
    fresh_env i6
    printf '0 4 * * * /opt/watch-only.sh\n' > "$T/crontab.live"
    cat > "$T/i6.tsv" <<'TSV'
#cfn-schedule v1 source=i6
@host desktop tag=desk
watch-only	desktop	cron	0 4 * * *	/opt/watch-only.sh	michael/me	26h	file:/tmp/watch.log	managed=0
paused-job	desktop	cron	*/5 * * * *	/opt/paused.sh	michael/me	-	none:paused for maintenance	state=paused:maintenance;wrap=0
TSV
    export CFN_SCHEDULE_FILES="$T/i6.tsv"
    cs install --apply
    eq 0 "$RC" "I6 install --apply exits 0"
    local block
    block=$(sed -n '/# BEGIN CFN-SCHEDULE i6/,/# END CFN-SCHEDULE i6/p' "$T/crontab.live")
    hasnt "$block" "watch-only.sh" "I6 managed=0 row not rendered in block"
    has "$block" "#PAUSED maintenance " "I6 paused row rendered with #PAUSED <reason>"
    has "$block" "/opt/paused.sh" "I6 paused row preserves command text"
}

# ---------------------------------------------------------------- I7 rollback
test_i7_rollback() {
    log_step "I7 rollback --apply restores crontab and unit files byte for byte"
    fresh_env i7
    printf '# original crontab\n0 4 * * * /opt/orig.sh\n' > "$T/crontab.live"
    cp "$T/crontab.live" "$T/crontab.before"
    printf '# managed-by: cfn-schedule source=i7 row=t1\n[Unit]\nDescription=old\n[Timer]\nOnCalendar=hourly\n' > "$T/units/t1.timer"
    cp "$T/units/t1.timer" "$T/t1.timer.before"

    cat > "$T/i7.tsv" <<'TSV'
#cfn-schedule v1 source=i7
@host desktop tag=desk
c1	desktop	cron	*/5 * * * *	/opt/c1.sh	michael/me	10m	stamp	wrap=0
t1	desktop	timer	OnCalendar=daily	/opt/t1.sh	michael/me	auto	stamp	wrap=0
t2	desktop	timer	OnCalendar=weekly	/opt/t2.sh	michael/me	auto	stamp	wrap=0
TSV
    export CFN_SCHEDULE_FILES="$T/i7.tsv"
    cs install --apply
    eq 0 "$RC" "I7 apply exits 0"
    has "$(cat "$T/crontab.live")" "# BEGIN CFN-SCHEDULE i7" "I7 crontab updated"
    eq "yes" "$([ -f "$T/units/t2.timer" ] && echo yes || echo no)" "I7 new unit t2 created"

    cs rollback
    eq 1 "$RC" "I7 dry rollback exits 1 when changes pending"

    cs rollback --apply
    eq 0 "$RC" "I7 rollback --apply exits 0"
    eq "$(cat "$T/crontab.before")" "$(cat "$T/crontab.live")" "I7 crontab restored byte-for-byte"
    eq "$(cat "$T/t1.timer.before")" "$(cat "$T/units/t1.timer")" "I7 pre-existing unit restored byte-for-byte"
    eq "no" "$([ -e "$T/units/t2.timer" ] && echo yes || echo no)" "I7 newly added t2.timer removed on rollback"
    eq "no" "$([ -e "$T/units/t2.service" ] && echo yes || echo no)" "I7 newly added t2.service removed on rollback"
}

# ---------------------------------------------------------------- W1 cfn-job-run
test_w1_job_run() {
    log_step "W1 cfn-job-run: stamp fields, exit code pass-through, .ok only on 0, flock exit 75, no fd 9 leak"
    fresh_env w1

    # Exit 0 run
    "$RUNNER" job-ok -- /bin/sh -c 'exit 0'
    RC=$?
    eq 0 "$RC" "W1 exit 0 passed through"
    eq "yes" "$([ -f "$T/state/stamps/job-ok.json" ] && echo yes || echo no)" "W1 stamp JSON created"
    eq "yes" "$([ -f "$T/state/stamps/job-ok.ok" ] && echo yes || echo no)" "W1 .ok created on exit 0"
    local fields
    fields=$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
print(isinstance(d["start"], int), isinstance(d["end"], int), d["exit"], isinstance(d["commit"], str))
' "$T/state/stamps/job-ok.json" 2>&1 || true)
    eq "True True 0 True" "$fields" "W1 stamp fields valid for exit 0"

    # Exit 42 run
    RC=0
    "$RUNNER" job-fail -- /bin/sh -c 'exit 42' || RC=$?
    eq 42 "$RC" "W1 exit 42 passed through"
    eq "no" "$([ -f "$T/state/stamps/job-fail.ok" ] && echo yes || echo no)" "W1 .ok NOT created on non-zero exit"
    local fexit
    fexit=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["exit"])' "$T/state/stamps/job-fail.json" 2>&1 || true)
    eq "42" "$fexit" "W1 stamp records exit 42"

    # Concurrent runner gets exit 75 + background child keeps no fd 9
    "$RUNNER" job-lock -- /bin/bash -c "
        sleep 3 &
        bg=\$!
        echo \$bg > '$T/bg.pid'
        ls -1 /proc/\$bg/fd > '$T/bg.fds' 2>/dev/null || true
        touch '$T/lock.ready'
        sleep 1.5
        kill \$bg 2>/dev/null || true
    " &
    local p1=$!
    local wait_i=0
    while [ ! -f "$T/lock.ready" ] && [ "$wait_i" -lt 40 ]; do
        sleep 0.05
        wait_i=$((wait_i + 1))
    done

    RC=0
    "$RUNNER" job-lock -- /bin/sh -c 'exit 0' 2>/dev/null || RC=$?
    eq 75 "$RC" "W1 second concurrent runner exits 75"
    wait "$p1" || true

    local has_fd9="no"
    if [ -f "$T/bg.fds" ] && grep -qx '9' "$T/bg.fds"; then
        has_fd9="yes"
    fi
    eq "no" "$has_fd9" "W1 background child keeps no fd 9"
}

# ---------------------------------------------------------------- D1 deadman dry
test_d1_deadman_dry() {
    log_step "D1 dead-man dry: stale .ok gives LATE, exit 1, MAIL dry, mail stub not called, own stamp written"
    fresh_env d1
    cat > "$T/d1.tsv" <<'TSV'
#cfn-schedule v1 source=d1
@host desktop tag=desk
cfn-schedule-deadman	desktop	cron	*/5 * * * *	{home}/.claude/skills/cfn-schedule/cli/cfn-schedule deadman --act --quiet	michael/s/cfn-fixer	auto	stamp	-
stale-job	desktop	cron	*/5 * * * *	/opt/stale-job.sh --token=SUPERSECRET	michael/s/cfn-fixer	10m	stamp	-
TSV
    export CFN_SCHEDULE_FILES="$T/d1.tsv"
    mkdir -p "$T/state/stamps"
    # Fresh deadman stamp (at T0 - 300s) so machine-was-down does not trigger
    printf '{"start":%s,"end":%s,"exit":0,"commit":"unknown"}\n' "$((T0 - 300))" "$((T0 - 300))" > "$T/state/stamps/cfn-schedule-deadman.json"
    touch -d "@$((T0 - 300))" "$T/state/stamps/cfn-schedule-deadman.ok"
    # Stale job .ok (20m old > 10m window)
    printf '{"start":%s,"end":%s,"exit":0,"commit":"unknown"}\n' "$((T0 - 1200))" "$((T0 - 1200))" > "$T/state/stamps/stale-job.json"
    touch -d "@$((T0 - 1200))" "$T/state/stamps/stale-job.ok"

    at 0
    cs deadman
    eq 1 "$RC" "D1 dry deadman exits 1 on LATE"
    has "$OUT" "LATE" "D1 reports LATE"
    has "$OUT" "MAIL dry michael/s/cfn-fixer" "D1 prints MAIL dry"
    hasnt "$OUT" "SUPERSECRET" "D1 never leaks command text in mail"
    eq 0 "$(mail_count)" "D1 dry deadman never calls mail stub"
    eq "yes" "$([ -f "$T/state/stamps/cfn-schedule-deadman.json" ] && echo yes || echo no)" "D1 deadman writes its own stamp"
}

# ---------------------------------------------------------------- D2 remail + recovery
test_d2_deadman_act_remail_recovery() {
    log_step "D2 dead-man --act: one mail, silent at +1h, re-mails at +7h, recovery fyi"
    fresh_env d2
    cat > "$T/d2.tsv" <<'TSV'
#cfn-schedule v1 source=d2
@host desktop tag=desk
cfn-schedule-deadman	desktop	cron	*/5 * * * *	{home}/.claude/skills/cfn-schedule/cli/cfn-schedule deadman --act --quiet	michael/s/cfn-fixer	auto	stamp	-
late-job	desktop	cron	*/5 * * * *	/opt/late-job.sh	michael/s/cfn-fixer	10m	stamp	-
TSV
    export CFN_SCHEDULE_FILES="$T/d2.tsv"
    mkdir -p "$T/state/stamps"

    # Keep deadman stamp fresh before each tick so machine-down does not fire
    seed_dm() {
        local t=$((T0 + $1 - 300))
        printf '{"start":%s,"end":%s,"exit":0,"commit":"unknown"}\n' "$t" "$t" > "$T/state/stamps/cfn-schedule-deadman.json"
        touch -d "@$t" "$T/state/stamps/cfn-schedule-deadman.ok"
    }

    printf '{"start":%s,"end":%s,"exit":0,"commit":"unknown"}\n' "$((T0 - 1200))" "$((T0 - 1200))" > "$T/state/stamps/late-job.json"
    touch -d "@$((T0 - 1200))" "$T/state/stamps/late-job.ok"

    seed_dm 0; at 0
    cs deadman --act
    eq 1 "$RC" "D2 initial alarm exits 1"
    eq 1 "$(mail_count)" "D2 sends one ask mail"
    has "$(cat "$T/mail.log")" "KIND=ask" "D2 alarm mail is kind ask"

    seed_dm "$HOUR"; at "$HOUR"
    cs deadman --act
    eq 1 "$RC" "D2 +1h still exits 1"
    eq 1 "$(mail_count)" "D2 +1h sends no duplicate mail"

    seed_dm $((7 * HOUR)); at $((7 * HOUR))
    cs deadman --act
    eq 1 "$RC" "D2 +7h still exits 1"
    eq 2 "$(mail_count)" "D2 +7h re-mails after 6h remail interval"

    # Recovery
    local rec=$((T0 + 7 * HOUR + 5 * MIN))
    printf '{"start":%s,"end":%s,"exit":0,"commit":"unknown"}\n' "$rec" "$rec" > "$T/state/stamps/late-job.json"
    touch -d "@$rec" "$T/state/stamps/late-job.ok"
    seed_dm $((7 * HOUR + 6 * MIN)); at $((7 * HOUR + 6 * MIN))
    cs deadman --act
    eq 0 "$RC" "D2 recovery exits 0"
    eq 3 "$(mail_count)" "D2 sends one recovery fyi mail"
    has "$(tail -n1 "$T/mail.log")" "KIND=fyi" "D2 recovery mail is kind fyi"
    has "$(tail -n1 "$T/mail.log")" "late-job" "D2 recovery mail names recovered job"
}

# ---------------------------------------------------------------- D3 states
test_d3_states() {
    log_step "D3 states: FAILING, STUCK, NEVER, file: mtime, active stub inactive"
    fresh_env d3
    cat > "$T/d3.tsv" <<TSV
#cfn-schedule v1 source=d3
@host desktop tag=desk
fail-job	desktop	cron	*/5 * * * *	/opt/fail.sh	michael/me	10m	stamp	-
stuck-job	desktop	cron	*/5 * * * *	/opt/stuck.sh	michael/me	10m	stamp	-
never-job	desktop	cron	*/5 * * * *	/opt/never.sh	michael/me	10m	stamp	-
file-ok	desktop	cron	*/5 * * * *	/opt/file-ok.sh	michael/me	10m	file:$T/hb-ok.log	-
file-late	desktop	cron	*/5 * * * *	/opt/file-late.sh	michael/me	10m	file:$T/hb-late.log	-
svc-down	desktop	service	-	/opt/svc.sh	michael/me	10m	active	managed=0
TSV
    export CFN_SCHEDULE_FILES="$T/d3.tsv"
    mkdir -p "$T/state/stamps"

    # fail-job: exit 3
    printf '{"start":%s,"end":%s,"exit":3,"commit":"abc"}\n' "$((T0 - 60))" "$((T0 - 50))" > "$T/state/stamps/fail-job.json"
    # stuck-job: end null, started 20m ago (> 10m window)
    printf '{"start":%s,"end":null,"exit":null,"commit":"abc"}\n' "$((T0 - 1200))" > "$T/state/stamps/stuck-job.json"
    # never-job: first_seen 20m ago, no stamp
    printf '{"never-job": %s}\n' "$((T0 - 1200))" > "$T/state/first_seen.json"
    # file-ok: mtime 2m ago; file-late: mtime 20m ago
    touch -d "@$((T0 - 120))" "$T/hb-ok.log"
    touch -d "@$((T0 - 1200))" "$T/hb-late.log"
    # svc-down: is-active returns inactive
    printf 'inactive\n' > "$T/active.svc-down.service"

    at 0
    cs status --json
    eq 1 "$RC" "D3 status exits 1 with failing/stuck/never/late jobs"

    local states
    states=$(python3 -c '
import json, sys
data = json.loads(sys.stdin.read())
m = {j["name"]: j["state"] for j in data["jobs"]}
print(m["fail-job"], m["stuck-job"], m["never-job"], m["file-ok"], m["file-late"], m["svc-down"])
' <<<"$OUT" 2>&1 || true)
    eq "FAILING STUCK NEVER OK LATE FAILING" "$states" "D3 all six states match expected values"
}

# ---------------------------------------------------------------- D4 grouping
test_d4_grouping() {
    log_step "D4 grouping: two late jobs same owner -> 1 mail; two owners -> 2 mails"
    fresh_env d4
    cat > "$T/d4.tsv" <<'TSV'
#cfn-schedule v1 source=d4
@host desktop tag=desk
cfn-schedule-deadman	desktop	cron	*/5 * * * *	{home}/.claude/skills/cfn-schedule/cli/cfn-schedule deadman --act --quiet	michael/s/cfn-fixer	auto	stamp	-
a1	desktop	cron	*/5 * * * *	/opt/a1.sh --secret=NEVER_IN_MAIL	michael/s/owner-a	10m	stamp	-
a2	desktop	cron	*/5 * * * *	/opt/a2.sh	michael/s/owner-a	10m	stamp	-
b1	desktop	cron	*/5 * * * *	/opt/b1.sh	michael/s/owner-b	10m	stamp	-
TSV
    export CFN_SCHEDULE_FILES="$T/d4.tsv"
    mkdir -p "$T/state/stamps"
    printf '{"start":%s,"end":%s,"exit":0,"commit":"unknown"}\n' "$((T0 - 300))" "$((T0 - 300))" > "$T/state/stamps/cfn-schedule-deadman.json"
    touch -d "@$((T0 - 300))" "$T/state/stamps/cfn-schedule-deadman.ok"
    for j in a1 a2 b1; do
        printf '{"start":%s,"end":%s,"exit":0,"commit":"unknown"}\n' "$((T0 - 1200))" "$((T0 - 1200))" > "$T/state/stamps/$j.json"
        touch -d "@$((T0 - 1200))" "$T/state/stamps/$j.ok"
    done

    at 0
    cs deadman --act
    eq 1 "$RC" "D4 deadman exits 1"
    eq 2 "$(mail_count)" "D4 two owners produce exactly two mails"
    local log
    log=$(cat "$T/mail.log")
    has "$log" "TO=michael/s/owner-a" "D4 owner-a mailed once"
    has "$log" "TO=michael/s/owner-b" "D4 owner-b mailed once"
    local a_line
    a_line=$(grep 'TO=michael/s/owner-a' "$T/mail.log" || true)
    has "$a_line" "a1" "D4 owner-a mail lists a1"
    has "$a_line" "a2" "D4 owner-a mail lists a2"
    hasnt "$log" "NEVER_IN_MAIL" "D4 command text never included in mail"
}

# ---------------------------------------------------------------- D5 machine down
test_d5_machine_down() {
    log_step "D5 machine-was-down: dead-man stamp 40m old (5m interval) -> no LATE mail, one fyi"
    fresh_env d5
    cat > "$T/d5.tsv" <<'TSV'
#cfn-schedule v1 source=d5
@host desktop tag=desk
cfn-schedule-deadman	desktop	cron	*/5 * * * *	{home}/.claude/skills/cfn-schedule/cli/cfn-schedule deadman --act --quiet	michael/s/cfn-fixer	auto	stamp	-
job-x	desktop	cron	*/5 * * * *	/opt/x.sh	michael/s/owner-x	10m	stamp	-
TSV
    export CFN_SCHEDULE_FILES="$T/d5.tsv"
    mkdir -p "$T/state/stamps"
    # Both stamps from 40m ago (machine slept for 40m)
    local prev=$((T0 - 40 * MIN))
    printf '{"start":%s,"end":%s,"exit":0,"commit":"unknown"}\n' "$prev" "$prev" > "$T/state/stamps/cfn-schedule-deadman.json"
    touch -d "@$prev" "$T/state/stamps/cfn-schedule-deadman.ok"
    printf '{"start":%s,"end":%s,"exit":0,"commit":"unknown"}\n' "$prev" "$prev" > "$T/state/stamps/job-x.json"
    touch -d "@$prev" "$T/state/stamps/job-x.ok"

    at 0
    cs deadman --act
    eq 0 "$RC" "D5 machine-down resume exits 0 (clocks restarted, no alarms)"
    eq 1 "$(mail_count)" "D5 sends exactly one mail"
    local log
    log=$(cat "$T/mail.log")
    has "$log" "TO=michael/s/cfn-fixer KIND=fyi" "D5 sends fyi to deadman owner"
    hasnt "$log" "TO=michael/s/owner-x" "D5 sends no LATE mail to job-x owner"
}

# ---------------------------------------------------------------- D6 mail failure
test_d6_mail_failure() {
    log_step "D6 mail failure: exit 7, alarm not marked sent, next run retries"
    fresh_env d6
    cat > "$T/d6.tsv" <<'TSV'
#cfn-schedule v1 source=d6
@host desktop tag=desk
cfn-schedule-deadman	desktop	cron	*/5 * * * *	{home}/.claude/skills/cfn-schedule/cli/cfn-schedule deadman --act --quiet	michael/s/cfn-fixer	auto	stamp	-
job-y	desktop	cron	*/5 * * * *	/opt/y.sh	michael/s/owner-y	10m	stamp	-
TSV
    export CFN_SCHEDULE_FILES="$T/d6.tsv"
    mkdir -p "$T/state/stamps"
    printf '{"start":%s,"end":%s,"exit":0,"commit":"unknown"}\n' "$((T0 - 300))" "$((T0 - 300))" > "$T/state/stamps/cfn-schedule-deadman.json"
    touch -d "@$((T0 - 300))" "$T/state/stamps/cfn-schedule-deadman.ok"
    printf '{"start":%s,"end":%s,"exit":0,"commit":"unknown"}\n' "$((T0 - 1200))" "$((T0 - 1200))" > "$T/state/stamps/job-y.json"
    touch -d "@$((T0 - 1200))" "$T/state/stamps/job-y.ok"

    touch "$T/mail.fail"
    at 0
    cs deadman --act
    eq 7 "$RC" "D6 mail stub exit 1 gives deadman exit 7"
    eq 0 "$(mail_count)" "D6 failed mail not logged as delivered"

    rm -f "$T/mail.fail"
    at $((5 * MIN))
    cs deadman --act
    eq 1 "$RC" "D6 retry run exits 1 (alarm still active)"
    eq 1 "$(mail_count)" "D6 alarm was not marked sent, so next run retried and delivered"
}

# ---------------------------------------------------------------- H1 SessionStart hook
test_h1_sessionstart_hook() {
    log_step "H1 SessionStart dead-man check warns past 15m, silent when fresh or absent"
    fresh_env h1
    mkdir -p "$T/hookhome/.claude" "$T/state/stamps"

    local out
    # Absent stamp -> silent
    out=$(echo '{}' | HOME="$T/hookhome" CFN_SCHEDULE_STATE="$T/state" CFN_SCHEDULE_NOW="$T0" CLAUDE_PROJECT_DIR=/proj/x bash "$SELFCHECK_HOOK" 2>/dev/null)
    hasnt "$out" "cfn-schedule-deadman" "H1 silent when deadman stamp absent"

    # Fresh stamp (5m old) -> silent
    touch -d "@$((T0 - 300))" "$T/state/stamps/cfn-schedule-deadman.ok"
    out=$(echo '{}' | HOME="$T/hookhome" CFN_SCHEDULE_STATE="$T/state" CFN_SCHEDULE_NOW="$T0" CLAUDE_PROJECT_DIR=/proj/x bash "$SELFCHECK_HOOK" 2>/dev/null)
    hasnt "$out" "cfn-schedule-deadman" "H1 silent when deadman stamp is 5m old"

    # Stale stamp (20m old > 15m) -> warns
    touch -d "@$((T0 - 1200))" "$T/state/stamps/cfn-schedule-deadman.ok"
    out=$(echo '{}' | HOME="$T/hookhome" CFN_SCHEDULE_STATE="$T/state" CFN_SCHEDULE_NOW="$T0" CLAUDE_PROJECT_DIR=/proj/x bash "$SELFCHECK_HOOK" 2>/dev/null)
    has "$out" "cfn-schedule-deadman" "H1 warns when deadman stamp is >15m old"
}

# ---------------------------------------------------------------- E1 extra edge cases
test_extra_edge_cases() {
    log_step "E1 wrap=1 rendering, systemd --adopt + rollback of .d/, stamp:<path>, permissions, multi-source, desk.tsv dry install"
    fresh_env e1

    # 1. wrap=1 default for report=stamp, single-quote escaping, and multi-source + remote host skip
    cat > "$T/src-a.tsv" <<'TSV'
#cfn-schedule v1 source=src-a
@host desktop tag=desk
@host vps tag=vps ssh=vps_personal
quoted-job	desktop	cron	*/5 * * * *	/bin/sh -c 'echo hi && /opt/q.sh'	michael/me	10m	stamp	-
remote-job	vps	cron	0 3 * * *	/opt/remote.sh	michael/me	26h	stamp	-
TSV
    cat > "$T/src-b.tsv" <<'TSV'
#cfn-schedule v1 source=src-b
@host desktop tag=desk
second-job	desktop	cron	0 4 * * *	/opt/second.sh	michael/me	26h	file:/tmp/second.log	-
TSV
    export CFN_SCHEDULE_FILES="$T/src-a.tsv:$T/src-b.tsv"
    cs install --apply
    eq 0 "$RC" "E1 multi-source install exits 0"
    has "$OUT" "run on vps" "E1 remote host rows skipped with note"
    local live
    live=$(cat "$T/crontab.live")
    has "$live" "# BEGIN CFN-SCHEDULE src-a" "E1 src-a block present"
    has "$live" "# BEGIN CFN-SCHEDULE src-b" "E1 src-b block present"
    has "$live" "bin/cfn-job-run quoted-job -- /bin/sh -c '/bin/sh -c '\''echo hi && /opt/q.sh'\'''" "E1 wrap=1 escapes single quotes"
    hasnt "$live" "remote.sh" "E1 remote host job never written locally"

    # Verify backup & state file permissions (0600)
    local bak_perm
    bak_perm=$(stat -c '%a' "$T/state/backups/"*/crontab.before 2>/dev/null | head -n1 || true)
    eq "600" "$bak_perm" "E1 backup crontab.before has mode 600"
    local fs_perm
    fs_perm=$(stat -c '%a' "$T/state/first_seen.json" 2>/dev/null || true)
    eq "600" "$fs_perm" "E1 first_seen.json has mode 600"

    # 2. systemd --adopt moves unmarked unit and .service.d/ to backup, and rollback restores both
    fresh_env e2
    printf '[Unit]\nDescription=orig\n[Service]\nType=oneshot\nExecStart=/opt/orig.sh\n' > "$T/units/adopt-t.service"
    printf '[Unit]\nDescription=orig timer\n[Timer]\nOnCalendar=daily\n' > "$T/units/adopt-t.timer"
    mkdir -p "$T/units/adopt-t.service.d"
    printf '[Service]\nExecStart=\nExecStart=/opt/dropin.sh\n' > "$T/units/adopt-t.service.d/10-override.conf"
    cp "$T/units/adopt-t.service" "$T/orig.service"
    cp "$T/units/adopt-t.service.d/10-override.conf" "$T/orig.conf"

    cat > "$T/e2.tsv" <<'TSV'
#cfn-schedule v1 source=e2
@host desktop tag=desk
adopt-t	desktop	timer	OnCalendar=daily;Persistent=true	/opt/new.sh	michael/me	auto	stamp	wrap=0
TSV
    export CFN_SCHEDULE_FILES="$T/e2.tsv"
    cs install --apply --adopt
    eq 0 "$RC" "E1 systemd --adopt exits 0"
    eq "no" "$([ -d "$T/units/adopt-t.service.d" ] && echo yes || echo no)" "E1 adopted .service.d removed from active units"
    has "$(head -n1 "$T/units/adopt-t.service")" "# managed-by: cfn-schedule source=e2 row=adopt-t" "E1 adopted unit carries managed header"

    cs rollback --apply
    eq 0 "$RC" "E1 rollback of adopted unit exits 0"
    eq "$(cat "$T/orig.service")" "$(cat "$T/units/adopt-t.service")" "E1 rollback restored original unmarked service"
    eq "$(cat "$T/orig.conf")" "$(cat "$T/units/adopt-t.service.d/10-override.conf")" "E1 rollback restored .service.d override"

    # 3. stamp:<path> report type (run-registered format)
    fresh_env e3
    cat > "$T/e3.tsv" <<TSV
#cfn-schedule v1 source=e3
@host desktop tag=desk
rr-ok	desktop	cron	*/5 * * * *	/opt/rr-ok.sh	michael/me	10m	stamp:$T/rr-ok	-
rr-late	desktop	cron	*/5 * * * *	/opt/rr-late.sh	michael/me	10m	stamp:$T/rr-late	-
rr-fail	desktop	cron	*/5 * * * *	/opt/rr-fail.sh	michael/me	10m	stamp:$T/rr-fail	-
rr-stuck	desktop	cron	*/5 * * * *	/opt/rr-stuck.sh	michael/me	10m	stamp:$T/rr-stuck	-
TSV
    printf '{"start":%s,"end":%s,"exit":0,"commit":"abc"}\n' "$((T0 - 120))" "$((T0 - 100))" > "$T/rr-ok"
    printf '{"start":%s,"end":%s,"exit":0,"commit":"abc"}\n' "$((T0 - 1200))" "$((T0 - 1100))" > "$T/rr-late"
    printf '{"start":%s,"end":%s,"exit":2,"commit":"abc"}\n' "$((T0 - 120))" "$((T0 - 100))" > "$T/rr-fail"
    printf '{"start":%s,"end":null,"exit":null,"commit":"abc"}\n' "$((T0 - 1200))" > "$T/rr-stuck"

    export CFN_SCHEDULE_FILES="$T/e3.tsv"
    at 0
    cs status --json
    eq 1 "$RC" "E1 stamp:<path> status exits 1"
    local rrst
    rrst=$(python3 -c 'import json,sys; m={j["name"]:j["state"] for j in json.loads(sys.stdin.read())["jobs"]}; print(m["rr-ok"],m["rr-late"],m["rr-fail"],m["rr-stuck"])' <<<"$OUT" 2>&1 || true)
    eq "OK LATE FAILING STUCK" "$rrst" "E1 stamp:<path> evaluates OK/LATE/FAILING/STUCK accurately"

    # 4. Unreadable crontab -> exit 4; missing rollback backup -> exit 2
    fresh_env e4
    printf '#!/usr/bin/env bash\necho "permission denied" >&2\nexit 1\n' > "$T/stub/cron-bad.sh"
    chmod +x "$T/stub/cron-bad.sh"
    export CFN_SCHEDULE_CRONTAB_READ="$T/stub/cron-bad.sh"
    export CFN_SCHEDULE_FILES="$SAMPLE"
    cs inventory
    eq 4 "$RC" "E1 unreadable crontab gives inventory exit 4"
    cs install
    eq 4 "$RC" "E1 unreadable crontab gives install exit 4"
    cs rollback
    eq 2 "$RC" "E1 rollback with no backup exits 2"

    # 5. desk.tsv dry install against fixture crontab touches only cfn-desk deadman block
    fresh_env e5
    cp "$FIXTURES/crontab.desk" "$T/crontab.live"
    cp -r "$FIXTURES/units/." "$T/units/"
    export CFN_SCHEDULE_HOME="/home/masha"
    export CFN_SCHEDULE_FILES="$DESK_ROWS"
    cs install
    eq 1 "$RC" "E1 desk.tsv dry install exits 1 (pending deadman block)"
    has "$OUT" "# BEGIN CFN-SCHEDULE cfn-desk" "E1 desk.tsv dry diff adds cfn-desk block"
    has "$OUT" "cfn-schedule-deadman" "E1 desk.tsv dry diff contains cfn-schedule-deadman"
    hasnt "$OUT" "wsl-cache-janitor" "E1 desk.tsv dry diff does not render managed=0 rows"
}

# ---------------------------------------------------------------- main
test_f1_parse
test_f2_coverage
test_a1_windows
test_i1_dry_install
test_i2_apply
test_i3_conflict_adopt
test_i4_race
test_i5_systemd
test_i6_managed_and_paused
test_i7_rollback
test_w1_job_run
test_d1_deadman_dry
test_d2_deadman_act_remail_recovery
test_d3_states
test_d4_grouping
test_d5_machine_down
test_d6_mail_failure
test_h1_sessionstart_hook
test_extra_edge_cases

print_test_summary
