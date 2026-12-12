#!/bin/bash

# Unit tests for the real upgrade/downgrade continuation logic in
# scripts/upgrade.sh and scripts/downgrade.sh: the _upgrade_continue /
# _downgrade_continue functions that run after the re-exec, plus downgrade's
# input validation. External commands are shimmed and logged by the sandbox
# harness; file operations (service unit installs, .env edits, .image
# writes, version history) are real.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "$SCRIPT_DIR/../test_framework.sh"
source "$SCRIPT_DIR/../script_harness.sh"

setup_sandbox() {
    harness_make_sandbox
    echo "2.0.0" > "$SANDBOX_ROOT/.current_version"
    touch "$SANDBOX_ROOT/app/.env"

    # crontab: -l prints the stored crontab, - installs from stdin (buffered
    # through a temp file to avoid racing the -l in the same pipeline)
    harness_mock crontab 'case "${1:-}" in
  -l) cat "$BROADCAST_ROOT/crontab.txt" 2>/dev/null || exit 1 ;;
  -) cat > "$BROADCAST_ROOT/crontab.txt.tmp" && mv "$BROADCAST_ROOT/crontab.txt.tmp" "$BROADCAST_ROOT/crontab.txt" ;;
esac
exit 0'
}

teardown_sandbox() {
    harness_destroy_sandbox
}

# --- downgrade input validation ------------------------------------------

test_downgrade_requires_a_version() {
    local rc=0
    sandbox_run 'downgrade ""' >/dev/null || rc=$?
    assert_not_equals "0" "$rc" "downgrade without a version must fail"
    harness_assert_not_called "systemctl" "services must not be touched on a rejected downgrade"
}

test_downgrade_rejects_invalid_version_format() {
    local rc=0 output
    output=$(sandbox_run 'downgrade "v1.2.3"') || rc=$?
    assert_not_equals "0" "$rc" "downgrade with a non-semver version must fail"
    assert_contains "$output" "Invalid version format" "the rejection should be explained"
    harness_assert_not_called "systemctl" "services must not be touched on a rejected downgrade"
}

# The script update (git pull) must run BEFORE the stop: a git failure —
# dirty tree from a hand-edited compose file (the 2026-08-04 firstborngroup
# incident), unreachable GitHub — must never take the site down.
test_downgrade_updates_before_stopping() {
    harness_stub_broadcast_sh
    local rc=0
    sandbox_run "downgrade 1.5.0" >/dev/null || rc=$?
    assert_equals "0" "$rc" "a valid downgrade should proceed"

    harness_assert_call_order \
        "broadcast.sh update" \
        "systemctl stop broadcast" \
        "broadcast.sh _downgrade_continue 1.5.0"
}

# --- _upgrade_continue ----------------------------------------------------

test_upgrade_continue_full_sequence_with_version() {
    local rc=0
    sandbox_run "_upgrade_continue 2.5.0" >/dev/null || rc=$?
    assert_equals "0" "$rc" "_upgrade_continue should succeed"

    # Image and version state written for the requested version
    assert_contains "$(cat "$SANDBOX_ROOT/.image")" ":2.5.0" ".image should pin the requested tag"
    assert_equals "2.5.0" "$(cat "$SANDBOX_ROOT/.current_version")" \
        ".current_version should track the new version"

    # The service runs during the whole upgrade: pull as the broadcast user, then recreate every
    # service but postgres on the new image, then the deferred cleanup
    harness_assert_call_order \
        "docker compose pull" \
        "docker compose up -d --no-deps" \
        "systemctl start broadcast-post-upgrade-cleanup.service --no-block"
    harness_assert_called "grep -vx postgres" "postgres must keep running: it is not recreated"
    harness_assert_not_called "systemctl stop broadcast" "an upgrade must never stop the service"

    # Audit trail records the transition
    assert_contains "$(cat "$SANDBOX_ROOT/.version_history")" "upgrade | 2.0.0 | 2.5.0" \
        "version history should record from/to versions"
}

test_upgrade_continue_defaults_to_beta_on_the_beta_branch() {
    # /opt/broadcast is a checkout of the beta branch
    harness_mock git 'case "$*" in *symbolic-ref*) echo beta ;; esac; exit 0'
    sandbox_run "_upgrade_continue" >/dev/null
    assert_contains "$(cat "$SANDBOX_ROOT/.image")" ":beta" "no version on a beta server should mean :beta, never back to latest (2.x)"
}

test_upgrade_continue_defaults_to_latest() {
    sandbox_run "_upgrade_continue" >/dev/null

    assert_contains "$(cat "$SANDBOX_ROOT/.image")" ":latest" "no version should mean :latest"
    assert_contains "$(cat "$SANDBOX_ROOT/.version_history")" "upgrade | 2.0.0 | latest" \
        "history should record the latest upgrade"
}

test_upgrade_continue_installs_cleanup_service_when_missing() {
    local output
    output=$(sandbox_run "_upgrade_continue 2.5.0")

    assert_contains "$output" "Installing post-upgrade Docker image cleanup service" \
        "a missing cleanup service should be installed"
    assert_file_exists "$SANDBOX_ROOT/etc/systemd/system/broadcast-post-upgrade-cleanup.service" \
        "the unit file should be copied into systemd"
    harness_assert_called "systemctl daemon-reload" "systemd must reload after the unit install"
}

