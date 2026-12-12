# Takes the upgrade lock (fd 9) for the rest of this run; fails when another run holds it. A host
# with no flock (not Ubuntu) runs with no lock, as before.
_trigger_take_upgrade_lock() {
  command -v flock >/dev/null 2>&1 || return 0
  exec 9>/opt/broadcast/.upgrade.lock
  flock -n 9
}

# Runs the upgrade. When it stops before it reports a state of its own (a failed script update), the
# app still shows "requested": report the failure.
_trigger_run_upgrade() {
  local rc=0
  /opt/broadcast/broadcast.sh upgrade --automated "$@" || rc=$?
  if [ "$rc" -ne 0 ] && grep -q '"state":"queued"' /opt/broadcast/app/triggers/upgrade-status.json 2>/dev/null; then
    write_upgrade_status failed "${1:-}"
  fi
  return "$rc"
}

function trigger() {
  # Ensure BROADCAST_MANAGED is set in app/.env for managed installations
  local app_env="/opt/broadcast/app/.env"
  if [ -f "$app_env" ] && ! grep -q "^BROADCAST_MANAGED=" "$app_env"; then
    echo "BROADCAST_MANAGED=true" >> "$app_env"
    echo "[$(date)] Added BROADCAST_MANAGED=true to app/.env"
  fi

  # Retry an upgrade the preflight deferred. The trigger file is consumed
  # below before the upgrade runs, and it must be: the app treats its presence
  # as "system unavailable", so leaving it in place through a deferral that
  # may last hours would show a maintenance state the whole time. The deferral
  # record carries the request instead (line 1 count, line 2 target version).
  #
  # One upgrade at a time: the app serves during an upgrade (3.17), so a second request can arrive
  # while one runs. It waits in upgrade.txt for a later minute. The lock is held until this run ends.
  if { [ -f "/opt/broadcast/app/triggers/upgrade.txt" ] || [ -f "/opt/broadcast/.upgrade_deferred" ]; } \
     && ! _trigger_take_upgrade_lock; then
    echo "[$(date)] an upgrade runs: the request waits"
  elif [ ! -f "/opt/broadcast/app/triggers/upgrade.txt" ] && [ -f "/opt/broadcast/.upgrade_deferred" ]; then
    deferred_version=$(sed -n '2p' "/opt/broadcast/.upgrade_deferred" 2>/dev/null || echo "")
    echo "[$(date)] retrying previously deferred upgrade${deferred_version:+ to $deferred_version}"
    _trigger_run_upgrade ${deferred_version:+$deferred_version}
  elif [ -f "/opt/broadcast/app/triggers/upgrade.txt" ]; then
    # Read the content of the upgrade.txt file
    trigger_content=$(cat "/opt/broadcast/app/triggers/upgrade.txt" 2>/dev/null || echo "")
    
    # Validate the content: a semantic version, or the literal 'edge' (the
    # unreleased main-branch build the dashboard's developer card requests —
    # it must NOT hit the fallback below, which would silently install the
    # latest release instead; upgrade.sh itself still refuses edge unless
    # this host opted in via .edge_enabled)
    if [ "$trigger_content" = "edge" ] || echo "$trigger_content" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9\.-]+)?(\+[a-zA-Z0-9\.-]+)?$'; then
      target_version="$trigger_content"
      echo "[$(date)] upgrade triggered with target version: $target_version"

      # The app shows "requested" while upgrade.txt exists. Report the request before the file goes,
      # or the app's upgrade screen sees no status (or an old result) until "downloading".
      write_upgrade_status queued "$target_version"
      rm "/opt/broadcast/app/triggers/upgrade.txt"

      _trigger_run_upgrade "$target_version"
      
      echo "[$(date)] upgrade to version $target_version completed"
    else
      # Fallback to standard upgrade for invalid/empty version content
      echo "[$(date)] upgrade triggered (fallback mode - invalid or empty version content: '$trigger_content')"
      
      write_upgrade_status queued ""
      rm "/opt/broadcast/app/triggers/upgrade.txt"

      # Run standard upgrade without version
      _trigger_run_upgrade
      
      echo "[$(date)] upgrade completed (fallback mode)"
    fi
  fi

  if [ -f "/opt/broadcast/app/triggers/domains.txt" ]; then
    echo "[$(date)] domains change triggered, updating domains"
    # Copy domains.txt to /opt/broadcast/.other_domains
    cp "/opt/broadcast/app/triggers/domains.txt" "/opt/broadcast/.other_domains"

    domain=$(cat /opt/broadcast/.domain)
    if [ -f /opt/broadcast/.other_domains ]; then
      other_domains=$(cat /opt/broadcast/.other_domains | tr '\n' ',' | sed 's/,$//')
      echo "TLS_DOMAIN=$domain,$other_domains" >> /opt/broadcast/app/.env
    else
      echo "TLS_DOMAIN=$domain" >> /opt/broadcast/app/.env
    fi

    # Remove the domains.txt file
    rm "/opt/broadcast/app/triggers/domains.txt"

    # Ensure /opt/broadcast and all its contents belong to broadcast:broadcast
    chown -R broadcast:broadcast /opt/broadcast
    # Re-assert container-writable dirs after the broad chown (see common.sh)
    chown_container_writable_dirs || true
    # The env files: broadcast:broadcast, mode 600 (see common.sh)
    secure_env_files

    echo "[$(date)] domains updated, restarting services"

    /opt/broadcast/broadcast.sh restart
  fi

  if [ -f "/opt/broadcast/app/triggers/backup-db.txt" ]; then
    echo "[$(date)] backup triggered, backing up database"
    rm "/opt/broadcast/app/triggers/backup-db.txt"
    /opt/broadcast/broadcast.sh backup_database
  fi

  if [ -f "/opt/broadcast/app/triggers/restart-jobs.txt" ]; then
    echo "[$(date)] restart-jobs triggered, restarting job container"
    rm "/opt/broadcast/app/triggers/restart-jobs.txt"
    cd /opt/broadcast
    docker compose restart job
    echo "[$(date)] job container restarted"
  fi
}
