#!/bin/bash

# Unit tests for local auto-recovery (scripts/recover.sh), written TDD-first.
#
# Why this exists. Customer incident 2026-08-15: the app exhausted its file
# descriptors and stopped serving, but the PROCESS never exited. So the
# container stayed Running, `restart: always` never fired, `docker ps` showed it
# Up, and systemd recorded one unbroken run of broadcast.service. Every signal
# Docker exposes said healthy while the site returned nothing but 502s. It took
# 31 minutes and a human to fix, and the only thing on the box that could see
# through it was health.sh's direct Puma probe -- which reported the failure to
# a dashboard and did nothing about it.
#
# Design contract under test:
#   - probes Puma DIRECTLY (docker exec ... localhost:3000/up), because that is
#     the probe that saw the outage; Thruster answered fine throughout
#   - hysteresis: 3 consecutive failures before acting, so a deploy blip or a
#     slow boot never triggers a restart
#   - cooldown: at most one restart per 15 minutes, so a server that cannot
#     stay up gets restarted, not flapped
#   - independent of health.sh's opt-in telemetry: an install that opted out of
#     monitoring entirely still recovers itself, because recovery is local and
#     phones nobody
#   - its own kill switch (.no_auto_recovery) for operators who want to be the
#     only thing that restarts their server
#   - every recovery calls an admin-notification seam, currently a local log
#     line, so alerting can be added without touching the decision logic

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "$SCRIPT_DIR/../test_framework.sh"
source "$SCRIPT_DIR/../script_harness.sh"

setup_sandbox() {
    harness_make_sandbox
    echo "test.example.com" > "$SANDBOX_ROOT/.domain"
    echo "test-license-key" > "$SANDBOX_ROOT/.license"

    # docker: the Puma probe's status code is controlled by RECOVERY_PUMA_CODE
    # docker mock:
    #   inspect .State.Running    -> RECOVERY_CONTAINER_RUNNING (default true)
    #   inspect .State.StartedAt  -> RECOVERY_STARTED_AT (default a fixed instant)
    #   an absent container is RECOVERY_CONTAINER_RUNNING=absent: no output, exit 1
    #   exec ... curl             -> RECOVERY_PUMA_CODE (default 200)
    harness_mock docker 'case "$*" in
  *inspect*State.Running*)
    if [ "${RECOVERY_CONTAINER_RUNNING:-true}" = "absent" ]; then exit 1; fi
    printf "%s" "${RECOVERY_CONTAINER_RUNNING:-true}"
    ;;
  *inspect*State.StartedAt*)
    if [ "${RECOVERY_CONTAINER_RUNNING:-true}" = "absent" ]; then exit 1; fi
    printf "%s" "${RECOVERY_STARTED_AT:-2026-08-01T00:00:00Z}"
    ;;
  exec\ *curl*)
    printf "%s" "${RECOVERY_PUMA_CODE:-200}"
    if [ "${RECOVERY_PUMA_CODE:-200}" = "000" ]; then exit 7; fi
    ;;
esac
exit 0'
}

teardown_sandbox() {
    harness_destroy_sandbox
}

# Drives N consecutive runs with Puma answering $1.
run_probes() {
    local code="$1" times="$2" i
    for ((i = 1; i <= times; i++)); do
        sandbox_run "recover" \
            "export RECOVERY_PUMA_CODE=$code; export RECOVERY_CONTAINER_RUNNING='${CONTAINER_RUNNING:-true}'; export RECOVERY_STARTED_AT='${STARTED_AT:-2026-08-01T00:00:00Z}'" >/dev/null
    done
}

# A container we have been watching for a while: past its boot grace, so the
# ordinary three-failure threshold governs. Most tests want this, because the
# failure they model is a server that has been up for days and then breaks.
settle_container() {
    run_probes 200 12
}

restarts_logged() {
    /usr/bin/grep -c "systemctl restart broadcast" "$SANDBOX_CALLS" 2>/dev/null || true
}

