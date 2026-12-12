# Local auto-recovery.
#
# Runs from cron every minute, probes Puma directly, and restarts the stack when
# Puma has been unreachable for long enough that it is not coming back on its
# own.
#
# Why this is separate from health.sh. They answer different questions and have
# different privacy contracts. health.sh is TELEMETRY: it reports upstream to
# sendbroadcast.net and is opt-in, with a kill switch that promises zero
# phone-home. Recovery is LOCAL: it talks to nothing, and an install that opted
# out of monitoring still deserves to come back up. Entangling them would mean
# either leaking data from installs that opted out, or leaving those installs
# permanently un-recovered.
#
# Why the Puma probe specifically. Customer incident 2026-08-15: the app
# exhausted its file descriptors and stopped serving, but the process never
# exited. The container stayed Running, `restart: always` never fired, and
# `docker ps` showed it Up for the whole 31-minute outage, so nothing in
# Docker's model could see the failure. Thruster answered on :80 throughout --
# it was serving 502s. The only probe on the box that saw through it was a
# direct request to Puma on :3000, which is what this does.

RECOVERY_FAILURE_THRESHOLD=3
RECOVERY_COOLDOWN_SECONDS=900
RECOVERY_DEFAULT_COMMAND="systemctl restart broadcast"

# Probes a freshly started container gets before recovery may act on it, on top
# of the failure threshold. Counted in PROBES rather than seconds because cron
# runs this once a minute, so the two are the same unit, and because tests can
# then exercise the boundary without sleeping through it.
#
# A cold boot including the full migration suite measures around 9 seconds, so
# ten probes is generous. It is meant to cover the slow cases -- a migration
# rebuilding an index on a large table -- not the ordinary one.
RECOVERY_BOOT_GRACE_PROBES=10

# Ceiling on any single docker call. A wedged dockerd otherwise hangs a tick
# forever while cron starts another every minute; only the inner curl was
# bounded before.
RECOVERY_DOCKER_TIMEOUT=30

# Runs a command under timeout(1) when it exists. Minimal images and macOS
# (where the unit tests run) have no timeout; there the command runs unbounded,
# which is what happened everywhere before this existed.
_recovery_bounded() {
  if command -v timeout >/dev/null 2>&1; then
    timeout "$RECOVERY_DOCKER_TIMEOUT" "$@"
  else
    "$@"
  fi
}

# EXTENSION POINT — admin alerting.
#
# Today this writes a local line to /opt/broadcast/logs/recovery.log, which is
# collected by `./broadcast.sh diagnose`. It is deliberately the ONLY place that
# knows how a recovery is announced, so alerting can be added here without
# touching the decision logic above it.
#
# When adding a channel, keep these properties:
#   - never abort recovery: the restart matters more than the announcement, so
#     a failing notifier must not take the server down with it
#   - respect .no_health_reports for anything that leaves the machine; that
#     flag is a promise of zero phone-home, and an alert is phone-home
#   - stay quiet in steady state: this fires once per recovery, not per probe
_recovery_notify_admin() {
  local reason="$1"
  local log_file="/opt/broadcast/logs/recovery.log"

  mkdir -p "$(dirname "$log_file")" 2>/dev/null || true
  echo "[$(date)] RECOVERY: $reason" >> "$log_file" 2>/dev/null || true

  # Future channels go here (email via the dashboard, webhook, syslog).
  # Guard anything outbound:
  #   [ -f /opt/broadcast/.no_auto_recovery_alerts ] && return 0
  #   [ -f /opt/broadcast/.no_health_reports ] && return 0
  return 0
}

_recovery_write_state() {
  cat > "$state_file.tmp" <<STATE
consecutive_failures=$consecutive_failures
last_recovery_at=$last_recovery_at
container_started_at=$container_started_at
probes_since_start=$probes_since_start
env_files_state=$env_files_state
STATE
  mv "$state_file.tmp" "$state_file"
}

# Inode, owner, group and mode of each env file and of its directory, on one line with no spaces
# (it goes into the state file). A file that is not there is "-".
_recovery_env_files_state() {
  local f out=""
  for f in $BROADCAST_ENV_FILES; do
    out="$out$(stat -c '%i:%u:%g:%a' "$f" 2>/dev/null || echo -)/$(stat -c '%i:%u:%g:%a' "$(dirname "$f")" 2>/dev/null || echo -),"
  done
  echo "$out"
}

