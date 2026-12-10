display_logo() {
  echo -e "\e[90m  ____                      _               _   \e[0m"
  echo -e "\e[90m | __ ) _ __ ___   __ _  __| | ___ __ _ ___| |_ \e[0m"
  echo -e "\e[90m |  _ \| '__/ _ \ / _\` |/ _\` |/ __/ _\` / __| __|\e[0m"
  echo -e "\e[90m | |_) | | | (_) | (_| | (_| | (_| (_| \__ \ |_ \e[0m"
  echo -e "\e[90m |____/|_|  \___/ \__,_|\__,_|\___\__,_|___/\__|\e[0m"
  echo -e "\e[90m                                                \e[0m"
  echo -e "\e[90m (c) Copyright 2024-2026, Furvur, Inc.\e[0m"
  echo -e "\e[90m Go to https://sendbroadcast.net for documentation and support.\e[0m"
  echo
}

check_root() {
  if [ "$EUID" -ne 0 ]; then
    echo -e "\e[31mThis script must be run as root.\e[0m"
    exit 1
  fi
}

# uid:gid the Broadcast app/job containers run as — fixed by the image's
# Dockerfile (`USER 1000:1000`), independent of any host user.
BROADCAST_CONTAINER_UID="${BROADCAST_CONTAINER_UID:-1000}"
BROADCAST_CONTAINER_GID="${BROADCAST_CONTAINER_GID:-1000}"

# Directories (relative to /opt/broadcast) that the containers WRITE to at
# runtime through docker-compose.yml bind mounts: upload storage, user
# uploads, the upgrade/backup trigger files, and Thruster's TLS material.
#
# app/monitor is deliberately NOT here. It is the one bind mount the traffic
# runs the other way on: the HOST writes it (monitor.sh, as the broadcast
# user via `su`) and the container only reads it (Installation#
# gather_system_info). Handing it to the container uid locks the writer out
# and host metrics silently stop updating every minute. Read access needs
# nothing but the mode 755 these dirs already carry.
broadcast_container_writable_dirs() {
  echo "app/storage app/uploads app/triggers ssl"
}

# True when anything under the container-written directories is not owned
# by the container uid:gid. Looks at the contents, not just the directory:
# a file deep in app/storage with the wrong owner is drift the container
# trips over just the same.
container_writable_dirs_need_chown() {
  local d
  for d in $(broadcast_container_writable_dirs); do
    [ -d "/opt/broadcast/$d" ] || continue
    if [ -n "$(find "/opt/broadcast/$d" \( ! -user "$BROADCAST_CONTAINER_UID" -o ! -group "$BROADCAST_CONTAINER_GID" \) -print -quit 2>/dev/null)" ]; then
      return 0
    fi
  done
  return 1
}

# Re-asserts container-uid ownership on the container-written directories.
#
# The broad `chown -R broadcast:broadcast /opt/broadcast` passes these dirs
# to the host broadcast user, whose uid is 1000 only by coincidence.
# `useradd broadcast` takes the next free uid, and on hosts where uid 1000
# is already occupied (most cloud images ship a default uid-1000 user like
# ubuntu/admin/ec2-user) broadcast lands on 1001+. The dirs are mode 755
# (owner-only write), so every container write then fails: the dashboard's
# Upgrade button writes no trigger file (silent no-op, customer report
# 2026-08-21), uploads error, and Thruster cannot persist its certificate.
# Call this after ANY broad chown of /opt/broadcast.
#
# Touches only paths whose owner is wrong. This runs on every upgrade while
# the service is stopped, and app/storage can hold a large upload tree, so
# a blanket chown -R would add to downtime for no gain once things are right.
#
# Never silent: a chown that does not take (read-only or immutable
# filesystem) is reported by name and returned as failure. broadcast.sh runs
# under set -e, so callers that must carry on append `|| true` once the
# warning has been printed.
chown_container_writable_dirs() {
  local d failed=""
  for d in $(broadcast_container_writable_dirs); do
    [ -d "/opt/broadcast/$d" ] || continue
    if ! find "/opt/broadcast/$d" \( ! -user "$BROADCAST_CONTAINER_UID" -o ! -group "$BROADCAST_CONTAINER_GID" \) \
         -exec chown "${BROADCAST_CONTAINER_UID}:${BROADCAST_CONTAINER_GID}" {} + ; then
      failed="$failed $d"
    fi
  done

  # The runtime secret is read, not written, by the containers, but a broad chown takes it from
  # them in the same way (see repair_plugin_runtime_secret)
  if declare -F repair_plugin_runtime_secret >/dev/null && ! repair_plugin_runtime_secret; then
    failed="$failed secrets/plugin_runtime_secret"
  fi

  if [ -n "$failed" ]; then
    echo -e "\e[31mWarning: could not give the app container (uid ${BROADCAST_CONTAINER_UID}) ownership of:${failed}.\e[0m" >&2
    echo -e "\e[31mUntil this is fixed the app cannot write uploads, upgrade triggers or TLS certificates. Is the filesystem read-only or immutable? Check: stat -c %u /opt/broadcast/app/triggers\e[0m" >&2
    return 1
  fi
  return 0
}

