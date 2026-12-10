# Fail-safe for the stop->start window. broadcast.sh runs under `set -e`,
# so any failure between `systemctl stop broadcast` and the final
# `systemctl start` used to abort the script with the service still
# stopped — a customer-facing outage until a human ran restart
# (2026-08-04 report; reproduced by smoke Phase 7b). The trap converts a
# failed upgrade/downgrade into "previous version still serving": roll the
# image pin back to the version that is already in the local cache, start
# the service, and exit with the original failure code. It must be armed
# separately on both sides of the `exec` re-entry — the process
# replacement discards any armed trap.
_FAILSAFE_PREV_VERSION=""
_FAILSAFE_OPERATION=""

_arm_service_failsafe() {
  _FAILSAFE_OPERATION="$1"
  _FAILSAFE_PREV_VERSION="$(get_current_version)"
  trap _run_service_failsafe EXIT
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

  echo -e "\e[31m${_FAILSAFE_OPERATION} failed (exit ${exit_code}). Restarting the previously installed version so the site stays up...\e[0m"

  # Point .image back at the version whose image is already in the local
  # cache; `pull_policy: missing` then lets the start below succeed with
  # no registry access.
  if [ -n "${_FAILSAFE_PREV_VERSION:-}" ] && [ "$_FAILSAFE_PREV_VERSION" != "unknown" ]; then
    set_docker_image "$_FAILSAFE_PREV_VERSION" || true
  fi

  if systemctl start broadcast; then
    echo -e "\e[33mPrevious version restarted. ${_FAILSAFE_OPERATION} did NOT complete — review the error above and retry.\e[0m"
  else
    echo -e "\e[31mFail-safe restart also failed. Run './broadcast.sh restart', then './broadcast.sh diagnose' if the system stays down.\e[0m"
  fi

  exit "$exit_code"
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

  # Download the new image BEFORE the stop: the download was the longest part of the downtime,
  # and a failed download now leaves the site serving (nothing was stopped yet).
  if ! _pull_upgrade_image "${target_version:-$(release_channel_tag)}"; then
    echo -e "\e[31mDownloading the new version failed. Nothing was stopped: Broadcast keeps running.\e[0m"
    return 1
  fi

  # POC (upgrade-downtime-poc): keep postgres running and recreate only app and job.
  if [ "${BROADCAST_UPGRADE_KEEP_DB:-}" = "1" ]; then
    exec /opt/broadcast/broadcast.sh _upgrade_continue "$target_version"
  fi

  _arm_service_failsafe "Upgrade"

  if [ -n "$target_version" ]; then
    echo -e "\e[33mStopping Broadcast service for version-specific upgrade to $target_version...\e[0m"
  else
    echo -e "\e[33mStopping Broadcast service...\e[0m"
  fi
  # Close lingering database sessions first so postgres can shut down
  # promptly instead of being SIGKILLed mid-checkpoint (see preflight.sh).
  disconnect_database_clients

  systemctl stop broadcast

  # Re-exec with updated scripts to ensure new code runs
  echo -e "\e[33mReloading with updated scripts...\e[0m"
  exec /opt/broadcast/broadcast.sh _upgrade_continue "$target_version"
}

# Downloads the image of VERSION with the current compose file, as the broadcast user (it has the
# registry login). .image is not changed: the running stack keeps its image until the restart.
_pull_upgrade_image() {
  local version="$1" next="/opt/broadcast/.image.next"
  docker_image_lines "$version" > "$next"
  chmod 644 "$next"
  echo -e "\e[33mDownloading Broadcast $version while Broadcast keeps running...\e[0m"
  su - broadcast -c 'cd /opt/broadcast && set -a && source .image.next && set +a && docker compose pull app'
  local rc=$?
  rm -f "$next"
  return $rc
}

function _upgrade_continue() {
  local target_version="${1:-}"
  local current_version=$(get_current_version)

  # Re-arm after the exec re-entry: the service is stopped and stays
  # stopped until the start below, so every failure in between needs the
  # fail-safe.
  _arm_service_failsafe "Upgrade"

  if [ -z "$target_version" ]; then
    target_version="$(release_channel_tag)"
  fi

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
  # servers. Refresh it here — the service is stopped at this point, and
  # the daemon-reload lands before the start below.
  source /opt/broadcast/scripts/init-services.sh
  if refresh_broadcast_service; then
    echo -e "\e[33mbroadcast.service unit refreshed to the current template.\e[0m"
  fi

  # Set docker image for target version
  echo -e "\e[33mSetting Docker image for version $target_version...\e[0m"
  set_docker_image "$target_version"

  # The env files: broadcast:broadcast, mode 600 (see common.sh). Before the pull: it runs Compose
  # as the broadcast user, which reads them, and so does the start below.
  secure_env_files

  # Upgrade the Broadcast containers
  echo -e "\e[33mPulling Broadcast containers for version $target_version...\e[0m"
  su - broadcast -c 'cd /opt/broadcast && set -a && source .image && set +a && docker compose pull'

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

  if [ "${BROADCAST_UPGRADE_KEEP_DB:-}" = "1" ]; then
    # POC: postgres keeps running; only the containers of the Broadcast image are recreated.
    # Every service of the active profiles but postgres: app, job, and plugins and egress when the
    # runtime profile is on (they run the same image).
    echo -e "\e[33mRecreating the Broadcast containers on the new image (postgres keeps running)...\e[0m"
    su - broadcast -c 'cd /opt/broadcast && set -a && source .image && set +a && docker compose up -d --no-deps $(docker compose config --services | grep -vx postgres)'
  else
    echo -e "\e[33mRestarting Broadcast service...\e[0m"
    systemctl start broadcast
  fi

  # The service is running again — the window the fail-safe guards is closed.
  _disarm_service_failsafe

  # Schedule post-upgrade image cleanup (runs after containers stabilize)
  echo -e "\e[33mScheduling post-upgrade Docker image cleanup...\e[0m"
  systemctl start broadcast-post-upgrade-cleanup.service --no-block

  # Log version change to history
  log_version_change "upgrade" "$current_version" "$target_version"

  if [ "$target_version" != "latest" ] && [ "$target_version" != "beta" ]; then
    echo -e "\e[32mBroadcast upgrade to version $target_version completed successfully!\e[0m"
  else
    echo -e "\e[32mBroadcast upgrade completed successfully!\e[0m"
  fi
}