# --- healthy path ----------------------------------------------------------

test_healthy_puma_never_restarts() {
    run_probes 200 5
    assert_equals "0" "$(restarts_logged)" \
        "a healthy Puma must never trigger a restart"
}

# --- hysteresis ------------------------------------------------------------

test_two_consecutive_failures_do_not_restart() {
    run_probes 000 2
    assert_equals "0" "$(restarts_logged)" \
        "two failures is a blip; restarting there would make deploys and slow boots self-inflicted outages"
}

test_third_consecutive_failure_restarts_the_service() {
    settle_container
    run_probes 000 3
    assert_equals "1" "$(restarts_logged)" \
        "three consecutive failed Puma probes is the 2026-08-15 signature and must trigger recovery"
}

# An upgrade recreates the containers and the new app migrates before Puma answers; upgrade.sh waits up
# to 15 minutes for that. A long migration looks like the outage, and a restart then (compose down,
# postgres too) would cut it (internal/REVIEW.md R8 of broadcast). Recovery stays out while the app's
# upgrade status says "restarting".
test_no_restart_while_an_upgrade_restarts() {
    settle_container
    printf '{"state":"restarting","version":"3.17.0","at":"2026-12-12T10:00:00Z"}' > "$SANDBOX_ROOT/app/triggers/upgrade-status.json"
    run_probes 000 5
    assert_equals "0" "$(restarts_logged)" "a migration of an upgrade is not an outage"
}

# A "restarting" status that an upgrade left behind long ago does not turn recovery off
test_an_old_restarting_status_does_not_stop_recovery() {
    settle_container
    printf '{"state":"restarting","version":"3.17.0","at":"2026-12-12T10:00:00Z"}' > "$SANDBOX_ROOT/app/triggers/upgrade-status.json"
    touch -t 202601010000 "$SANDBOX_ROOT/app/triggers/upgrade-status.json"
    run_probes 000 3
    assert_equals "1" "$(restarts_logged)" "recovery works again after the upgrade window"
}

# The stack may be down because the broadcast user cannot read an env file (an admin changed its
# owner). Recovery's restart must bring it back, so it puts the env files right first.
test_the_recovery_restart_works_when_an_env_file_had_the_wrong_owner() {
    harness_fake_ownership root:root
    harness_service_reads_env_files
    harness_mock id 'exit 0'
    printf 'DATABASE_PASSWORD=x\n' > "$SANDBOX_ROOT/app/.env"
    printf -- "-\tubuntu:ubuntu\t%s\t%s\n" "$SANDBOX_ROOT/app/.env" "$(ls -id "$SANDBOX_ROOT/app/.env" | awk '{ print $1 }')" >> "$SANDBOX_ROOT/.fake_owners"
    chmod 600 "$SANDBOX_ROOT/app/.env"
    settle_container
    run_probes 000 3

    assert_equals "1" "$(restarts_logged)" "the third failed probe must restart the stack"
    assert_file_not_exists "$SANDBOX_ROOT/.service_failed" "the restart must bring the service up"
    assert_equals "broadcast:broadcast 600" "$(harness_owner_and_mode "$SANDBOX_ROOT/app/.env")" "app/.env must belong to the broadcast user"
}

# --- env files the broadcast user cannot read ------------------------------
#
# broadcast.service runs Docker Compose as the broadcast user. When that user cannot read an env
# file, the service never gets a container: it stays in its restart loop (activating), or, with an
# older unit that has a start limit, it ends failed. The container guards below return early in
# both cases, so recovery puts the env files right on every tick, before them. When the files are
# right, a tick changes nothing and runs no runuser (no auth.log session every minute).