# The env files (see secure_env_files in common.sh). broadcast.service runs Docker Compose as the
# broadcast user: when that user cannot read an env file, the service has no container and stays
# in its restart loop, or, with an older unit that has a start limit, ends failed. The container
# guards in recover() return early then, so this runs on every tick before them.
#
#   - Files that are right: secure_env_files changes and checks nothing (no runuser session in
#     auth.log every minute).
#   - The state of the files after each run is kept (env_files_state). When the fail-safe had to put
#     a file back (the broadcast user cannot read it, for example under a directory at mode 700),
#     the next ticks do not try again until a file or a directory changes.
#   - A repaired file is enough for the restart loop: systemd tries again within seconds. Only a
#     unit that has stopped trying (failed) is started. A service an admin stopped (inactive) is
#     left stopped.
_recovery_secure_env_files() {
  declare -F secure_env_files >/dev/null || return 0
  id broadcast >/dev/null 2>&1 || return 0

  local before after
  before=$(_recovery_env_files_state)
  [ "$before" = "$env_files_state" ] && return 0
  secure_env_files || true
  after=$(_recovery_env_files_state)
  env_files_state="$after"
  [ "$after" = "$before" ] && return 0

  echo "[$(date)] recovery: env files repaired (owner broadcast, mode 600)"
  if systemctl is-failed --quiet broadcast 2>/dev/null; then
    echo "[$(date)] recovery: broadcast.service had failed; starting it"
    systemctl reset-failed broadcast 2>/dev/null || true
    systemctl start broadcast || echo "[$(date)] recovery: start command failed"
  fi
  return 0
}