# The env files hold secrets: .env the registry login, app/.env the database password and the
# Rails keys, db/.env the database password. broadcast.service runs `docker compose` as the
# broadcast user (every version of the unit has User=broadcast), and Compose reads all three. So
# their one correct state is broadcast:broadcast, mode 600: the broadcast user reads them, other
# users do not. Other env files an admin adds (for example one named in
# docker-compose.override.yml) are not in this list and are never changed.
BROADCAST_ENV_FILES="/opt/broadcast/.env /opt/broadcast/app/.env /opt/broadcast/db/.env"

# 0 when the broadcast user can read the file. Asked as that user, so the directories above the
# file and any ACL count too. runuser is in /usr/sbin, which root's cron PATH does not include.
broadcast_user_can_read() {
  local runuser_bin="" candidate
  for candidate in "$(command -v runuser 2>/dev/null || true)" /usr/sbin/runuser /sbin/runuser; do
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then
      runuser_bin="$candidate"
      break
    fi
  done
  if [ -n "$runuser_bin" ]; then
    "$runuser_bin" -u broadcast -- test -r "$1" 2>/dev/null
  else
    su -s /bin/sh -c "test -r '$1'" broadcast 2>/dev/null
  fi
}

# Gives one env file the state above. The service must keep running whatever state the server is
# in, so this fails safe: when the owner cannot be changed, the file stays as it is; when the
# broadcast user cannot read the file afterwards, its previous owner and mode come back. Each
# case prints a warning. A file that is already right is not touched. Never fails; returns 2 for
# a symlink, which it does not follow (secure_env_files names those).
secure_env_file() {
  local f="$1" state owner mode names
  [ -L "$f" ] && return 2
  [ -f "$f" ] || return 0
  state=$(stat -c '%u:%g %a %U:%G' "$f" 2>/dev/null) || return 0
  read -r owner mode names <<< "$state"
  [ "$names" = "broadcast:broadcast" ] && [ "$mode" = "600" ] && return 0

  if [ "$names" != "broadcast:broadcast" ] && ! chown broadcast:broadcast "$f" 2>/dev/null; then
    echo -e "\e[33mWarning: could not give $f to the broadcast user; it stays as it was.\e[0m"
    return 0
  fi
  [ "$mode" = "600" ] || chmod 600 "$f" 2>/dev/null || true

  if ! broadcast_user_can_read "$f"; then
    chown "$owner" "$f" 2>/dev/null || true
    chmod "$mode" "$f" 2>/dev/null || true
    echo -e "\e[33mWarning: the broadcast user cannot read $f after the change (check the file and its directories), so its previous owner and mode ($owner, $mode) are back.\e[0m"
  fi
  return 0
}

# install, upgrade, the nightly update, restore, fix, start, restart and recovery call this. A
# server without a broadcast user is left as it is.
secure_env_files() {
  id broadcast >/dev/null 2>&1 || return 0
  local f links=""
  for f in $BROADCAST_ENV_FILES; do
    secure_env_file "$f" || links="$links $f"
  done
  if [ -n "$links" ]; then
    echo -e "\e[33mNote: these env files are symlinks, so their owner and mode were left as they are:$links\e[0m"
  fi
  return 0
}