test_upgrade_continue_skips_cleanup_service_when_present() {
    touch "$SANDBOX_ROOT/etc/systemd/system/broadcast-post-upgrade-cleanup.service"

    local output
    output=$(sandbox_run "_upgrade_continue 2.5.0")

    if [[ "$output" == *"Installing post-upgrade Docker image cleanup service"* ]]; then
        assert_equals "skip install" "reinstalled" \
            "an existing cleanup service must not be reinstalled"
    fi
}

test_upgrade_continue_installs_logs_watcher_when_not_enabled() {
    local output
    output=$(sandbox_run "_upgrade_continue 2.5.0" 'export SYSTEMCTL_IS_ENABLED_RC=1')

    assert_contains "$output" "Installing log streaming trigger watcher" \
        "a disabled watcher should be installed"
    assert_file_exists "$SANDBOX_ROOT/etc/systemd/system/broadcast-logs-watcher.service" \
        "the watcher unit file should be copied into systemd"
    harness_assert_call_order \
        "systemctl enable broadcast-logs-watcher" \
        "systemctl start broadcast-logs-watcher"
}

test_upgrade_continue_restarts_logs_watcher_to_pick_up_new_scripts() {
    sandbox_run "_upgrade_continue 2.5.0" >/dev/null
    harness_assert_called "systemctl restart broadcast-logs-watcher" \
        "the watcher must restart so updated scripts take effect"
}

test_upgrade_continue_adds_encryption_keys_when_missing() {
    sandbox_run "_upgrade_continue 2.5.0" >/dev/null

    local count
    count=$(/usr/bin/grep -c "ACTIVE_RECORD_ENCRYPTION" "$SANDBOX_ROOT/app/.env")
    assert_equals "3" "$count" "all three encryption keys should be added"
}

test_upgrade_continue_fills_empty_encryption_keys() {
    echo "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY=" >> "$SANDBOX_ROOT/app/.env"

    sandbox_run "_upgrade_continue 2.5.0" >/dev/null

    assert_equals "1" "$(/usr/bin/grep -cE "^ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY=[0-9a-f]{32}$" "$SANDBOX_ROOT/app/.env")" \
        "an empty encryption key must get a value"
    assert_equals "3" "$(/usr/bin/grep -c "ACTIVE_RECORD_ENCRYPTION" "$SANDBOX_ROOT/app/.env")" \
        "all three keys, no duplicates"
}

test_upgrade_continue_preserves_existing_encryption_keys() {
    cat >> "$SANDBOX_ROOT/app/.env" <<'ENV'
ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY=preexisting-primary
ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY=preexisting-det
ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT=preexisting-salt
ENV

    sandbox_run "_upgrade_continue 2.5.0" >/dev/null

    local count
    count=$(/usr/bin/grep -c "ACTIVE_RECORD_ENCRYPTION" "$SANDBOX_ROOT/app/.env")
    assert_equals "3" "$count" "existing keys must not be duplicated"
    assert_contains "$(cat "$SANDBOX_ROOT/app/.env")" "preexisting-primary" \
        "existing key values must survive an upgrade untouched"
}

test_upgrade_continue_adds_health_cron_for_older_installs() {
    # Existing installs pull new script FILES via the daily update, but
    # nothing adds new cron ENTRIES on their machines — the upgrade path
    # must backfill the health-reporting cron (same pattern as the
    # logs-watcher install for upgrades from older versions).
    echo "* * * * * $SANDBOX_ROOT/broadcast.sh monitor" > "$SANDBOX_ROOT/crontab.txt"

    sandbox_run "_upgrade_continue 2.5.0" >/dev/null
    sandbox_run "_upgrade_continue 2.5.0" >/dev/null

    local count
    count=$(/usr/bin/grep -c "broadcast.sh health" "$SANDBOX_ROOT/crontab.txt")
    assert_equals "1" "$count" \
        "the health cron entry must be added exactly once across upgrades"
    assert_contains "$(cat "$SANDBOX_ROOT/crontab.txt")" "broadcast.sh monitor" \
        "existing cron entries must survive"
}

test_upgrade_continue_adds_recover_cron_for_older_installs() {
    # Auto-recovery is worthless if it is never scheduled. install.sh and fix
    # add the cron entry, but fix is a manual support command -- so without
    # this the customer whose outage motivated recover.sh would upgrade and
    # still have nothing restarting their server.
    echo "* * * * * $SANDBOX_ROOT/broadcast.sh monitor" > "$SANDBOX_ROOT/crontab.txt"

    sandbox_run "_upgrade_continue 2.5.0" >/dev/null
    sandbox_run "_upgrade_continue 2.5.0" >/dev/null

    local count
    count=$(/usr/bin/grep -c "broadcast.sh recover" "$SANDBOX_ROOT/crontab.txt")
    assert_equals "1" "$count" \
        "the recover cron entry must be added exactly once across upgrades"
    assert_contains "$(cat "$SANDBOX_ROOT/crontab.txt")" "broadcast.sh monitor" \
        "existing cron entries must survive"
}