# env_file_owned_by OWNER MODE: app/.env with this owner and mode, the other two files right
env_file_owned_by() {
    harness_fake_ownership root:root
    harness_service_reads_env_files
    harness_mock id 'exit 0'
    local f
    printf 'REGISTRY=x\n' > "$SANDBOX_ROOT/.env"
    printf 'DATABASE_PASSWORD=x\n' > "$SANDBOX_ROOT/app/.env"
    printf 'POSTGRES_PASSWORD=x\n' > "$SANDBOX_ROOT/db/.env"
    for f in "$SANDBOX_ROOT" "$SANDBOX_ROOT/app" "$SANDBOX_ROOT/db" "$SANDBOX_ROOT/.env" "$SANDBOX_ROOT/db/.env"; do
        fake_owner broadcast:broadcast "$f"
    done
    /bin/chmod 600 "$SANDBOX_ROOT/.env" "$SANDBOX_ROOT/db/.env"
    fake_owner "$1" "$SANDBOX_ROOT/app/.env"
    /bin/chmod "$2" "$SANDBOX_ROOT/app/.env"
}

fake_owner() {
    printf -- "-\t%s\t%s\t%s\n" "$1" "$2" "$(ls -id "$2" | awk '{ print $1 }')" >> "$SANDBOX_ROOT/.fake_owners"
}

service_state() {
    echo "$1" > "$SANDBOX_ROOT/.service_state"
}

# One cron tick while the service has no container (it cannot start)
tick_without_container() {
    CONTAINER_RUNNING=absent run_probes 000 1
}

assert_app_env_repaired() {
    assert_equals "broadcast:broadcast 600" "$(harness_owner_and_mode "$SANDBOX_ROOT/app/.env")" "$1"
}

# What systemd's next restart (5 s later) does: it must work now
assert_the_next_start_works() {
    local rc=0 output
    output=$(sandbox_run "systemctl restart broadcast") || rc=$?
    assert_equals "0" "$rc" "$1 ($output)"
}

test_a_service_in_its_restart_loop_on_a_file_of_another_user_comes_back() {
    env_file_owned_by ubuntu:ubuntu 600
    service_state activating
    tick_without_container

    assert_app_env_repaired "the first tick must give app/.env back to the broadcast user"
    harness_assert_not_called "systemctl restart broadcast" "systemd's own restart loop brings it up; recovery must not restart it"
    harness_assert_not_called "systemctl start broadcast" "systemd's own restart loop brings it up; recovery must not start it"
    assert_the_next_start_works "the service's next restart must find a readable app/.env"
}

test_a_failed_service_on_a_file_of_a_uid_with_no_name_is_started() {
    env_file_owned_by 4242:4242 600
    service_state failed
    tick_without_container

    assert_app_env_repaired "a uid with no name is not the broadcast user"
    harness_assert_call_order "systemctl reset-failed broadcast" "systemctl start broadcast"
    assert_equals "active" "$(cat "$SANDBOX_ROOT/.service_state")" "an older unit stops retrying (failed); recovery must start it once the files are right"
    assert_file_not_exists "$SANDBOX_ROOT/.service_failed" "the start must work"
}

test_a_root_owned_file_at_mode_600_is_repaired_while_the_service_is_down() {
    env_file_owned_by root:root 600
    service_state activating
    tick_without_container

    assert_app_env_repaired "root:root 600 stops Compose as the broadcast user"
    assert_the_next_start_works "the service's next restart must find a readable app/.env"
}

# An admin who ran `systemctl stop broadcast` wants it stopped
test_a_service_an_admin_stopped_is_left_alone() {
    env_file_owned_by broadcast:broadcast 600
    service_state inactive
    local i
    for i in 1 2 3 4 5; do tick_without_container; done

    harness_assert_not_called "systemctl start" "recovery must not start a service an admin stopped"
    harness_assert_not_called "systemctl restart" "recovery must not restart a service an admin stopped"
    harness_assert_not_called "chown" "the files are right"
    harness_assert_not_called "runuser" "nothing changed, so there is nothing to check"
    assert_equals "inactive" "$(cat "$SANDBOX_ROOT/.service_state")" "the service must stay stopped"
}