# Rewriting an env file in place (`cat new > file`) empties it first: a full disk or a crash in
# the middle leaves it empty or cut short, and with it the registry login or the database
# password. env_file_rewrite writes the new content to a temp file in the same directory, gives it
# the owner and mode above, and moves it over the old file in one step.
#   env_file_rewrite FILE COMMAND [ARG...]
# COMMAND reads the current content on stdin (nothing when FILE does not exist) and prints the new
# content. When it fails, or a write fails, FILE stays as it was and this returns 1.
env_file_rewrite() {
  local target="$1" tmp
  shift
  tmp=$(umask 077 && mktemp "$(dirname "$target")/.env.tmp.XXXXXX") || return 1
  if [ -f "$target" ]; then
    "$@" < "$target" > "$tmp"
  else
    "$@" < /dev/null > "$tmp"
  fi || { rm -f "$tmp"; return 1; }
  # Nothing to change (the nightly runs write the same content): leave the content as it is, but
  # still put the owner and mode right (an older validate_license left .env root:root 644)
  if [ -f "$target" ] && cmp -s "$tmp" "$target"; then
    rm -f "$tmp"
    if id broadcast >/dev/null 2>&1; then
      secure_env_file "$target" || true
    fi
    return 0
  fi
  env_file_commit "$tmp" "$target"
}

# Moves a complete temp file (same directory) over an env file; see env_file_rewrite.
env_file_commit() {
  local tmp="$1" target="$2" state
  # A symlink stays a symlink: the content goes through it, the owner and mode stay as they are
  if [ -L "$target" ]; then
    if cat "$tmp" > "$target"; then
      rm -f "$tmp"
      return 0
    fi
    rm -f "$tmp"
    return 1
  fi

  if id broadcast >/dev/null 2>&1 && chown broadcast:broadcast "$tmp" 2>/dev/null; then
    chmod 600 "$tmp"
  elif [ -f "$target" ] && state=$(stat -c '%u:%g %a' "$target" 2>/dev/null); then
    # The broadcast user cannot have it: keep the owner and mode the file has now
    chown "${state% *}" "$tmp" 2>/dev/null || true
    chmod "${state#* }" "$tmp" 2>/dev/null || true
  else
    chmod 644 "$tmp"
  fi
  # Fail safe: the service reads this file as the broadcast user
  if id broadcast >/dev/null 2>&1 && ! broadcast_user_can_read "$tmp"; then
    chmod 644 "$tmp" 2>/dev/null || true
    echo -e "\e[33mWarning: $target is now readable by every user, because the broadcast user could not read it otherwise.\e[0m"
  fi

  sync "$tmp" 2>/dev/null || true
  if ! mv -f "$tmp" "$target"; then
    rm -f "$tmp"
    return 1
  fi
  return 0
}

check_installation_domain() {
  if [ -f /opt/broadcast/.domain ]; then
    return
  fi

  while true; do
    echo -e "\e[32mPlease enter the domain name for this server (eg. broadcast.example.com): \e[0m"
    prompt_read installation_domain
    if [ -z "$installation_domain" ]; then
      echo
      echo -e "\e[31mDomain name cannot be empty. Please try again.\e[0m"
      echo
    elif ! echo "$installation_domain" | grep -qE '^[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$'; then
      echo
      echo -e "\e[31m'$installation_domain' is not a valid domain name. Please try again.\e[0m"
      echo
    else
      echo "$installation_domain" > /opt/broadcast/.domain
      break
    fi
  done
}

# read for the interactive prompts. At end of input (stdin is /dev/null or a
# closed pipe, as under `curl | bash` or an SSH command with no terminal)
# there is no one to answer, so say so and stop instead of exiting silently.
prompt_read() {
  if ! IFS= read -r "$1"; then
    echo
    echo -e "\e[31mNo input available to answer the prompt (no terminal).\e[0m" >&2
    echo "Run the installer from a terminal, or create /opt/broadcast/.domain and /opt/broadcast/.license first." >&2
    exit 1
  fi
}

check_license() {
  if [ ! -f /opt/broadcast/.license ]; then
    ask_license
  fi
}

