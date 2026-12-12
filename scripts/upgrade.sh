# Fail-safe for the upgrade/downgrade window. broadcast.sh runs under `set -e`,
# so any failure between `systemctl stop broadcast` and the final
# `systemctl start` used to abort the script with the service still
# stopped — a customer-facing outage until a human ran restart
# (2026-08-04 report; reproduced by smoke Phase 7b). The trap converts a
# failed upgrade/downgrade into "previous version still serving": roll the
# image pin back to the version that is already in the local cache, bring
# the Broadcast containers back on it (_start_broadcast_containers), and
# exit with the original failure code. It must be armed separately on both
# sides of the `exec` re-entry — the process replacement discards any armed
# trap.
#
# Since 3.17 an upgrade does not stop the service: the old version serves until the recreate. So the
# fail-safe keeps the pin files as they were at arm time (byte for byte; a hand-edited .image or no
# .current_version stays so) and touches the containers only when the recreate began
# (_FAILSAFE_TOUCHED) or the service is stopped (a downgrade, or the upgrade() of an older script).
# Before that point a failure changed nothing that serves (internal/REVIEW.md R6 of broadcast).
_FAILSAFE_PREV_VERSION=""
_FAILSAFE_PREV_IMAGE=""
_FAILSAFE_HAD_IMAGE=""
_FAILSAFE_HAD_VERSION=""
_FAILSAFE_TOUCHED=""
_FAILSAFE_OPERATION=""
_FAILSAFE_TARGET=""

_arm_service_failsafe() {
  _FAILSAFE_OPERATION="$1"
  _FAILSAFE_PREV_VERSION="$(get_current_version)"
  _FAILSAFE_HAD_IMAGE=""
  _FAILSAFE_HAD_VERSION=""
  _FAILSAFE_TOUCHED=""
  if [ -f /opt/broadcast/.image ]; then
    _FAILSAFE_HAD_IMAGE="yes"
    _FAILSAFE_PREV_IMAGE="$(cat /opt/broadcast/.image)"
  fi
  [ -f /opt/broadcast/.current_version ] && _FAILSAFE_HAD_VERSION="yes"
  trap _run_service_failsafe EXIT
}

# Puts .image and .current_version back as they were at arm time
_restore_failsafe_pin() {
  if [ -n "$_FAILSAFE_HAD_IMAGE" ]; then
    printf '%s\n' "$_FAILSAFE_PREV_IMAGE" > /opt/broadcast/.image
  elif [ "$_FAILSAFE_PREV_VERSION" != "unknown" ]; then
    docker_image_lines "$_FAILSAFE_PREV_VERSION" > /opt/broadcast/.image || true
  fi
  if [ -n "$_FAILSAFE_HAD_VERSION" ]; then
    echo "$_FAILSAFE_PREV_VERSION" > /opt/broadcast/.current_version
  else
    rm -f /opt/broadcast/.current_version
  fi
}

_disarm_service_failsafe() {
  trap - EXIT
}

_run_service_failsafe() {
  local exit_code=$?
  trap - EXIT
  if [ "$exit_code" -eq 0 ]; then
    return 0
  fi

  # The step that failed, for the app's upgrade screen: before the recreate it is the download
  local failed_step="downloading"
  [ -n "$_FAILSAFE_TOUCHED" ] && failed_step="restarting"
  [ "$_FAILSAFE_OPERATION" = "Upgrade" ] && write_upgrade_status failed "$_FAILSAFE_TARGET" "\"step\":\"$failed_step\""
  rm -f /opt/broadcast/.image.next

  # Point .image back at the version whose image is already in the local
  # cache; `pull_policy: missing` then lets the start below succeed with
  # no registry access.
  _restore_failsafe_pin

  if [ -z "$_FAILSAFE_TOUCHED" ] && systemctl is-active --quiet broadcast; then
    echo -e "\e[33m${_FAILSAFE_OPERATION} failed (exit ${exit_code}) before any container changed. The previous version keeps running. Review the error above and retry.\e[0m"
    exit "$exit_code"
  fi

  echo -e "\e[31m${_FAILSAFE_OPERATION} failed (exit ${exit_code}). Restarting the previously installed version so the site stays up...\e[0m"

  if _start_broadcast_containers || systemctl restart broadcast; then
    echo -e "\e[33mPrevious version restarted. ${_FAILSAFE_OPERATION} did NOT complete — review the error above and retry.\e[0m"
  else
    echo -e "\e[31mFail-safe restart also failed. Run './broadcast.sh restart', then './broadcast.sh diagnose' if the system stays down.\e[0m"
  fi

  exit "$exit_code"
}