test_a_service_an_admin_stopped_stays_stopped_when_a_file_is_repaired() {
    env_file_owned_by ubuntu:ubuntu 600
    service_state inactive
    tick_without_container

    assert_app_env_repaired "the file is repaired, so the admin's next start works"
    harness_assert_not_called "systemctl start" "recovery must not start a service an admin stopped"
    harness_assert_not_called "systemctl restart" "recovery must not restart a service an admin stopped"
    assert_equals "inactive" "$(cat "$SANDBOX_ROOT/.service_state")" "the service must stay stopped"
}

# Every minute: no chown, no chmod and no runuser session in auth.log when nothing changes
test_ticks_with_the_env_files_right_change_and_check_nothing() {
    env_file_owned_by broadcast:broadcast 600
    run_probes 200 5

    harness_assert_not_called "chown" "the files are right"
    harness_assert_not_called "chmod" "the files are right"
    harness_assert_not_called "runuser" "nothing changed, so there is nothing to check"
}

# The fail-safe put a file back (the broadcast user cannot read it there, for example a directory
# at mode 700): the next ticks do not try the same thing again every minute
test_a_repair_the_fail_safe_undid_is_not_tried_every_minute() {
    env_file_owned_by root:root 644
    local i
    for i in 1 2 3; do
        sandbox_run "recover" "export RECOVERY_CONTAINER_RUNNING=absent; export FAKE_RUNUSER_DENY=1" >/dev/null
    done

    assert_equals "root:root 644" "$(harness_owner_and_mode "$SANDBOX_ROOT/app/.env")" "the fail-safe keeps the previous owner and mode"
    assert_equals "1" "$(/usr/bin/grep -c '^runuser' "$SANDBOX_CALLS")" "one check, not one every minute"
    harness_assert_not_called "systemctl start" "nothing was repaired"
}

# ...but a change to a file or its directories is tried again
test_a_repair_is_tried_again_when_the_files_change() {
    env_file_owned_by root:root 644
    sandbox_run "recover" "export RECOVERY_CONTAINER_RUNNING=absent; export FAKE_RUNUSER_DENY=1" >/dev/null
    /bin/chmod 711 "$SANDBOX_ROOT/app"
    tick_without_container

    assert_app_env_repaired "a change in the directory above the file must lead to a new try"
}

test_a_success_resets_the_failure_count() {
    settle_container
    run_probes 000 2
    run_probes 200 1
    run_probes 000 2
    assert_equals "0" "$(restarts_logged)" \
        "failures must be CONSECUTIVE; an intervening success resets the count"
}

# --- flap guard ------------------------------------------------------------

test_no_second_restart_within_the_cooldown() {
    settle_container
    run_probes 000 3
    run_probes 000 3
    assert_equals "1" "$(restarts_logged)" \
        "a server that cannot stay up must be restarted once and left alone, not flapped every three minutes"
}

test_restarts_again_after_the_cooldown_expires() {
    settle_container
    run_probes 000 3
    # Age the recovery stamp past the cooldown window
    sandbox_run 'sed -i.bak "s/^last_recovery_at=.*/last_recovery_at=1/" "$BROADCAST_ROOT/.recovery_state"' >/dev/null
    run_probes 000 3
    assert_equals "2" "$(restarts_logged)" \
        "once the cooldown has passed, a still-dead server must be retried"
}

# --- independence from telemetry ------------------------------------------

test_recovery_runs_even_when_health_reporting_is_disabled() {
    touch "$SANDBOX_ROOT/.no_health_reports"
    settle_container
    run_probes 000 3
    assert_equals "1" "$(restarts_logged)" \
        "recovery is local and phones nobody, so opting out of monitoring must not opt out of coming back up"
}

# --- kill switch -----------------------------------------------------------