test_upgrade_continue_refreshes_stale_broadcast_unit() {
    # The unit file is written once at install; existing servers kept the
    # pre-incident template (no RestartSec / StartLimitIntervalSec /
    # network-online ordering) forever because no path rewrote it. The
    # upgrade path is the delivery vehicle for unit fixes.
    cat > "$SANDBOX_ROOT/etc/systemd/system/broadcast.service" <<'STALE'
[Unit]
Description=Broadcast
Requires=docker.service
After=docker.service

[Service]
Type=simple
ExecStart=/bin/bash -c "docker compose up"
Restart=always
User=broadcast

[Install]
WantedBy=multi-user.target
STALE

    sandbox_run "_upgrade_continue 2.5.0" >/dev/null

    local unit
    unit=$(cat "$SANDBOX_ROOT/etc/systemd/system/broadcast.service")
    assert_contains "$unit" "StartLimitIntervalSec=0" \
        "upgrade must rewrite a stale broadcast.service unit"
    assert_contains "$unit" "RestartSec=" \
        "the refreshed unit must space out restart attempts"

    # The reload must land before the service is started with the new unit
    harness_assert_call_order \
        "systemctl daemon-reload" \
        "systemctl start broadcast"
}

test_upgrade_continue_leaves_current_broadcast_unit_alone() {
    sandbox_run "create_broadcast_service" >/dev/null
    local before
    before=$(cat "$SANDBOX_ROOT/etc/systemd/system/broadcast.service")

    local output
    output=$(sandbox_run "_upgrade_continue 2.5.0")

    assert_equals "$before" "$(cat "$SANDBOX_ROOT/etc/systemd/system/broadcast.service")" \
        "an already-current unit must survive an upgrade byte-identical"
    if [[ "$output" == *"broadcast.service unit refreshed"* ]]; then
        assert_equals "no refresh message" "refresh message printed" \
            "upgrade must not claim to refresh a unit that was already current"
    fi
}

# --- _downgrade_continue --------------------------------------------------

test_downgrade_continue_full_sequence() {
    local rc=0
    sandbox_run "_downgrade_continue 1.5.0" >/dev/null || rc=$?
    assert_equals "0" "$rc" "_downgrade_continue should succeed"

    assert_contains "$(cat "$SANDBOX_ROOT/.image")" ":1.5.0" ".image should pin the target tag"
    assert_equals "1.5.0" "$(cat "$SANDBOX_ROOT/.current_version")" \
        ".current_version should track the downgraded version"

    harness_assert_call_order \
        "docker image prune -f" \
        "su - broadcast" \
        "systemctl start broadcast"

    assert_contains "$(cat "$SANDBOX_ROOT/.version_history")" "downgrade | 2.0.0 | 1.5.0" \
        "version history should record the downgrade"
}

# --- update: dirty-tree protection -----------------------------------------
# 2026-08-04 (firstborngroup): a hand-edited docker-compose.yml made every
# nightly `git pull` fail silently for weeks and killed the upgrade. update
# must detect local modifications BEFORE pulling and say what to do instead.

test_update_refuses_a_dirty_tree_with_guidance() {
    harness_mock git 'case "$*" in
  *"status --porcelain"*) echo " M docker-compose.yml" ;;
esac
exit 0'

    local rc=0 output
    output=$(sandbox_run "update") || rc=$?
    assert_not_equals "0" "$rc" "update must refuse to pull over local modifications"
    assert_contains "$output" "docker-compose.yml" "the modified file must be named"
    assert_contains "$output" "docker-compose.override.yml" \
        "the supported customization path must be pointed at"
    harness_assert_not_called "git pull" "the pull must not be attempted on a dirty tree"
}

test_update_pulls_on_a_clean_tree() {
    local rc=0
    sandbox_run "update" >/dev/null || rc=$?
    assert_equals "0" "$rc" "update should succeed on a clean tree"
    harness_assert_called "git pull" "a clean tree must be pulled"
}

# --- fail-safe: a failed upgrade/downgrade must leave the old version up ---
# The stop->start window: broadcast.sh runs under `set -e`, so any failure
# after `systemctl stop broadcast` and before the final start used to leave
# the service STOPPED (customer outage, 2026-08-04; smoke Phase 7b). These
# tests pin the fail-safe trap: report failure, roll the image pin back,
# start the previous version on the way out.

# The service is stopped when the upgrade() of an OLDER script (it stopped the service) re-execs
# into this _upgrade_continue: the first upgrade after a script update on the same day.
test_upgrade_continue_failsafe_starts_a_stopped_service_on_pull_failure() {
    harness_mock su 'exit 1'   # the explicit `docker compose pull` step fails

    local rc=0
    sandbox_run "_upgrade_continue 2.5.0" "export SYSTEMCTL_IS_ACTIVE_RC=3" >/dev/null || rc=$?
    assert_not_equals "0" "$rc" "a failed upgrade must still exit nonzero"

    harness_assert_called "systemctl start broadcast" \
        "fail-safe must start the service after a mid-window failure"
    assert_contains "$(cat "$SANDBOX_ROOT/.image")" ":2.0.0" \
        ".image must be rolled back to the pre-upgrade version"
    assert_equals "2.0.0" "$(cat "$SANDBOX_ROOT/.current_version")" \
        ".current_version must be rolled back to the pre-upgrade version"
}