# Brings the Broadcast containers up on the image in .image.
# - The service runs (an upgrade never stops it): recreate every service of the active profiles but
#   postgres (app, job, and plugins and egress when the runtime profile is on: they run the same
#   image). --force-recreate: a reinstall (the same image) restarts them too, as the stop/start before
#   3.17 did. postgres keeps running, so the site is down only while the containers are swapped;
#   Thruster then serves public/502.html until Puma answers. The unit's foreground `compose up`
#   stays active beside this (tested in a VM, tests/poc/upgrade_downtime_poc.sh).
# - The service is stopped (a downgrade, or the upgrade() of an older script that stopped it):
#   start it.
_start_broadcast_containers() {
  if systemctl is-active --quiet broadcast; then
    echo -e "\e[33mRecreating the Broadcast containers on the new image (postgres keeps running)...\e[0m"
    su - broadcast -c 'cd /opt/broadcast && set -a && source .image && set +a && docker compose up -d --no-deps --force-recreate $(docker compose config --services | grep -vx postgres)'
  else
    echo -e "\e[33mStarting Broadcast service...\e[0m"
    systemctl start broadcast
  fi
}

# Waits until the new app answers /up (Puma inside the container; Thruster's 80/443 answer at once
# with its 502 page). The new app runs db:prepare first, so a long migration is part of this wait.
# Returns 1 when BROADCAST_UPGRADE_UP_WAIT seconds (default 900) pass first.
_wait_for_app_up() {
  local limit="${BROADCAST_UPGRADE_UP_WAIT:-900}" waited=0
  echo -e "\e[33mWaiting for Broadcast to answer (migrations run first)...\e[0m"
  until docker exec app curl -fsS -m 2 -o /dev/null http://localhost:3000/up 2>/dev/null; do
    if [ "$waited" -ge "$limit" ]; then
      return 1
    fi
    sleep 2
    waited=$((waited + 2))
  done
}

function upgrade() {
  local target_version="" force="" automated=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --force) force="yes" ;;
      --automated) automated="yes" ;;
      *) target_version="$1" ;;
    esac
    shift
  done

  # "edge" is the unreleased main-branch build (dev/throwaway servers only).
  # It can carry database migrations that are in no release, and migrations
  # do not roll back — a server that has run edge cannot safely downgrade to
  # a release against the same database. Confirm interactively; refuse in
  # automated runs (cron must never drift a production box onto edge).
  if [ "$target_version" = "edge" ] && [ -z "$force" ]; then
    if [ -n "$automated" ]; then
      # The dashboard's "Switch to edge build" arrives through this path
      # (trigger.sh runs upgrades --automated). The marker is the host-side
      # opt-in, created deliberately via `broadcast.sh edge-enable`; without
      # it, refusal — cron must never drift a box onto main.
      if [ -f "/opt/broadcast/.edge_enabled" ]; then
        echo -e "\e[33mAutomated edge upgrade allowed: this host is opted in (.edge_enabled).\e[0m"
      else
        echo -e "\e[31mRefusing automated upgrade to 'edge' (unreleased build). Opt this host in first with: broadcast.sh edge-enable\e[0m"
        return 1
      fi
    else
      echo -e "\e[33mWARNING: 'edge' is an UNRELEASED build of the main branch, intended for dev servers only.\e[0m"
      echo -e "\e[33mIt may include database migrations that no release has, making a later downgrade unsafe.\e[0m"
      read -r -p "Type 'edge' to confirm: " confirmation
      if [ "$confirmation" != "edge" ]; then
        echo "Upgrade cancelled."
        return 1
      fi
    fi
  fi

  # Preflight BEFORE anything destructive. Stopping the service is the point
  # of no return for work a restart cannot resume — a job mid-batch is killed,
  # not requeued. An automated run defers instead of failing: a nonzero exit
  # here would turn every busy night into cron failure mail, and the queue
  # drains on its own.
  if [ -z "$force" ]; then
    if ! upgrade_preflight ${automated:+--automated} ${target_version:+$target_version}; then
      if [ -n "$automated" ]; then
        return 0
      fi
      return 1
    fi
  fi

  # Update scripts BEFORE stopping the service: a failed git pull (dirty
  # tree from a hand-edited file, unreachable GitHub) then aborts the
  # upgrade with the site still serving — it took a customer's site down
  # when this ran after the stop (2026-08-04).
  echo -e "\e[33mUpdating Broadcast scripts...\e[0m"
  /opt/broadcast/broadcast.sh update

  # Continue in the UPDATED script at once: this process still has the old functions loaded. The
  # service keeps running: _upgrade_continue downloads the new image first and then recreates only
  # the Broadcast containers (postgres keeps running), so the site is down for seconds, not for the
  # download and a postgres restart.
  echo -e "\e[33mReloading with updated scripts...\e[0m"
  exec /opt/broadcast/broadcast.sh _upgrade_continue "$target_version" ${automated:+--automated} ${force:+--force}
}