ask_license() {
  local license_file="/opt/broadcast/.license"
  local domain_file="/opt/broadcast/.domain"
  while true; do
    echo
    echo -e "\e[32mPlease enter your license key: \e[0m"
    prompt_read license_key
    if [ -z "$license_key" ]; then
      echo
      echo -e "\e[31mLicense key cannot be empty. Please try again.\e[0m"
      echo
    else
      echo
      echo -e "\e[34mYou entered: $license_key\e[0m"
      echo -e "\e[33mIs this correct? (y/n): \e[0m"
      prompt_read confirm
      if [[ $confirm =~ ^[Yy]$ ]]; then
        local domain=$(cat "$domain_file")
        echo
        echo -e "\e[34mConfirm you want to install for the domain [$domain] with license key [$license_key]?\e[0m"
        echo -e "\e[33mProceed with installation? [y/n]\e[0m"
        prompt_read install_confirm
        if [[ $install_confirm =~ ^[Yy]$ ]]; then
          echo
          echo "$license_key" > "$license_file"
          if validate_license; then
            echo
            echo -e "\e[33mPlease point your domain to the IP address of this server.\e[0m"
            echo -e "\e[33mThis is crucial for the proper functioning of your Broadcast installation.\e[0m"
            echo -e "\e[33mYou can do this by updating your domain's DNS settings to point to this server's IP address.\e[0m"
            echo
            echo -e "\e[33mIf you need further instructions, please see https://sendbroadcast.net/installation\e[0m"
            echo
            echo -e "\e[1;31m** DO THIS BEFORE PROCEEDING **\e[0m"
            echo
            echo -e "\e[1;31mOnce you've completed this step, press enter to continue...\e[0m"
            prompt_read _
            break
          else
            rm -f "$license_file"
          fi
        else
          rm -f "$domain_file"
          rm -f "$license_file"
          echo -e "\e[31mInstallation cancelled. Let's start over.\e[0m"
        fi
      else
        echo -e "\e[33mLet's try again.\e[0m"
      fi
    fi
  done
}