function recover() {
  local state_file="/opt/broadcast/.recovery_state"

  # Operator kill switch: some admins want to be the only thing that restarts
  # their server. Checked before anything else so it is a true no-op.
  if [ -f /opt/broadcast/.no_auto_recovery ]; then
    return 0
  fi

  # cron fires every minute and a probe can take up to RECOVERY_DOCKER_TIMEOUT,
  # so ticks can overlap. State writes are atomic (tmp+mv) but read-modify-write
  # is not: two overlapping ticks can both read failures=2, both pass the
  # cooldown check against the same last_recovery_at, and both restart. Whoever
  # holds the lock owns this tick; the loser does nothing and tries next minute.
  if command -v flock >/dev/null 2>&1; then
    exec 9>"$state_file.lock" 2>/dev/null || true
    if ! flock -n 9; then
      echo "[$(date)] recovery: another tick is still running; skipping"
      return 0
    fi
  fi

  local now
  now=$(date +%s)

  local consecutive_failures=0 last_recovery_at=0
  local container_started_at="" probes_since_start=0 env_files_state=""
  if [ -f "$state_file" ]; then
    # shellcheck disable=SC1090
    source "$state_file" || true
  fi

  # Every tick, before the guards below can return (see _recovery_secure_env_files)
  _recovery_secure_env_files

  local container="${RECOVERY_CONTAINER:-app}"

  # GUARD 0 -- does an upgrade restart the app right now?
  #
  # Since 3.17 an upgrade does not stop the service: it recreates the containers
  # (postgres keeps running), and the new app migrates before Puma answers.
  # upgrade.sh waits up to 15 minutes for that and writes "restarting" to the
  # app's upgrade status. A long migration looks like the outage, and a restart
  # (compose down, postgres too) would cut it. A status older than 30 minutes is
  # left over and does not count.
  local upgrade_status="/opt/broadcast/app/triggers/upgrade-status.json"
  if [ -n "$(find "$upgrade_status" -mmin -30 2>/dev/null)" ] \
     && grep -q '"state":"restarting"' "$upgrade_status" 2>/dev/null; then
    consecutive_failures=0
    _recovery_write_state
    return 0
  fi

  # GUARD 1 -- is there a container to recover at all?
  #
  # A downgrade (and the upgrade of a script older than 3.17) runs:
  # systemctl stop broadcast (compose down removes the containers) -> docker
  # compose pull -> systemctl start broadcast. Between the stop and the start
  # there is no app container, and the image pull sits in the middle, so that
  # window is minutes. A probe fails there because there is nothing to probe,
  # and restarting the service into it fights the thing that removed the
  # container in the first place.
  #
  # An absent or stopped container is a deploy, a stop, or an upgrade. Docker's
  # own restart: always and the operator own that case; recovery stays out. The
  # incident this exists for looked nothing like it: the container was Running
  # the entire time.
  local running
  running=$(_recovery_bounded docker inspect -f '{{.State.Running}}' "$container" 2>/dev/null) || running=""
  if [ "$running" != "true" ]; then
    consecutive_failures=0
    probes_since_start=0
    _recovery_write_state
    return 0
  fi

  # GUARD 2 -- is this container old enough to judge?
  #
  # A container that just started is booting: migrations run before Puma
  # listens, and to this probe that is indistinguishable from the outage. Track
  # the instance by StartedAt; a change means a new container, so the count
  # starts again. That also stops recovery restarting the container it just
  # restarted.
  local started_at
  started_at=$(_recovery_bounded docker inspect -f '{{.State.StartedAt}}' "$container" 2>/dev/null) || started_at=""
  if [ "$started_at" != "$container_started_at" ]; then
    container_started_at="$started_at"
    consecutive_failures=0
    probes_since_start=0
  fi
  probes_since_start=$((probes_since_start + 1))

  # The probe that saw the outage. Not through Thruster: Thruster answers 502
  # perfectly happily while there is nothing behind it.
  local puma probe_rc=0
  puma=$(_recovery_bounded docker exec "$container" curl -s -o /dev/null \
    -w "%{http_code}" -m 10 http://localhost:3000/up 2>/dev/null) || probe_rc=$?

  # 126/127 mean the probe binary is missing or not executable, not that the app
  # is down. Both surface as an empty body like a dead Puma does, and acting on
  # them restarts a perfectly healthy box every cooldown, forever.
  if [ "$probe_rc" -eq 126 ] || [ "$probe_rc" -eq 127 ]; then
    echo "[$(date)] recovery: WARN cannot probe $container (curl missing or not executable, exit $probe_rc); not treating this as an outage"
    consecutive_failures=0
    _recovery_write_state
    return 0
  fi
  [ -z "$puma" ] && puma="000"

  if [ "$puma" = "200" ]; then
    consecutive_failures=0
    _recovery_write_state
    return 0
  fi

  # Hysteresis. A single failed probe is a deploy, a slow boot, or a container
  # mid-recreate. Restarting on one would turn every ordinary event into a
  # self-inflicted outage.
  consecutive_failures=$((consecutive_failures + 1))
  if [ "$consecutive_failures" -lt "$RECOVERY_FAILURE_THRESHOLD" ]; then
    echo "[$(date)] recovery: Puma probe failed ($puma), $consecutive_failures/$RECOVERY_FAILURE_THRESHOLD before acting"
    _recovery_write_state
    return 0
  fi

  if [ "$probes_since_start" -lt "$RECOVERY_BOOT_GRACE_PROBES" ]; then
    echo "[$(date)] recovery: Puma unreachable, but this container has only been up for $probes_since_start/$RECOVERY_BOOT_GRACE_PROBES probes; treating it as still booting"
    _recovery_write_state
    return 0
  fi

  # Flap guard. A server that cannot stay up should be restarted once and then
  # left alone: restarting it every three minutes destroys the evidence, and
  # each restart kills whatever send was in flight.
  local since_last=$((now - last_recovery_at))
  if [ "$last_recovery_at" -gt 0 ] && [ "$since_last" -lt "$RECOVERY_COOLDOWN_SECONDS" ]; then
    echo "[$(date)] recovery: Puma still unreachable, but a restart ${since_last}s ago is within the ${RECOVERY_COOLDOWN_SECONDS}s cooldown; not restarting"
    _recovery_write_state
    return 0
  fi

  local reason="Puma unreachable on :3000 for $consecutive_failures consecutive probes (last code: $puma); restarting the stack"
  echo "[$(date)] recovery: $reason"

  # The stack may be down because the broadcast user cannot read an env file; the restart reads
  # them as that user (see common.sh). Never stops the restart.
  if declare -F secure_env_files >/dev/null; then
    secure_env_files || true
  fi

  # Overridable so integration tests can drive a container instead of systemd.
  ${RECOVERY_COMMAND:-$RECOVERY_DEFAULT_COMMAND} || \
    echo "[$(date)] recovery: restart command failed"

  last_recovery_at=$now
  consecutive_failures=0
  _recovery_write_state

  _recovery_notify_admin "$reason"

  return 0
}
