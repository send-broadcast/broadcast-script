#!/bin/bash

# Unit tests for the upgrade request in scripts/trigger.sh (the app writes app/triggers/upgrade.txt; cron
# runs trigger every minute).
#
# The app shows a full-screen upgrade screen that polls app/triggers/upgrade-status.json. While upgrade.txt
# exists the app shows "requested". trigger must write a status of its own BEFORE it removes upgrade.txt:
# otherwise the app sees no status (or the result of an earlier upgrade) until upgrade.sh writes
# "downloading", and the screen stops (internal/REVIEW.md R1 of broadcast, 2026-12-12; 3 s in the lab).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "$SCRIPT_DIR/../test_framework.sh"
source "$SCRIPT_DIR/../script_harness.sh"

setup_sandbox() {
    harness_make_sandbox
    echo "BROADCAST_MANAGED=true" > "$SANDBOX_ROOT/app/.env"
    # broadcast.sh stub: records the status file as the upgrade starts, then exits with STUB_RC
    cat > "$SANDBOX_ROOT/broadcast.sh" <<STUB
#!/bin/bash
echo "broadcast.sh \$*" >> "$SANDBOX_CALLS"
cp "$SANDBOX_ROOT/app/triggers/upgrade-status.json" "$SANDBOX_ROOT/status-at-upgrade" 2>/dev/null
[ -f "$SANDBOX_ROOT/app/triggers/upgrade.txt" ] && touch "$SANDBOX_ROOT/request-still-there"
[ -n "\${STUB_WRITES:-}" ] && printf '%s' "\$STUB_WRITES" > "$SANDBOX_ROOT/app/triggers/upgrade-status.json"
exit "\${STUB_RC:-0}"
STUB
    chmod +x "$SANDBOX_ROOT/broadcast.sh"
}

teardown_sandbox() {
    harness_destroy_sandbox
}

status_file() {
    cat "$SANDBOX_ROOT/app/triggers/upgrade-status.json" 2>/dev/null
}

test_trigger_reports_the_request_before_it_takes_upgrade_txt() {
    # The result of an earlier upgrade is still there
    printf '{"state":"done","version":"3.16.1","at":"2026-12-12T10:00:00Z"}' > "$SANDBOX_ROOT/app/triggers/upgrade-status.json"
    printf '3.17.0' > "$SANDBOX_ROOT/app/triggers/upgrade.txt"

    sandbox_run "trigger" >/dev/null

    harness_assert_called "broadcast.sh upgrade --automated 3.17.0" "the upgrade runs"
    assert_contains "$(cat "$SANDBOX_ROOT/status-at-upgrade" 2>/dev/null)" '"state":"queued"' \
        "the app sees the request while the upgrade starts, not the old result"
    assert_contains "$(cat "$SANDBOX_ROOT/status-at-upgrade" 2>/dev/null)" '"version":"3.17.0"' "with the version"
    assert_file_not_exists "$SANDBOX_ROOT/request-still-there" "upgrade.txt is taken before the upgrade runs"
}

test_trigger_reports_a_failure_when_the_upgrade_stops_before_it_reports() {
    printf '3.17.0' > "$SANDBOX_ROOT/app/triggers/upgrade.txt"

    sandbox_run "trigger" "export STUB_RC=1" >/dev/null || true

    assert_contains "$(status_file)" '"state":"failed"' \
        "a script update that fails leaves no 'requested' screen for 30 minutes"
}

test_trigger_keeps_the_status_that_the_upgrade_wrote() {
    printf '3.17.0' > "$SANDBOX_ROOT/app/triggers/upgrade.txt"

    sandbox_run "trigger" \
        "export STUB_WRITES='{\"state\":\"deferred\",\"version\":\"3.17.0\",\"jobs\":1,\"sending\":0,\"at\":\"2026-12-12T10:00:00Z\"}'" >/dev/null

    assert_contains "$(status_file)" '"state":"deferred"' "a deferral is what the app shows"
}

test_trigger_keeps_a_failure_that_the_upgrade_wrote() {
    printf '3.17.0' > "$SANDBOX_ROOT/app/triggers/upgrade.txt"

    sandbox_run "trigger" \
        "export STUB_RC=1; export STUB_WRITES='{\"state\":\"failed\",\"version\":\"3.17.0\",\"at\":\"2026-12-12T10:00:00Z\"}'" >/dev/null || true

    assert_contains "$(status_file)" '"state":"failed"' "the fail-safe's own report stays"
}

# A second request during an upgrade (another tab, another admin) must wait: two upgrades side by side
# pull, recreate and roll back over each other (REVIEW R2).
test_trigger_waits_while_another_upgrade_runs() {
    printf '{"state":"downloading","version":"3.17.0","at":"2026-12-12T10:00:00Z"}' > "$SANDBOX_ROOT/app/triggers/upgrade-status.json"
    printf '3.17.1' > "$SANDBOX_ROOT/app/triggers/upgrade.txt"
    harness_mock flock 'exit 1'   # the lock is held

    sandbox_run "trigger" >/dev/null

    harness_assert_not_called "broadcast.sh upgrade" "no second upgrade beside the first"
    assert_file_exists "$SANDBOX_ROOT/app/triggers/upgrade.txt" "the request waits for the next minute"
    assert_contains "$(status_file)" '"state":"downloading"' "the running upgrade's status is not overwritten"
}

test_trigger_takes_the_lock_for_an_upgrade() {
    printf '3.17.0' > "$SANDBOX_ROOT/app/triggers/upgrade.txt"
    harness_mock flock 'echo "flock $*" >> "$BROADCAST_CALLS"; exit 0'

    sandbox_run "trigger" "export BROADCAST_CALLS='$SANDBOX_CALLS'" >/dev/null

    harness_assert_call_order "flock -n" "broadcast.sh upgrade"
}

run_trigger_tests() {
    echo "Running Trigger Tests"
    echo "====================="

    init_test_framework

    TEST_SETUP_FUNCTION="setup_sandbox"
    TEST_TEARDOWN_FUNCTION="teardown_sandbox"

    run_test "test_trigger_reports_the_request_before_it_takes_upgrade_txt" test_trigger_reports_the_request_before_it_takes_upgrade_txt
    run_test "test_trigger_reports_a_failure_when_the_upgrade_stops_before_it_reports" test_trigger_reports_a_failure_when_the_upgrade_stops_before_it_reports
    run_test "test_trigger_keeps_the_status_that_the_upgrade_wrote" test_trigger_keeps_the_status_that_the_upgrade_wrote
    run_test "test_trigger_keeps_a_failure_that_the_upgrade_wrote" test_trigger_keeps_a_failure_that_the_upgrade_wrote
    run_test "test_trigger_waits_while_another_upgrade_runs" test_trigger_waits_while_another_upgrade_runs
    run_test "test_trigger_takes_the_lock_for_an_upgrade" test_trigger_takes_the_lock_for_an_upgrade

    local result
    print_test_summary
    result=$?

    cleanup_test_framework
    return $result
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    run_trigger_tests
fi