validate_license() {
  local license_file="/opt/broadcast/.license"
  local domain_file="/opt/broadcast/.domain"
  local response
  local http_code

  # Check if jq is installed
  if ! command -v jq &> /dev/null; then
    echo "jq is not installed. Installing..."
    apt_get update && apt_get install -y jq
  fi

  if [ ! -f "$license_file" ]; then
    echo "License file not found."
    return 1
  fi

  local license_key=$(cat "$license_file")
  local domain=$(cat "$domain_file")

  # Single curl call capturing both HTTP status code and response body
  local tmpfile=$(mktemp)
  http_code=$(curl -s -w "%{http_code}" -o "$tmpfile" -X POST -H "Content-Type: application/json" -d "{\"key\":\"$license_key\", \"domain\":\"$domain\"}" https://sendbroadcast.net/license/check)
  response=$(cat "$tmpfile")
  rm -f "$tmpfile"

  # A 401 is a wrong key, unless the body says the key is valid but already
  # used on every server it allows (the license server adds that reason).
  if [ "$http_code" = "401" ]; then
    if echo "$response" | grep -q '"error":"server_limit_reached"'; then
      local used total limit=""
      used=$(echo "$response" | grep -oE '"servers_used":[0-9]+' | grep -oE '[0-9]+$' || true)
      total=$(echo "$response" | grep -oE '"servers_total":[0-9]+' | grep -oE '[0-9]+$' || true)
      [ -n "$used" ] && [ -n "$total" ] && limit=" ($used of $total)"
      echo -e "\e[31mThis license key is already used on every server it allows$limit. Aborted.\e[0m"
      echo -e "\e[33mRemove a server from the license on https://sendbroadcast.net/dashboard, or use another key.\e[0m"
    else
      echo -e "\e[31mInvalid license key. Aborted.\e[0m"
    fi
    return 1
  fi

  if [ "$http_code" != "200" ]; then
    echo -e "\e[31mUnexpected HTTP response ($http_code) during license validation. Aborted.\e[0m"
    return 1
  fi

  # Validate that response is valid JSON before parsing
  if ! echo "$response" | jq empty 2>/dev/null; then
    echo -e "\e[31mInvalid response from license server. Aborted.\e[0m"
    return 1
  fi

  # Parse the JSON response
  local registry_url=$(echo "$response" | jq -r '.registry_url')
  local registry_login=$(echo "$response" | jq -r '.registry_login')
  local registry_password=$(echo "$response" | jq -r '.registry_password')

  # Validate all required fields are present and non-empty
  if [ -z "$registry_url" ] || [ "$registry_url" = "null" ]; then
    echo -e "\e[31mUnexpected error during license validation. Aborted.\e[0m"
    return 1
  fi

  if [ -z "$registry_login" ] || [ "$registry_login" = "null" ]; then
    echo -e "\e[31mMissing registry login in license response. Aborted.\e[0m"
    return 1
  fi

  if [ -z "$registry_password" ] || [ "$registry_password" = "null" ]; then
    echo -e "\e[31mMissing registry password in license response. Aborted.\e[0m"
    return 1
  fi

  echo -e "\e[32mLicense key valid!\e[0m"

  # Replace, never append: validate_license is run casually for its
  # summary, and blind appends would grow .env with duplicate credentials.
  # The new .env replaces the old one in one step (env_file_rewrite).
  if ! env_file_rewrite /opt/broadcast/.env _registry_env_lines; then
    echo -e "\e[31mError: could not write /opt/broadcast/.env (is the disk full?). It is unchanged.\e[0m"
    return 1
  fi

  print_license_summary "$response" "$domain"

  return 0
}

# .env with the registry login replaced (stdin: the current .env). Reads the registry_* locals of
# validate_license.
_registry_env_lines() {
  grep -v "^BROADCAST_REGISTRY_" || [ $? -eq 1 ] || return 1
  printf 'BROADCAST_REGISTRY_URL=%s\nBROADCAST_REGISTRY_LOGIN=%s\nBROADCAST_REGISTRY_PASSWORD=%s\n' \
    "$registry_url" "$registry_login" "$registry_password"
}

# Operator summary from the enriched /license/check response. Every field
# is optional — older server responses simply skip the summary, so this
# degrades cleanly during rollout. Sensitive values arrive pre-masked.
print_license_summary() {
  local response="$1"
  local this_domain="$2"

  local license_name
  license_name=$(echo "$response" | jq -r '.license_name // empty')
  [ -z "$license_name" ] && return 0

  local license_status key_masked buyer_name buyer_email servers_total servers_used
  local monitoring latest_version other_domains installed_version
  license_status=$(echo "$response" | jq -r '.license_status // empty')
  key_masked=$(echo "$response" | jq -r '.license_key_masked // empty')
  buyer_name=$(echo "$response" | jq -r '.buyer_name // empty')
  buyer_email=$(echo "$response" | jq -r '.buyer_email // empty')
  servers_total=$(echo "$response" | jq -r '.servers_total // empty')
  servers_used=$(echo "$response" | jq -r '.servers_used // empty')
  # tostring, not '// empty': a false value must survive (false // empty
  # yields empty in jq, which would silently drop the disabled state)
  monitoring=$(echo "$response" | jq -r '.monitoring_enabled | tostring')
  latest_version=$(echo "$response" | jq -r '.latest_version // empty')
  other_domains=$(echo "$response" | jq -r '.domains[]? // empty' | grep -vx "$this_domain" | paste -sd ', ' -)

  echo
  echo -e "\e[1mLicense details\e[0m"
  echo "  License:     $license_name${license_status:+ ($license_status)}"
  if [ -n "$buyer_name" ]; then
    echo "  Buyer:       $buyer_name${buyer_email:+ <$buyer_email>}"
  fi
  [ -n "$key_masked" ] && echo "  Key:         $key_masked"
  if [ -n "$servers_total" ] && [ -n "$servers_used" ]; then
    echo "  Servers:     $servers_used of $servers_total used"
  fi
  echo "  This server: $this_domain (registered)"
  [ -n "$other_domains" ] && echo "  Also registered: $other_domains"

  if [ -n "$latest_version" ]; then
    installed_version=$(cat /opt/broadcast/.current_version 2>/dev/null || echo "")
    if [ "$installed_version" = "$latest_version" ]; then
      echo "  Version:     $installed_version — up to date"
    elif [ -n "$installed_version" ]; then
      echo -e "  Version:     $installed_version — \e[33mupdate available: $latest_version\e[0m (./broadcast.sh upgrade)"
    else
      echo "  Version:     latest release is $latest_version"
    fi
  fi

  case "$monitoring" in
    true)  echo "  Monitoring:  enabled for this server" ;;
    false) echo "  Monitoring:  disabled — enable it on the Servers page of your sendbroadcast.net dashboard" ;;
  esac
  echo
}