# The normal case: the service runs and the download fails. Nothing that serves has changed yet: the
# fail-safe leaves the containers alone and the pin files as they were, byte for byte (REVIEW R6).
test_upgrade_continue_failsafe_leaves_a_serving_stack_alone_on_pull_failure() {
    printf 'DOCKER_IMAGE=registry.example/custom:2.0.0\nTARGETARCH=arm64\n' > "$SANDBOX_ROOT/.image"
    harness_mock su 'case "$*" in *"compose pull"*) exit 1 ;; esac; exit 0'

    local rc=0
    sandbox_run "_upgrade_continue 2.5.0" >/dev/null || rc=$?
    assert_not_equals "0" "$rc" "a failed upgrade must still exit nonzero"

    assert_equals "$(printf 'DOCKER_IMAGE=registry.example/custom:2.0.0\nTARGETARCH=arm64')" "$(cat "$SANDBOX_ROOT/.image")" \
        ".image must be the file it was, byte for byte"
    assert_equals "2.0.0" "$(cat "$SANDBOX_ROOT/.current_version")" ".current_version must not change"
    harness_assert_not_called "docker compose up -d --no-deps" "the serving containers must not be recreated"
    assert_equals "0" "$(/usr/bin/grep -c "^systemctl restart broadcast$" "$SANDBOX_CALLS")" "the stack must not be restarted"
    harness_assert_not_called "systemctl stop broadcast" "the fail-safe must not stop the stack"
    assert_contains "$(cat "$SANDBOX_ROOT/app/triggers/upgrade-status.json")" '"state":"failed"' "the app is told"
}

# No .current_version (an old or hand-made install): the previous version is unknown. The fail-safe must
# still not touch a stack that serves (REVIEW R6: it recreated on the new, missing image, then ran a
# restart that took the whole stack down).
test_upgrade_continue_failsafe_with_an_unknown_version_leaves_a_serving_stack_alone() {
    rm -f "$SANDBOX_ROOT/.current_version"
    printf 'DOCKER_IMAGE=registry.example/custom:2.0.0\n' > "$SANDBOX_ROOT/.image"
    harness_mock su 'case "$*" in *"compose pull"*) exit 1 ;; esac; exit 0'

    sandbox_run "_upgrade_continue 2.5.0" >/dev/null || true

    assert_contains "$(cat "$SANDBOX_ROOT/.image")" "custom:2.0.0" ".image must not point at the new image"
    assert_file_not_exists "$SANDBOX_ROOT/.current_version" ".current_version stays absent"
    harness_assert_not_called "docker compose up -d --no-deps" "no recreate"
    assert_equals "0" "$(/usr/bin/grep -c "^systemctl restart broadcast$" "$SANDBOX_CALLS")" "no restart"
}

# The recreate on the new image fails. The fail-safe puts the previous pin back (byte for byte) and
# recreates on it; when that fails too, a restart of the whole service brings the previous version back.
test_upgrade_continue_failsafe_restores_and_restarts_when_the_recreate_fails() {
    printf 'DOCKER_IMAGE=registry.example/custom:2.0.0\n' > "$SANDBOX_ROOT/.image"
    harness_mock su 'case "$*" in *"up -d --no-deps"*) exit 1 ;; esac; exit 0'

    local rc=0
    sandbox_run "_upgrade_continue 2.5.0" >/dev/null || rc=$?
    assert_not_equals "0" "$rc" "a failed upgrade must still exit nonzero"

    assert_equals "DOCKER_IMAGE=registry.example/custom:2.0.0" "$(cat "$SANDBOX_ROOT/.image")" \
        ".image must be the previous file again"
    assert_equals "2.0.0" "$(cat "$SANDBOX_ROOT/.current_version")" ".current_version must be the previous version"
    assert_equals "2" "$(/usr/bin/grep -c "docker compose up -d --no-deps" "$SANDBOX_CALLS")" \
        "the new image, then the previous one"
    harness_assert_call_order \
        "docker compose up -d --no-deps" \
        "systemctl restart broadcast"
}

test_upgrade_continue_recreates_the_containers_exactly_once_on_success() {
    sandbox_run "_upgrade_continue 2.5.0" >/dev/null

    assert_equals "1" "$(/usr/bin/grep -c "docker compose up -d --no-deps" "$SANDBOX_CALLS")" \
        "the fail-safe must be disarmed on success: no second recreate from the trap"
    assert_equals "0" "$(/usr/bin/grep -c "^systemctl start broadcast$" "$SANDBOX_CALLS")" \
        "a running service is not started again"
}