# _upgrade_continue [version] [--automated] [--force]. The upgrade() of an older script passes the
# version only.
function _upgrade_continue() {
  local target_version="" automated="" force=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --automated) automated="yes" ;;
      --force) force="yes" ;;
      *) target_version="$1" ;;
    esac
    shift
  done
  local current_version=$(get_current_version)

  # Re-arm after the exec re-entry: every failure from here to the recreate
  # below must leave the previous version serving.
  _arm_service_failsafe "Upgrade"

  if [ -z "$target_version" ]; then
    target_version="$(release_channel_tag)"
  fi
  _FAILSAFE_TARGET="$target_version"
  local started_at=$SECONDS

  # Install post-upgrade cleanup service if not present (for upgrades from older versions)
  if [ ! -f /etc/systemd/system/broadcast-post-upgrade-cleanup.service ]; then
    echo -e "\e[33mInstalling post-upgrade Docker image cleanup service...\e[0m"
    cp /opt/broadcast/scripts/broadcast-post-upgrade-cleanup.service /etc/systemd/system/
    chmod +x /opt/broadcast/scripts/post-upgrade-cleanup.sh
    systemctl daemon-reload
    echo -e "\e[32mPost-upgrade cleanup service installed.\e[0m"
  fi

  # Install log streaming trigger watcher if not present (for upgrades from older versions)
  if ! systemctl is-enabled broadcast-logs-watcher &>/dev/null; then
    echo -e "\e[33mInstalling log streaming trigger watcher...\e[0m"

    # Install inotify-tools if not present
    if ! command -v inotifywait &>/dev/null; then
      apt-get install -y inotify-tools
    fi

    # Install and enable the systemd service
    cp /opt/broadcast/scripts/broadcast-logs-watcher.service /etc/systemd/system/
    systemctl daemon-reload
    systemctl enable broadcast-logs-watcher
    systemctl start broadcast-logs-watcher
    echo -e "\e[32mLog streaming trigger watcher installed.\e[0m"
  fi

  # A long-running watcher holds the old logs.sh / watcher code in memory, so a
  # git pull of new scripts does not take effect until the service restarts.
  # Restart it here so an upgrade actually delivers script changes. This is
  # auxiliary (read-only docker calls only) and must never abort the upgrade,
  # hence `|| true` under the `set -e` in broadcast.sh.
  echo -e "\e[33mRestarting log streaming trigger watcher to pick up updated scripts...\e[0m"
  systemctl restart broadcast-logs-watcher || true

  # Add the health-reporting cron entry if missing (for upgrades from older
  # versions — existing installs pull new script files via the daily update,
  # but only the upgrade path can add new cron entries on their machines)
  if ! crontab -l 2>/dev/null | grep -q "broadcast.sh health"; then
    echo -e "\e[33mAdding health reporting cron entry...\e[0m"
    (crontab -l 2>/dev/null || true; echo "* * * * * /opt/broadcast/broadcast.sh health >> /opt/broadcast/logs/cron/health.log 2>&1") | crontab -
  fi

  # Same backfill for auto-recovery. install.sh and fix add this entry, but fix
  # is a manual support command, so without this an existing install upgrades
  # and still has nothing restarting the stack when Puma stops answering.
  if ! crontab -l 2>/dev/null | grep -q "broadcast.sh recover"; then
    echo -e "\e[33mAdding auto-recovery cron entry...\e[0m"
    (crontab -l 2>/dev/null || true; echo "* * * * * /opt/broadcast/broadcast.sh recover >> /opt/broadcast/logs/cron/recover.log 2>&1") | crontab -
  fi

  # Add Active Record encryption keys that are missing or empty (required for
  # encrypted fields like API keys). Keys that have a value are never changed.
  if [ -f /opt/broadcast/app/.env ] && [ -n "$(encryption_keys_missing /opt/broadcast/app/.env)" ]; then
    echo -e "\e[33mAdding Active Record encryption keys...\e[0m"
    generate_encryption_keys > /dev/null
    echo -e "\e[32mActive Record encryption keys added.\e[0m"
  fi

  # The broadcast.service unit was historically written only at install, so
  # template fixes (boot-resilience settings) never reached existing
  # servers. Refresh it here. A running service keeps its current unit until
  # its next restart; a stopped one (older upgrade() script) starts with the
  # new unit below.
  source /opt/broadcast/scripts/init-services.sh
  if refresh_broadcast_service; then
    echo -e "\e[33mbroadcast.service unit refreshed to the current template.\e[0m"
  fi

  # The image lines of the target version, for the download only. .image and .current_version keep
  # the old version until the recreate below: a restart in the download window (a reboot, recover.sh,
  # an operator) starts the version that serves, not a new one with no preflight (REVIEW R7).
  docker_image_lines "$target_version" > /opt/broadcast/.image.next
  chown broadcast:broadcast /opt/broadcast/.image.next 2>/dev/null || true

  # The env files: broadcast:broadcast, mode 600 (see common.sh). Before the pull: it runs Compose
  # as the broadcast user, which reads them, and so does the start below.
  secure_env_files

  # Download the new image. The service normally still runs here, so the download (the longest
  # step) is no downtime, and a failed download changes nothing that serves.
  echo -e "\e[33mPulling Broadcast containers for version $target_version...\e[0m"
  write_upgrade_status downloading "$target_version"
  su - broadcast -c 'cd /opt/broadcast && set -a && source .image.next && set +a && docker compose pull'

  # Heal container-writable ownership before the containers come back: on
  # hosts where the broadcast user is not uid 1000, older installs left the
  # app data dirs unwritable by the container (silent upgrade-trigger and
  # upload failures — see common.sh). The upgrade path is how existing
  # servers pick fixes up, so re-assert it here on every upgrade. Only paths
  # with the wrong owner are touched, so this is cheap once things are right.
  chown_container_writable_dirs || true

  # Plugins: create the shared runtime secret once (the plugins and egress services wait for it)
  ensure_plugin_runtime_secret || true

  # Turn the optional runtime service on only for an image that contains it (scripts/plugins.sh)
  sync_plugin_runtime_profile || true

  # The preflight ran before the download, which can take minutes: a send or a job may have started
  # since. The recreate stops the job container, so look again (REVIEW R3). An automated upgrade waits
  # (trigger.sh retries every minute; the image is in the cache now). Not when the service is stopped:
  # nothing runs then.
  if [ -z "$force" ] && systemctl is-active --quiet broadcast; then
    local claimed sending
    read -r claimed sending <<< "$(upgrade_work_counts)"
    if [ $((claimed + sending)) -gt 0 ]; then
      rm -f /opt/broadcast/.image.next
      echo -e "\e[33mWork started during the download: ${claimed} job(s) running, ${sending} broadcast(s) queueing or sending.\e[0m"
      if [ -n "$automated" ]; then
        _disarm_service_failsafe
        upgrade_defer "$target_version" "$claimed" "$sending"
        return 0
      fi
      echo "The previous version keeps running. Wait for the work to finish, or re-run with --force to upgrade anyway."
      return 1
    fi
  fi

  # The point where the running version changes
  echo -e "\e[33mSetting Docker image for version $target_version...\e[0m"
  _FAILSAFE_TOUCHED="yes"
  set_docker_image "$target_version"
  rm -f /opt/broadcast/.image.next

  write_upgrade_status restarting "$target_version"
  _start_broadcast_containers

  # The new version is installed — the window the fail-safe guards is closed. A slow boot after
  # this point is not rolled back: the new app may have migrated the database already.
  _disarm_service_failsafe

  local answered=""
  if _wait_for_app_up; then
    answered="yes"
    write_upgrade_status done "$target_version" \
      "\"from\":\"$(upgrade_status_safe "$current_version")\",\"seconds\":$((SECONDS - started_at))"
  else
    # Not rolled back: the new app may have migrated the database. The app shows "slow" with the
    # diagnose hint (REVIEW R4).
    write_upgrade_status slow "$target_version"
    echo -e "\e[33mBroadcast did not answer within ${BROADCAST_UPGRADE_UP_WAIT:-900} s. A long migration may still run: check again in a few minutes, or run './broadcast.sh diagnose'.\e[0m"
  fi

  # Log version change to history
  log_version_change "upgrade" "$current_version" "$target_version"

  if [ -z "$answered" ]; then
    echo -e "\e[33mBroadcast $target_version is installed but did not answer yet. The previous image is kept for a downgrade.\e[0m"
    return 0
  fi

  # Schedule post-upgrade image cleanup (runs after containers stabilize)
  echo -e "\e[33mScheduling post-upgrade Docker image cleanup...\e[0m"
  systemctl start broadcast-post-upgrade-cleanup.service --no-block

  if [ "$target_version" != "latest" ] && [ "$target_version" != "beta" ]; then
    echo -e "\e[32mBroadcast upgrade to version $target_version completed successfully!\e[0m"
  else
    echo -e "\e[32mBroadcast upgrade completed successfully!\e[0m"
  fi
}