test_kill_switch_disables_auto_recovery() {
    touch "$SANDBOX_ROOT/.no_auto_recovery"
    run_probes 000 5
    assert_equals "0" "$(restarts_logged)" \
        "operators who want to be the only thing that restarts their server need a switch"
}

# --- admin notification seam ----------------------------------------------

test_recovery_notifies_admins_through_the_extension_point() {
    settle_container
    run_probes 000 3
    assert_file_exists "$SANDBOX_ROOT/logs/recovery.log" \
        "every recovery must leave an operator-visible record"
    assert_contains "$(cat "$SANDBOX_ROOT/logs/recovery.log")" "RECOVERY" \
        "the notification seam must record that a recovery happened, so alerting can be attached to it later"
}

test_no_notification_when_nothing_was_recovered() {
    run_probes 200 3
    if [ -s "$SANDBOX_ROOT/logs/recovery.log" ]; then
        assert_not_contains_recovery
    fi
}

assert_not_contains_recovery() {
    if /usr/bin/grep -q "RECOVERY" "$SANDBOX_ROOT/logs/recovery.log" 2>/dev/null; then
        echo "Assertion failed: a healthy run must not announce a recovery"
        TEST_FAILED=true
    fi
}

# --- overridable action ----------------------------------------------------

test_recovery_command_is_overridable() {
    settle_container
    run_probes 000 2
    sandbox_run "recover" "export RECOVERY_PUMA_CODE=000; export RECOVERY_COMMAND='docker restart app'" >/dev/null

    harness_assert_called "docker restart app" \
        "the recovery action must be overridable so it can be exercised against containers in integration tests"
    assert_equals "0" "$(restarts_logged)" \
        "the override must replace the default action, not run alongside it"
}

test_probe_target_container_is_overridable() {
    sandbox_run "recover" "export RECOVERY_PUMA_CODE=200; export RECOVERY_CONTAINER='other-app'" >/dev/null
    harness_assert_called "exec other-app curl" \
        "the probed container must be overridable so integration tests can point at a disposable container"
}

# --- container-state guard -------------------------------------------------
#
# `upgrade` runs: systemctl stop broadcast (compose down removes the
# containers) -> docker compose pull -> systemctl start broadcast. Between the
# stop and the start there is NO app container, and the image pull sits in the
# middle of it, so that window is minutes rather than seconds. A probe cannot
# reach Puma because there is nothing to reach, which is indistinguishable from
# the outage unless recovery looks at the container itself.

test_does_not_act_when_the_container_is_absent() {
    settle_container
    CONTAINER_RUNNING=absent run_probes 000 6
    assert_equals "0" "$(restarts_logged)" \
        "an absent container is an upgrade or a stop, not an outage -- restarting the service here fights the upgrade that removed it"
}

test_does_not_act_when_the_container_is_not_running() {
    settle_container
    CONTAINER_RUNNING=false run_probes 000 6
    assert_equals "0" "$(restarts_logged)" \
        "a stopped container is Docker's business; restart: always owns that case"
}

test_still_acts_when_the_container_is_running() {
    settle_container
    run_probes 000 3
    assert_equals "1" "$(restarts_logged)" \
        "the guard must not swallow the case it exists for: container Running, Puma dead"
}

# --- boot grace ------------------------------------------------------------
#
# A freshly started container is booting, not broken. Migrations run before Puma
# listens, and to a probe that only asks "is Puma answering" the two look the
# same. Measured in probes rather than seconds so it is the same unit the cron
# cadence uses (one probe per minute) and tests can exercise it without sleeping.

test_does_not_act_within_the_boot_grace_of_a_new_container() {
    settle_container
    # A new container instance: same name, new StartedAt.
    STARTED_AT=2026-08-02T00:00:00Z run_probes 000 5
    assert_equals "0" "$(restarts_logged)" \
        "five failed probes against a just-started container is a slow boot, not an outage"
}