# Exports the BROADCAST_REGISTRY_* credentials from .env. Parsed line by
# line rather than `export $(... | xargs)`, which split a value containing a
# space into separate words and broke the export.
load_registry_info() {
  if [ ! -f /opt/broadcast/.env ]; then
    echo -e "\e[31mEnvironment file not found. Please validate your license first.\e[0m"
    return 1
  fi
  local line key
  while IFS= read -r line || [ -n "$line" ]; do
    key="${line%%=*}"
    case "$key" in
      BROADCAST_REGISTRY_URL|BROADCAST_REGISTRY_LOGIN|BROADCAST_REGISTRY_PASSWORD)
        export "$key=${line#*=}"
        ;;
    esac
  done < /opt/broadcast/.env
}

# Logs the broadcast user into the image registry. The password goes in on
# stdin: inside the `su -c` command string it was visible to every user in
# the process list for as long as the login took.
registry_login() {
  local url="$1" login="$2" password="$3"
  printf '%s\n' "$password" | su - broadcast -c "docker login '$url' -u '$login' --password-stdin"
}

# apt-get that never stops at a question. Without this a fresh 24.04 server
# can hold an unattended install at a needrestart or debconf dialog. sudo
# resets the environment, so the variables go through env inside sudo; the
# lock timeout waits out the unattended-upgrades run a new server starts at
# first boot instead of failing on its lock.
apt_get() {
  sudo env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a \
    apt-get -o DPkg::Lock::Timeout=600 \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"
}

# Adds the root cron entry for `broadcast.sh <command>` unless one is there,
# so running the installer again does not schedule every job twice.
ensure_cron_entry() {
  local schedule="$1" command="$2"
  if crontab -l 2>/dev/null | grep -q "broadcast.sh $command "; then
    return 0
  fi
  (crontab -l 2>/dev/null || true; echo "$schedule /opt/broadcast/broadcast.sh $command >> /opt/broadcast/logs/cron/$command.log 2>&1") | crontab -
}

# Version validation helpers for semantic version format checking
validate_semantic_version() {
  local version="$1"
  if [ -z "$version" ]; then
    return 1
  fi
  
  # Check semantic version format: x.y.z with optional pre-release and build metadata
  if echo "$version" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9\.-]+)?(\+[a-zA-Z0-9\.-]+)?$'; then
    return 0
  else
    return 1
  fi
}

get_current_version() {
  if [ -f "/opt/broadcast/.current_version" ]; then
    cat /opt/broadcast/.current_version
  else
    echo "unknown"
  fi
}

# NOTE: compare_versions lives in restore.sh (return-code API: 0 equal,
# 1 first-greater, 2 first-less). A second string-API definition ("equal"/
# "less"/"greater") used to sit here with ZERO callers — restore.sh is
# sourced after common.sh, so its definition silently won anyway. Removed
# to prevent anyone coding against the shadowed API.

# Version history tracking for upgrade/downgrade audit trail
log_version_change() {
  local operation="$1"    # "upgrade" or "downgrade"
  local from_version="$2"
  local to_version="$3"
  local timestamp=$(date "+%Y-%m-%d %H:%M:%S")
  local history_file="/opt/broadcast/.version_history"
  
  # Create history file if it doesn't exist
  if [ ! -f "$history_file" ]; then
    echo "# Broadcast Version History" > "$history_file"
    echo "# Format: TIMESTAMP | OPERATION | FROM_VERSION | TO_VERSION" >> "$history_file"
  fi
  
  # Append version change to history
  echo "$timestamp | $operation | $from_version | $to_version" >> "$history_file"
  
  # Keep only the last 100 entries to prevent file from growing too large
  tail -102 "$history_file" > "${history_file}.tmp" && mv "${history_file}.tmp" "$history_file"
}

get_version_history() {
  local history_file="/opt/broadcast/.version_history"
  if [ -f "$history_file" ]; then
    cat "$history_file"
  else
    echo "No version history available"
  fi
}

ENCRYPTION_KEY_NAMES="ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT"