# A reinstall (the same version) must restart the containers, as the stop/start before 3.17 did: a
# plain `compose up -d` keeps a container whose image did not change (3.17.0 QA, lab: "took 1 s")
test_upgrade_continue_recreates_the_containers_even_with_the_same_image() {
    sandbox_run "_upgrade_continue 2.0.0" >/dev/null

    harness_assert_called "docker compose up -d --no-deps --force-recreate" \
        "the containers are recreated even when the image is the same"
}

test_upgrade_continue_starts_a_stopped_service_exactly_once_on_success() {
    sandbox_run "_upgrade_continue 2.5.0" "export SYSTEMCTL_IS_ACTIVE_RC=3" >/dev/null

    assert_equals "1" "$(/usr/bin/grep -c "^systemctl start broadcast$" "$SANDBOX_CALLS")" \
        "a stopped service is started once; the fail-safe is disarmed on success"
    harness_assert_not_called "docker compose up -d --no-deps" \
        "a stopped stack has no postgres to keep: the whole service starts"
}

# The scripts update first (a failed git pull changes nothing), then the process re-execs into the
# UPDATED script at once, so the new _upgrade_continue does the whole upgrade. Nothing stops.
test_upgrade_updates_then_continues_in_the_new_script_without_a_stop() {
    harness_stub_broadcast_sh
    local rc=0
    sandbox_run "upgrade" >/dev/null || rc=$?
    assert_equals "0" "$rc" "upgrade should proceed"

    harness_assert_call_order \
        "broadcast.sh update" \
        "broadcast.sh _upgrade_continue"
    harness_assert_not_called "systemctl stop broadcast" "an upgrade must never stop the service"
    harness_assert_not_called "docker compose pull" \
        "the download belongs to the new script (_upgrade_continue), not the old process"
}

# The re-check before the recreate defers only an automated run, and --force skips it: the flags must
# reach the new script
test_upgrade_passes_its_flags_to_the_new_script() {
    harness_stub_broadcast_sh
    sandbox_run "upgrade --automated 2.5.0" >/dev/null || true
    harness_assert_called "broadcast.sh _upgrade_continue 2.5.0 --automated" "an automated run stays automated"

    : > "$SANDBOX_CALLS"
    sandbox_run "upgrade --force 2.5.0" >/dev/null || true
    harness_assert_called "broadcast.sh _upgrade_continue 2.5.0 --force" "--force reaches the new script"
}

test_upgrade_update_failure_never_touches_the_service() {
    # Stub broadcast.sh so the `update` dispatch fails — a dirty tree or
    # unreachable GitHub. Since the update now precedes the stop, the
    # failure must abort the upgrade with the service NEVER stopped.
    cat > "$SANDBOX_ROOT/broadcast.sh" <<STUB
#!/bin/bash
echo "broadcast.sh \$*" >> "$SANDBOX_CALLS"
[ "\${1:-}" = "update" ] && exit 1
exit 0
STUB
    chmod +x "$SANDBOX_ROOT/broadcast.sh"

    local rc=0
    sandbox_run "upgrade" >/dev/null || rc=$?
    assert_not_equals "0" "$rc" "upgrade must fail when the script update fails"

    harness_assert_not_called "systemctl stop broadcast" \
        "a failed script update must abort BEFORE the service is stopped"
}

test_downgrade_continue_failsafe_restarts_service_on_pull_failure() {
    harness_mock su 'exit 1'

    # A downgrade stops the service first, so the fail-safe finds it stopped
    local rc=0
    sandbox_run "_downgrade_continue 1.5.0" "export SYSTEMCTL_IS_ACTIVE_RC=3" >/dev/null || rc=$?
    assert_not_equals "0" "$rc" "a failed downgrade must still exit nonzero"

    harness_assert_called "systemctl start broadcast" \
        "fail-safe must start the service after a mid-window failure"
    assert_contains "$(cat "$SANDBOX_ROOT/.image")" ":2.0.0" \
        ".image must be rolled back to the pre-downgrade version"
    assert_equals "2.0.0" "$(cat "$SANDBOX_ROOT/.current_version")" \
        ".current_version must be rolled back to the pre-downgrade version"
}

# --- the upgrade status for the app's status bar (app: UpgradeStatus) -----

# Records the status file at each su call: the pull, then the recreate
status_recording_su() {
    harness_mock su 'f="$BROADCAST_ROOT/app/triggers/upgrade-status.json"
case "$*" in
  *"compose pull"*) cp "$f" "$BROADCAST_ROOT/status-at-pull" 2>/dev/null ;;
  *"up -d --no-deps"*) cp "$f" "$BROADCAST_ROOT/status-at-recreate" 2>/dev/null ;;
esac
exit 0'
}

test_upgrade_continue_reports_each_step_to_the_app() {
    status_recording_su
    sandbox_run "_upgrade_continue 2.5.0" >/dev/null

    assert_contains "$(cat "$SANDBOX_ROOT/status-at-pull" 2>/dev/null)" '"state":"downloading"' \
        "the download is reported while it runs"
    assert_contains "$(cat "$SANDBOX_ROOT/status-at-recreate" 2>/dev/null)" '"state":"restarting"' \
        "the restart is reported before the containers go"
    local final
    final=$(cat "$SANDBOX_ROOT/app/triggers/upgrade-status.json" 2>/dev/null)
    assert_contains "$final" '"state":"done"' "the end is reported"
    assert_contains "$final" '"version":"2.5.0"' "with the new version"
    assert_contains "$final" '"from":"2.0.0"' "and the previous version"
    assert_contains "$final" '"seconds":' "and how long it took"
    assert_contains "$final" '"at":"' "with the time, so the app can drop an old status"
    assert_not_contains "$(ls "$SANDBOX_ROOT/app/triggers")" "tmp" "the file is written whole (temp file + mv)"
}