test_acts_once_the_boot_grace_has_passed() {
    settle_container
    STARTED_AT=2026-08-02T00:00:00Z run_probes 000 12
    assert_equals "1" "$(restarts_logged)" \
        "the grace must expire; a container that is still dead long after starting is genuinely broken"
}

test_a_restarted_container_gets_a_fresh_boot_grace() {
    settle_container
    run_probes 000 3
    assert_equals "1" "$(restarts_logged)" "precondition: the first recovery fired"

    # The restart produces a new container instance. Its boot must be protected
    # again -- otherwise recovery restarts the thing it just restarted.
    STARTED_AT=2026-08-03T00:00:00Z run_probes 000 5
    assert_equals "1" "$(restarts_logged)" \
        "the container recovery just restarted must get its own boot grace"
}

# --- robustness ------------------------------------------------------------
#
# cron fires this every minute and a probe can take 10s, so ticks can overlap.
# The state file is written atomically (tmp+mv) but read-modify-write is not:
# two overlapping runs can both read failures=2, both pass the cooldown check
# against the same stale last_recovery_at, and both restart.
#
# flock and timeout are mocked rather than exercised for real: neither exists on
# macOS, and the harness stubs sleep to a no-op, so a genuine lock-contention or
# hang cannot be simulated here. Mocking them tests the decision this script
# makes, which is the part we own.

test_a_tick_does_nothing_while_another_holds_the_lock() {
    settle_container
    run_probes 000 2

    # flock -n exits non-zero when another tick already holds the lock.
    harness_mock flock 'exit 1'
    run_probes 000 3

    assert_equals "0" "$(restarts_logged)" \
        "a tick that cannot take the lock must do nothing, or two overlapping ticks double-restart"
}

test_a_tick_acts_normally_when_it_takes_the_lock() {
    settle_container
    harness_mock flock 'exit 0'
    run_probes 000 3

    assert_equals "1" "$(restarts_logged)" \
        "locking must not swallow the case recovery exists for"
}

# A wedged dockerd hangs the probe forever while cron stacks another tick every
# minute. Only the inner curl had a timeout; docker itself had none.
test_docker_calls_are_wrapped_in_a_timeout() {
    harness_mock timeout 'shift; exec "$@"'
    run_probes 200 1

    harness_assert_called "timeout" \
        "docker calls must be bounded, or one wedged dockerd hangs every future tick"
}

# "curl is missing from the image" and "Puma is dead" both surface as 000. Only
# one of them should ever trigger a restart -- otherwise a perfectly healthy box
# is restarted every 15 minutes, forever.
test_a_missing_probe_binary_never_triggers_a_restart() {
    settle_container
    # 127 = command not found, which is what docker exec returns for it.
    harness_mock docker 'case "$*" in
  *inspect*State.Running*) printf "true" ;;
  *inspect*State.StartedAt*) printf "2026-08-01T00:00:00Z" ;;
  *exec*) exit 127 ;;
esac
exit 0'
    run_probes 000 6

    assert_equals "0" "$(restarts_logged)" \
        "a missing probe binary is a broken probe, not a broken app; restarting on it loops forever on a healthy box"
}

#######################
# Runner
#######################