# Prints the encryption variables that app/.env does not set to a value: the
# name is absent, or present with nothing after the "=" (the manual .env
# sample ships them that way). Prints nothing when all three have a value.
encryption_keys_missing() {
  local app_env_file="${1:-/opt/broadcast/app/.env}"
  local name
  for name in $ENCRYPTION_KEY_NAMES; do
    grep -qE "^${name}=.+" "$app_env_file" 2>/dev/null || echo "$name"
  done
}

# Generates a value for each encryption variable that has none. A variable
# that already has a value is never changed: data may be encrypted with it,
# and a new key would make that data unreadable. Filling the others is safe,
# because the app uses the env keys only when all three have a value.
generate_encryption_keys() {
  local app_env_file="/opt/broadcast/app/.env"

  if [ ! -f "$app_env_file" ]; then
    echo -e "\e[31mError: app/.env not found. Is Broadcast installed?\e[0m"
    return 1
  fi

  local missing
  missing=$(encryption_keys_missing "$app_env_file")
  if [ -z "$missing" ]; then
    echo -e "\e[32mActive Record encryption keys already exist in app/.env.\e[0m"
    echo -e "\e[33mTo regenerate, remove the existing keys from app/.env first.\e[0m"
    return 0
  fi

  echo -e "\e[33mGenerating Active Record encryption keys...\e[0m"
  if ! env_file_rewrite "$app_env_file" _fill_encryption_keys "$missing"; then
    echo -e "\e[31mError: could not write app/.env (is the disk full?). It is unchanged.\e[0m"
    return 1
  fi

  echo -e "\e[32mEncryption keys generated and added to app/.env.\e[0m"
  echo -e "\e[33mRestart Broadcast for changes to take effect: ./broadcast.sh restart\e[0m"
}

# app/.env with a value for each name in $1 (stdin: the current app/.env). An empty "NAME=" line
# is dropped so the new value is the only one; every other line stays.
_fill_encryption_keys() {
  local names name value
  # One line for awk -v, which does not take a newline in a value
  names=$(echo $1)
  awk -v names="$names" 'BEGIN { n = split(names, a, " "); for (i = 1; i <= n; i++) empty[a[i] "="] = 1 } !($0 in empty)' || return 1
  for name in $names; do
    value=$(openssl rand -hex 16) && [ -n "$value" ] || return 1
    echo "${name}=${value}" || return 1
  done
}