test_upgrade_continue_reports_a_failure_to_the_app() {
    harness_mock su 'case "$*" in *"compose pull"*) exit 1 ;; esac; exit 0'
    sandbox_run "_upgrade_continue 2.5.0" >/dev/null || true

    assert_contains "$(cat "$SANDBOX_ROOT/app/triggers/upgrade-status.json" 2>/dev/null)" '"state":"failed"' \
        "the app must see that the upgrade did not complete"
}

# The app marks the step that failed: a failed download is not a failed restart (3.17.0 QA: the screen
# showed "Restart and update the database" in red after a download that failed)
test_upgrade_continue_reports_which_step_failed() {
    harness_mock su 'case "$*" in *"compose pull"*) exit 1 ;; esac; exit 0'
    sandbox_run "_upgrade_continue 2.5.0" >/dev/null || true
    assert_contains "$(cat "$SANDBOX_ROOT/app/triggers/upgrade-status.json")" '"step":"downloading"' "the download failed"

    harness_mock su 'case "$*" in *"up -d --no-deps"*) exit 1 ;; esac; exit 0'
    sandbox_run "_upgrade_continue 2.5.0" >/dev/null || true
    assert_contains "$(cat "$SANDBOX_ROOT/app/triggers/upgrade-status.json")" '"step":"restarting"' "the restart failed"
}

# "done" means Broadcast answers again: the new app runs its migrations and boots after the
# recreate, and the bar says "restarting" until then (VM: compose up returned in 2 s, Puma answered
# 26 s later).
test_upgrade_continue_reports_done_only_when_the_app_answers() {
    # Puma answers /up on the third try
    harness_mock docker 'case "$*" in
  *"exec app curl"*) n=$(cat "$BROADCAST_ROOT/up-tries" 2>/dev/null || echo 0); n=$((n + 1)); echo $n > "$BROADCAST_ROOT/up-tries"
                     [ "$n" -ge 3 ] && exit 0; exit 7 ;;
esac
exit 0'
    local rc=0
    sandbox_run "_upgrade_continue 2.5.0" >/dev/null || rc=$?

    assert_equals "0" "$rc" "the upgrade succeeds"
    assert_equals "3" "$(cat "$SANDBOX_ROOT/up-tries")" "the upgrade waits until /up answers"
    assert_contains "$(cat "$SANDBOX_ROOT/app/triggers/upgrade-status.json")" '"state":"done"'
}

# A long migration can outlast the wait. The upgrade is not rolled back then (the database may be
# half migrated). The app is told ("slow": its screen gives the diagnose hint and a way back), the
# script does not say "completed successfully", and the previous image stays for a downgrade (REVIEW R4).
test_upgrade_continue_reports_slow_when_the_app_does_not_answer() {
    harness_mock docker 'case "$*" in *"exec app curl"*) exit 7 ;; esac; exit 0'
    local rc=0 output
    output=$(sandbox_run "_upgrade_continue 2.5.0" "export BROADCAST_UPGRADE_UP_WAIT=6") || rc=$?

    assert_equals "0" "$rc" "the new version is installed: no fail-safe rollback"
    assert_contains "$(cat "$SANDBOX_ROOT/app/triggers/upgrade-status.json")" '"state":"slow"'
    assert_contains "$output" "diagnose" "the operator is told what to run"
    assert_not_contains "$output" "completed successfully" "it is not reported as a success"
    harness_assert_not_called "broadcast-post-upgrade-cleanup" "the previous image is kept"
    assert_equals "0" "$(/usr/bin/grep -c "^systemctl restart broadcast$" "$SANDBOX_CALLS")" "no fail-safe restart"
}

# --- the download comes before any change that a restart would pick up (REVIEW R3, R7) -------

# Records the pin files at the pull
pin_recording_su() {
    harness_mock su 'case "$*" in
  *"compose pull"*) cp "$BROADCAST_ROOT/.image" "$BROADCAST_ROOT/image-at-pull" 2>/dev/null
                    cp "$BROADCAST_ROOT/.current_version" "$BROADCAST_ROOT/version-at-pull" 2>/dev/null
                    cp "$BROADCAST_ROOT/.image.next" "$BROADCAST_ROOT/next-at-pull" 2>/dev/null ;;
esac
exit 0'
}

# work_mock <claimed jobs> <sending broadcasts>: the in-flight counts of the preflight queries
work_mock() {
    harness_mock docker "case \"\$*\" in
  *solid_queue_claimed_executions*) echo $1 ;;
  *'broadcasts WHERE'*) echo $2 ;;
esac
exit 0"
}