run_recovery_tests() {
    echo "Running Auto-Recovery Tests"
    echo "==========================="

    init_test_framework
    TEST_SETUP_FUNCTION="setup_sandbox"
    TEST_TEARDOWN_FUNCTION="teardown_sandbox"

    run_test "test_healthy_puma_never_restarts" test_healthy_puma_never_restarts
    run_test "test_two_consecutive_failures_do_not_restart" test_two_consecutive_failures_do_not_restart
    run_test "test_third_consecutive_failure_restarts_the_service" test_third_consecutive_failure_restarts_the_service
    run_test "test_no_restart_while_an_upgrade_restarts" test_no_restart_while_an_upgrade_restarts
    run_test "test_an_old_restarting_status_does_not_stop_recovery" test_an_old_restarting_status_does_not_stop_recovery
    run_test "test_the_recovery_restart_works_when_an_env_file_had_the_wrong_owner" test_the_recovery_restart_works_when_an_env_file_had_the_wrong_owner
    run_test "test_a_service_in_its_restart_loop_on_a_file_of_another_user_comes_back" test_a_service_in_its_restart_loop_on_a_file_of_another_user_comes_back
    run_test "test_a_failed_service_on_a_file_of_a_uid_with_no_name_is_started" test_a_failed_service_on_a_file_of_a_uid_with_no_name_is_started
    run_test "test_a_root_owned_file_at_mode_600_is_repaired_while_the_service_is_down" test_a_root_owned_file_at_mode_600_is_repaired_while_the_service_is_down
    run_test "test_a_service_an_admin_stopped_is_left_alone" test_a_service_an_admin_stopped_is_left_alone
    run_test "test_a_service_an_admin_stopped_stays_stopped_when_a_file_is_repaired" test_a_service_an_admin_stopped_stays_stopped_when_a_file_is_repaired
    run_test "test_ticks_with_the_env_files_right_change_and_check_nothing" test_ticks_with_the_env_files_right_change_and_check_nothing
    run_test "test_a_repair_the_fail_safe_undid_is_not_tried_every_minute" test_a_repair_the_fail_safe_undid_is_not_tried_every_minute
    run_test "test_a_repair_is_tried_again_when_the_files_change" test_a_repair_is_tried_again_when_the_files_change
    run_test "test_a_success_resets_the_failure_count" test_a_success_resets_the_failure_count
    run_test "test_no_second_restart_within_the_cooldown" test_no_second_restart_within_the_cooldown
    run_test "test_restarts_again_after_the_cooldown_expires" test_restarts_again_after_the_cooldown_expires
    run_test "test_recovery_runs_even_when_health_reporting_is_disabled" test_recovery_runs_even_when_health_reporting_is_disabled
    run_test "test_kill_switch_disables_auto_recovery" test_kill_switch_disables_auto_recovery
    run_test "test_recovery_notifies_admins_through_the_extension_point" test_recovery_notifies_admins_through_the_extension_point
    run_test "test_no_notification_when_nothing_was_recovered" test_no_notification_when_nothing_was_recovered
    run_test "test_recovery_command_is_overridable" test_recovery_command_is_overridable
    run_test "test_probe_target_container_is_overridable" test_probe_target_container_is_overridable
    run_test "test_does_not_act_when_the_container_is_absent" test_does_not_act_when_the_container_is_absent
    run_test "test_does_not_act_when_the_container_is_not_running" test_does_not_act_when_the_container_is_not_running
    run_test "test_still_acts_when_the_container_is_running" test_still_acts_when_the_container_is_running
    run_test "test_does_not_act_within_the_boot_grace_of_a_new_container" test_does_not_act_within_the_boot_grace_of_a_new_container
    run_test "test_acts_once_the_boot_grace_has_passed" test_acts_once_the_boot_grace_has_passed
    run_test "test_a_restarted_container_gets_a_fresh_boot_grace" test_a_restarted_container_gets_a_fresh_boot_grace
    run_test "test_a_tick_does_nothing_while_another_holds_the_lock" test_a_tick_does_nothing_while_another_holds_the_lock
    run_test "test_a_tick_acts_normally_when_it_takes_the_lock" test_a_tick_acts_normally_when_it_takes_the_lock
    run_test "test_docker_calls_are_wrapped_in_a_timeout" test_docker_calls_are_wrapped_in_a_timeout
    run_test "test_a_missing_probe_binary_never_triggers_a_restart" test_a_missing_probe_binary_never_triggers_a_restart

    local result
    print_test_summary
    result=$?

    cleanup_test_framework
    return $result
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    run_recovery_tests
fi