change_installation_domain() {
  local current_domain_file="/opt/broadcast/.domain"
  local current_domain=""
  
  if [ -f "$current_domain_file" ]; then
    current_domain=$(cat "$current_domain_file")
    echo -e "\e[34mCurrent installation domain: $current_domain\e[0m"
  else
    echo -e "\e[33mNo current domain found.\e[0m"
  fi
  
  echo
  echo -e "\e[32mEnter the new installation domain (e.g., broadcast.newdomain.com): \e[0m"
  read -r new_domain
  
  # Validate domain input
  if [ -z "$new_domain" ]; then
    echo -e "\e[31mError: Domain cannot be empty.\e[0m"
    return 1
  fi
  
  # Basic domain format validation
  if ! echo "$new_domain" | grep -qE '^[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$'; then
    echo -e "\e[31mError: Invalid domain format.\e[0m"
    return 1
  fi
  
  # Confirm the change
  echo
  echo -e "\e[33mYou are about to change the installation domain from:\e[0m"
  echo -e "\e[31m  FROM: $current_domain\e[0m"
  echo -e "\e[32m  TO:   $new_domain\e[0m"
  echo
  echo -e "\e[31mWARNING: This will restart all Broadcast services and update SSL certificates.\e[0m"
  echo -e "\e[33mAre you sure you want to proceed? (y/N): \e[0m"
  read -r confirm
  
  if [[ ! $confirm =~ ^[Yy]$ ]]; then
    echo -e "\e[33mOperation cancelled.\e[0m"
    return 0
  fi
  
  echo -e "\e[33mProcessing domain change...\e[0m"
  
  # Update domain files first (while services are running)
  echo "$new_domain" > "$current_domain_file"
  echo -e "\e[32mUpdated primary domain file (.domain).\e[0m"
  
  # Update .other_domains if it exists (remove the old primary domain if present)
  local other_domains_file="/opt/broadcast/.other_domains"
  if [ -f "$other_domains_file" ]; then
    # Remove the old domain from .other_domains if it exists there
    grep -v "^$current_domain$" "$other_domains_file" > "$other_domains_file.tmp" && mv "$other_domains_file.tmp" "$other_domains_file"
    echo -e "\e[32mUpdated other domains file (.other_domains).\e[0m"
  fi
  
  # Update TLS_DOMAIN in app/.env
  local app_env_file="/opt/broadcast/app/.env"
  if [ -f "$app_env_file" ]; then
    # Check if there are additional domains
    if [ -f "$other_domains_file" ] && [ -s "$other_domains_file" ]; then
      local other_domains=$(cat "$other_domains_file" | tr '\n' ',' | sed 's/,$//')
      # Update TLS_DOMAIN with new primary domain plus other domains
      sed -i "s/^TLS_DOMAIN=.*/TLS_DOMAIN=$new_domain,$other_domains/" "$app_env_file"
      echo -e "\e[32mUpdated TLS_DOMAIN with primary + additional domains.\e[0m"
    else
      # Update TLS_DOMAIN with just the new domain
      sed -i "s/^TLS_DOMAIN=.*/TLS_DOMAIN=$new_domain/" "$app_env_file"
      echo -e "\e[32mUpdated TLS_DOMAIN with primary domain only.\e[0m"
    fi
  else
    echo -e "\e[31mWarning: Could not find app/.env file.\e[0m"
  fi
  
  # Update Rails database directly (while services are still running)
  echo -e "\e[33mUpdating database record...\e[0m"
  su - broadcast -c "cd /opt/broadcast && docker compose exec app bin/rails runner \"Installation.first&.update!(hosted_domain: '$new_domain')\""
  echo -e "\e[32mDatabase record updated.\e[0m"
  
  # Ensure proper ownership
  chown -R broadcast:broadcast /opt/broadcast
  # Re-assert container-writable dirs after the broad chown (see above);
  # a failure is already printed, and the domain change should still finish
  chown_container_writable_dirs || true
  # The env files: broadcast:broadcast, mode 600 (see secure_env_files)
  secure_env_files
  
  # Restart services to pick up new SSL certificates and configuration
  echo -e "\e[33mRestarting Broadcast services to apply changes...\e[0m"
  systemctl restart broadcast
  
  # Log the change
  local timestamp=$(date "+%Y-%m-%d %H:%M:%S")
  echo "$timestamp | domain_change | $current_domain | $new_domain" >> /opt/broadcast/.domain_history
  
  echo
  echo -e "\e[32mInstallation domain successfully changed to: $new_domain\e[0m"
  echo -e "\e[33mServices are restarting. New SSL certificates will be generated automatically.\e[0m"
  echo -e "\e[33mPlease ensure your DNS points to this server before accessing the new domain.\e[0m"
  
  return 0
}

# The upgrade status for the app's in-app status bar (the app reads it: UpgradeStatus in the
# broadcast repo). One JSON object in app/triggers/upgrade-status.json, written whole (temp file +
# mv) so the app never reads half a file:
#   write_upgrade_status STATE [VERSION] [EXTRA]
# STATE: deferred, downloading, restarting, done or failed. EXTRA: more JSON members, built by the
# caller from numbers and upgrade_status_safe values only, for example '"jobs":1,"sending":2'.
# The bar is a convenience: this never fails the caller.
upgrade_status_safe() {
  printf '%s' "${1:-}" | tr -cd 'A-Za-z0-9._-'
}

write_upgrade_status() {
  local state="$1" version extra="${3:-}" dir="/opt/broadcast/app/triggers" json tmp
  version=$(upgrade_status_safe "${2:-}")
  json=$(printf '{"state":"%s","version":"%s",%s"at":"%s"}' "$(upgrade_status_safe "$state")" "$version" \
    "${extra:+$extra,}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)")
  mkdir -p "$dir" 2>/dev/null || return 0
  tmp=$(mktemp "$dir/.upgrade-status.XXXXXX" 2>/dev/null) || return 0
  { printf '%s\n' "$json" > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$dir/upgrade-status.json"; } || rm -f "$tmp"
  return 0
}