# While the old version serves, a restart (reboot, recover.sh, an operator) must start the OLD version:
# .image and .current_version change only just before the recreate.
test_upgrade_continue_downloads_before_it_changes_the_pin() {
    printf 'DOCKER_IMAGE=gitea.hostedapp.org/broadcast/broadcast:2.0.0\n' > "$SANDBOX_ROOT/.image"
    pin_recording_su
    sandbox_run "_upgrade_continue 2.5.0" >/dev/null

    assert_contains "$(cat "$SANDBOX_ROOT/image-at-pull" 2>/dev/null)" ":2.0.0" ".image names the old image during the download"
    assert_equals "2.0.0" "$(cat "$SANDBOX_ROOT/version-at-pull" 2>/dev/null)" ".current_version too"
    assert_contains "$(cat "$SANDBOX_ROOT/next-at-pull" 2>/dev/null)" ":2.5.0" "the download uses the new image"
    assert_contains "$(cat "$SANDBOX_ROOT/.image")" ":2.5.0" "the pin moves for the recreate"
    assert_file_not_exists "$SANDBOX_ROOT/.image.next" "the download file is removed"
}

# The preflight ran before the download, which can take minutes. A send or a job that started since
# must not be cut by the recreate: an automated upgrade defers again (the image is in the cache now).
test_upgrade_continue_defers_when_work_started_during_the_download() {
    printf 'DOCKER_IMAGE=gitea.hostedapp.org/broadcast/broadcast:2.0.0\n' > "$SANDBOX_ROOT/.image"
    work_mock 1 0
    local rc=0
    sandbox_run "_upgrade_continue 2.5.0 --automated" >/dev/null || rc=$?

    assert_equals "0" "$rc" "a deferral is not a cron failure"
    harness_assert_not_called "docker compose up -d --no-deps" "the job container is not recreated"
    assert_contains "$(cat "$SANDBOX_ROOT/.image")" ":2.0.0" "the old version keeps serving"
    assert_equals "2.0.0" "$(cat "$SANDBOX_ROOT/.current_version")" ".current_version is the old version"
    assert_contains "$(cat "$SANDBOX_ROOT/app/triggers/upgrade-status.json")" '"state":"deferred"' "the app shows the wait"
    assert_equals "2.5.0" "$(sed -n '2p' "$SANDBOX_ROOT/.upgrade_deferred" 2>/dev/null)" "the retry knows the version"
    assert_file_not_exists "$SANDBOX_ROOT/.image.next" "the download file is removed"
}

test_upgrade_continue_by_hand_stops_when_work_started_during_the_download() {
    work_mock 0 1
    local rc=0 output
    output=$(sandbox_run "_upgrade_continue 2.5.0") || rc=$?

    assert_not_equals "0" "$rc" "the operator sees that it did not complete"
    harness_assert_not_called "docker compose up -d --no-deps" "nothing is recreated"
    assert_equals "2.0.0" "$(cat "$SANDBOX_ROOT/.current_version")" ".current_version is the old version"
    assert_contains "$output" "--force" "the operator is told how to go on"
    assert_contains "$(cat "$SANDBOX_ROOT/app/triggers/upgrade-status.json")" '"state":"failed"' "the app is told"
}

test_upgrade_continue_with_force_recreates_although_work_runs() {
    work_mock 2 1
    local rc=0
    sandbox_run "_upgrade_continue 2.5.0 --force" >/dev/null || rc=$?

    assert_equals "0" "$rc" "--force goes on"
    harness_assert_called "docker compose up -d --no-deps" "the containers are recreated"
}

# A version string comes from upgrade.txt (the app) or the command line: never raw into the JSON
test_upgrade_status_keeps_only_safe_characters_of_the_version() {
    sandbox_run 'write_upgrade_status downloading "3.17.0\",\"x\":\"1"' >/dev/null

    local status
    status=$(cat "$SANDBOX_ROOT/app/triggers/upgrade-status.json")
    assert_not_contains "$status" '"x"' "a quote in the version must not add a field"
    assert_contains "$status" '"state":"downloading"' "the status is still written"
}

run_upgrade_downgrade_tests() {
    echo "Running Upgrade/Downgrade Continuation Tests"
    echo "============================================"

    init_test_framework

    TEST_SETUP_FUNCTION="setup_sandbox"
    TEST_TEARDOWN_FUNCTION="teardown_sandbox"

    run_test "test_downgrade_requires_a_version" test_downgrade_requires_a_version
    run_test "test_downgrade_rejects_invalid_version_format" test_downgrade_rejects_invalid_version_format
    run_test "test_downgrade_updates_before_stopping" test_downgrade_updates_before_stopping
    run_test "test_upgrade_continue_full_sequence_with_version" test_upgrade_continue_full_sequence_with_version
    run_test "test_upgrade_continue_defaults_to_latest" test_upgrade_continue_defaults_to_latest
    run_test "test_upgrade_continue_defaults_to_beta_on_the_beta_branch" test_upgrade_continue_defaults_to_beta_on_the_beta_branch
    run_test "test_upgrade_continue_installs_cleanup_service_when_missing" test_upgrade_continue_installs_cleanup_service_when_missing
    run_test "test_upgrade_continue_skips_cleanup_service_when_present" test_upgrade_continue_skips_cleanup_service_when_present
    run_test "test_upgrade_continue_installs_logs_watcher_when_not_enabled" test_upgrade_continue_installs_logs_watcher_when_not_enabled
    run_test "test_upgrade_continue_restarts_logs_watcher_to_pick_up_new_scripts" test_upgrade_continue_restarts_logs_watcher_to_pick_up_new_scripts
    run_test "test_upgrade_continue_adds_encryption_keys_when_missing" test_upgrade_continue_adds_encryption_keys_when_missing
    run_test "test_upgrade_continue_fills_empty_encryption_keys" test_upgrade_continue_fills_empty_encryption_keys
    run_test "test_upgrade_continue_preserves_existing_encryption_keys" test_upgrade_continue_preserves_existing_encryption_keys
    run_test "test_upgrade_continue_adds_health_cron_for_older_installs" test_upgrade_continue_adds_health_cron_for_older_installs
    run_test "test_upgrade_continue_adds_recover_cron_for_older_installs" test_upgrade_continue_adds_recover_cron_for_older_installs
    run_test "test_upgrade_continue_refreshes_stale_broadcast_unit" test_upgrade_continue_refreshes_stale_broadcast_unit
    run_test "test_upgrade_continue_leaves_current_broadcast_unit_alone" test_upgrade_continue_leaves_current_broadcast_unit_alone
    run_test "test_downgrade_continue_full_sequence" test_downgrade_continue_full_sequence
    run_test "test_update_refuses_a_dirty_tree_with_guidance" test_update_refuses_a_dirty_tree_with_guidance
    run_test "test_update_pulls_on_a_clean_tree" test_update_pulls_on_a_clean_tree
    run_test "test_upgrade_continue_failsafe_starts_a_stopped_service_on_pull_failure" test_upgrade_continue_failsafe_starts_a_stopped_service_on_pull_failure
    run_test "test_upgrade_continue_failsafe_leaves_a_serving_stack_alone_on_pull_failure" test_upgrade_continue_failsafe_leaves_a_serving_stack_alone_on_pull_failure
    run_test "test_upgrade_continue_failsafe_with_an_unknown_version_leaves_a_serving_stack_alone" test_upgrade_continue_failsafe_with_an_unknown_version_leaves_a_serving_stack_alone
    run_test "test_upgrade_continue_failsafe_restores_and_restarts_when_the_recreate_fails" test_upgrade_continue_failsafe_restores_and_restarts_when_the_recreate_fails
    run_test "test_upgrade_continue_recreates_the_containers_exactly_once_on_success" test_upgrade_continue_recreates_the_containers_exactly_once_on_success
    run_test "test_upgrade_continue_recreates_the_containers_even_with_the_same_image" test_upgrade_continue_recreates_the_containers_even_with_the_same_image
    run_test "test_upgrade_continue_starts_a_stopped_service_exactly_once_on_success" test_upgrade_continue_starts_a_stopped_service_exactly_once_on_success
    run_test "test_upgrade_updates_then_continues_in_the_new_script_without_a_stop" test_upgrade_updates_then_continues_in_the_new_script_without_a_stop
    run_test "test_upgrade_passes_its_flags_to_the_new_script" test_upgrade_passes_its_flags_to_the_new_script
    run_test "test_upgrade_update_failure_never_touches_the_service" test_upgrade_update_failure_never_touches_the_service
    run_test "test_downgrade_continue_failsafe_restarts_service_on_pull_failure" test_downgrade_continue_failsafe_restarts_service_on_pull_failure
    run_test "test_upgrade_continue_reports_each_step_to_the_app" test_upgrade_continue_reports_each_step_to_the_app
    run_test "test_upgrade_continue_reports_a_failure_to_the_app" test_upgrade_continue_reports_a_failure_to_the_app
    run_test "test_upgrade_continue_reports_which_step_failed" test_upgrade_continue_reports_which_step_failed
    run_test "test_upgrade_status_keeps_only_safe_characters_of_the_version" test_upgrade_status_keeps_only_safe_characters_of_the_version
    run_test "test_upgrade_continue_reports_done_only_when_the_app_answers" test_upgrade_continue_reports_done_only_when_the_app_answers
    run_test "test_upgrade_continue_reports_slow_when_the_app_does_not_answer" test_upgrade_continue_reports_slow_when_the_app_does_not_answer
    run_test "test_upgrade_continue_downloads_before_it_changes_the_pin" test_upgrade_continue_downloads_before_it_changes_the_pin
    run_test "test_upgrade_continue_defers_when_work_started_during_the_download" test_upgrade_continue_defers_when_work_started_during_the_download
    run_test "test_upgrade_continue_by_hand_stops_when_work_started_during_the_download" test_upgrade_continue_by_hand_stops_when_work_started_during_the_download
    run_test "test_upgrade_continue_with_force_recreates_although_work_runs" test_upgrade_continue_with_force_recreates_although_work_runs

    local result
    print_test_summary
    result=$?

    cleanup_test_framework
    return $result
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    run_upgrade_downgrade_tests
fi
