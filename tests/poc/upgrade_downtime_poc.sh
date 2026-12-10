#!/bin/bash

# Proof of concept (branch upgrade-downtime-poc): what a browser sees during an upgrade.
#
# One Vagrant VM (Ubuntu 24.04, QEMU) with this working tree installed the real way. A probe in the
# VM requests /up every 0.2 s during each upgrade, as a browser refresh would, and records:
#   closed  nothing listens on port 80 (the browser shows "This site can't be reached")
#   page    Thruster's 502 with public/502.html ("Broadcast is starting", polls and reloads)
#   empty   a 502 with no page
#   up      200
#
# Test images are built IN THE VM on top of the installed release image, so no image is built from
# source and no registry is needed:
#   poc-base  release + a 20 s test migration                (no change: the baseline)
#   poc-a     release + a 20 s test migration + the change     (bin/boot, public/502.html,
#   poc-b     the same, with the next 20 s test migration       Thruster 0.1.28, CMD thrust bin/boot)
# The change comes from the broadcast repo's working tree (BROADCAST_REPO, default ../broadcast).
#
# Runs (the scripts of this working tree: the upgrade never stops the service, downloads first and
# recreates every service but postgres):
#   R0  time of a real download of an older release image (the download the old upgrade did while
#       the site was down; the lab skips it, because its images are local)
#   R1  release  -> poc-a        the first upgrade onto the change (the release image still boots
#                                the old way, the new one starts Thruster first)
#   R2  poc-a    -> poc-b        the change on both sides
#   R3  poc-b    -> poc-missing  a failed upgrade (no such image): the fail-safe keeps poc-b serving
# poc-base (the release + a test migration, no change) is built for a manual baseline run.
# Results of the first runs (2026-12-09, old scripts, systemctl stop/start): internal/TODO.md in
# the broadcast repo ("Better upgrade experience").
#
# Usage: tests/poc/upgrade_downtime_poc.sh [--no-cleanup]
# Needs BROADCAST_LICENSE_KEY (tests/smoke/.smoke-test.env), Vagrant, QEMU, vagrant-qemu.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$(dirname "$SCRIPT_DIR")")"
BROADCAST_REPO="${BROADCAST_REPO:-$(dirname "$PROJECT_ROOT")/broadcast}"
# shellcheck source=../smoke/lib/smoke_vm.sh
source "$PROJECT_ROOT/tests/smoke/lib/smoke_vm.sh"

NO_CLEANUP=false
[ "${1:-}" = "--no-cleanup" ] && NO_CLEANUP=true

WORK_DIR="${POC_WORK_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/upgrade-poc.XXXXXX")}"
VAGRANT_DIR="$WORK_DIR/vm"
OVERLAY_DIR="$WORK_DIR/overlay"
RESULTS_DIR="$WORK_DIR/results"
mkdir -p "$OVERLAY_DIR" "$RESULTS_DIR"

log() { echo "[poc $(date +%H:%M:%S)] $*"; }

vm() { smoke_root "$1" 2>&1 | smoke_redact; return "${PIPESTATUS[0]}"; }

cleanup() {
  if [ "$NO_CLEANUP" = true ]; then
    log "VM kept: cd $VAGRANT_DIR && vagrant destroy -f"
    return
  fi
  (cd "$VAGRANT_DIR" 2>/dev/null && vagrant destroy -f >/dev/null 2>&1) || true
}
trap cleanup EXIT

# --- Credentials (same source as the smoke test) ---------------------------------------------------
env_file="$PROJECT_ROOT/tests/smoke/.smoke-test.env"
if [ -z "${BROADCAST_LICENSE_KEY:-}" ] && [ -f "$env_file" ]; then
  BROADCAST_LICENSE_KEY=$(sed -n 's/^BROADCAST_LICENSE_KEY=//p' "$env_file" | tr -d '[:space:]')
fi
[ -n "${BROADCAST_LICENSE_KEY:-}" ] || { echo "BROADCAST_LICENSE_KEY is required"; exit 1; }
license_json=$(curl -s -X POST -H "Content-Type: application/json" \
  -d "{\"key\":\"${BROADCAST_LICENSE_KEY}\", \"domain\":\"smoke-test.local\"}" https://sendbroadcast.net/license/check)
REG_URL=$(printf '%s' "$license_json" | python3 -c "import sys,json; print(json.load(sys.stdin)['registry_url'])")
REG_LOGIN=$(printf '%s' "$license_json" | python3 -c "import sys,json; print(json.load(sys.stdin)['registry_login'])")
REG_PASSWORD=$(printf '%s' "$license_json" | python3 -c "import sys,json; print(json.load(sys.stdin)['registry_password'])")
smoke_redact_add "$BROADCAST_LICENSE_KEY" "$REG_LOGIN" "$REG_PASSWORD"

# --- The overlay: the broadcast change plus the test migrations ------------------------------------
cp "$BROADCAST_REPO/public/502.html" "$OVERLAY_DIR/502.html"
cp "$BROADCAST_REPO/bin/boot" "$OVERLAY_DIR/boot"
for n in 1 2 3; do
  cat > "$OVERLAY_DIR/2026120900000${n}_poc_slow_${n}.rb" <<EOF
# Test migration of the upgrade downtime POC: makes the migration window long enough to see.
class PocSlow${n} < ActiveRecord::Migration[8.1]
  def up = sleep(20)
  def down; end
end
EOF
done
cat > "$OVERLAY_DIR/Dockerfile.base" <<'EOF'
ARG BASE
FROM ${BASE}
ARG MIGRATION
COPY --chown=1000:1000 ${MIGRATION} /rails/db/migrate/
EOF
cat > "$OVERLAY_DIR/Dockerfile.change" <<'EOF'
ARG BASE
FROM ${BASE}
ARG MIGRATIONS
COPY --chown=1000:1000 502.html /rails/public/502.html
COPY --chown=1000:1000 boot /rails/bin/boot
COPY --chown=1000:1000 ${MIGRATIONS} /rails/db/migrate/
RUN gem install thruster --version 0.1.28
CMD ["thrust", "bin/boot"]
EOF

# The probe: one line per request, "<ms since start> <class> <http code>"
cat > "$OVERLAY_DIR/probe.sh" <<'EOF'
#!/bin/bash
out="$1"; : > "$out"; start=$(date +%s%3N)
while [ ! -f /tmp/probe.stop ]; do
  code=$(curl -s -o /tmp/probe.body -w '%{http_code}' -m 1 http://127.0.0.1/up 2>/dev/null || true)
  [ -z "$code" ] && code=000
  case "$code" in
    000) class=closed ;;
    200) class=up ;;
    502) if grep -q "Broadcast is starting" /tmp/probe.body 2>/dev/null; then class=page; else class=empty; fi ;;
    *)   class="http$code" ;;
  esac
  echo "$(( $(date +%s%3N) - start )) $class $code" >> "$out"
  sleep 0.2
done
EOF

# --- VM --------------------------------------------------------------------------------------------
extra=$(cat <<VAGRANTEOF
  config.vm.synced_folder "${PROJECT_ROOT}", "/tmp/broadcast-repo", type: "rsync", rsync__exclude: [".git/", "tests/smoke/.smoke-test.env"]
  config.vm.synced_folder "${OVERLAY_DIR}", "/tmp/poc", type: "rsync"
  config.vm.provision "shell", inline: <<-SHELL
    rm -rf /opt/broadcast && mkdir -p /opt/broadcast && cp -a /tmp/broadcast-repo/. /opt/broadcast/
  SHELL
VAGRANTEOF
)
smoke_write_vagrantfile "$VAGRANT_DIR" 24.04 50124 broadcast-upgrade-poc "$extra"
log "Starting the VM (log: $WORK_DIR/vagrant-up.log)"
smoke_vagrant_up "$VAGRANT_DIR" "$WORK_DIR/vagrant-up.log"

log "Preparing and running the installer (the release image)"
vm "mkdir -p /opt/broadcast/{app,db,ssl,logs,logs/cron}
echo smoke-test.local > /opt/broadcast/.domain
echo '${BROADCAST_LICENSE_KEY}' > /opt/broadcast/.license
printf 'BROADCAST_REGISTRY_URL=%s\nBROADCAST_REGISTRY_LOGIN=%s\nBROADCAST_REGISTRY_PASSWORD=%s\n' '${REG_URL}' '${REG_LOGIN}' '${REG_PASSWORD}' > /opt/broadcast/.env
sed -i 's/sudo reboot/echo SMOKE_TEST_SKIP_REBOOT/' /opt/broadcast/scripts/install.sh
chmod +x /opt/broadcast/broadcast.sh; chmod -R o+rX /opt/broadcast/db/init-scripts
command -v git >/dev/null || (apt-get update -qq && apt-get install -y -qq git)
cd /opt/broadcast && rm -rf .git && git init -q -b poc && git add -A && git -c user.email=poc@test.local -c user.name=poc commit -qm poc-tree
git clone --bare -q /opt/broadcast /opt/broadcast-upstream.git && git remote add origin /opt/broadcast-upstream.git
git config branch.poc.remote origin && git config branch.poc.merge refs/heads/poc && git fetch -q origin" > "$WORK_DIR/prepare.log"
vm "cd /opt/broadcast && BROADCAST_NO_REBOOT=1 ./broadcast.sh install" > "$WORK_DIR/install.log" 2>&1 || {
  log "Install failed: tail of $WORK_DIR/install.log"; tail -30 "$WORK_DIR/install.log"; exit 1; }
smoke_redact_vm_secrets 2>/dev/null || true

log "HTTP only for the lab (smoke-test.local has no certificate): TLS_DOMAIN= (empty), restart"
vm "sed -i 's/^TLS_DOMAIN=.*/TLS_DOMAIN=/' /opt/broadcast/app/.env && systemctl restart broadcast"
vm "for i in \$(seq 1 90); do [ \"\$(curl -s -o /dev/null -w '%{http_code}' -m 2 http://127.0.0.1/up)\" = 200 ] && exit 0; sleep 2; done; exit 1" \
  || { log "The app did not answer /up after the install"; exit 1; }

# --- Images and the lab's pull shim ----------------------------------------------------------------
log "Building the test images in the VM on top of the release image"
vm "set -e; cd /tmp/poc; . /opt/broadcast/.image; repo=\${DOCKER_IMAGE%:*}
docker build -q -f Dockerfile.base   --build-arg BASE=\$DOCKER_IMAGE --build-arg MIGRATION=20261209000001_poc_slow_1.rb -t \$repo:poc-base .
docker build -q -f Dockerfile.change --build-arg BASE=\$DOCKER_IMAGE --build-arg MIGRATIONS='20261209000001_poc_slow_1.rb' -t \$repo:poc-a-tmp .
printf 'FROM %s\nCOPY --chown=1000:1000 20261209000002_poc_slow_2.rb /rails/db/migrate/\n' \$repo:poc-a-tmp | docker build -q -f - -t \$repo:poc-a .
printf 'FROM %s\nCOPY --chown=1000:1000 20261209000003_poc_slow_3.rb /rails/db/migrate/\n' \$repo:poc-a | docker build -q -f - -t \$repo:poc-b .
# docker image prune -af (the post-upgrade cleanup) keeps an image that a container uses, also a
# stopped one: one stopped container per test image keeps them for the later runs.
for t in 3.16.1 poc-base poc-a poc-b; do docker image inspect \$repo:\$t >/dev/null 2>&1 && docker create -q --name keep-\$t \$repo:\$t true >/dev/null; done
docker images \$repo" > "$RESULTS_DIR/images.txt"

# The lab's images exist only in the VM: "docker compose pull" becomes a no-op. Everything else is
# the real docker.
vm "cat > /usr/local/bin/docker <<'EOF'
#!/bin/bash
if [ \"\$1\" = compose ] && printf '%s\n' \"\$@\" | grep -qx pull; then echo 'POC: pull skipped (local test image)'; exit 0; fi
exec /usr/bin/docker \"\$@\"
EOF
chmod 755 /usr/local/bin/docker; install -m 755 /tmp/poc/probe.sh /usr/local/bin/poc-probe"

# --- Runs ------------------------------------------------------------------------------------------
summarize() {
  # Prints the segments of a probe file: class, from, to, length (seconds)
  awk 'NR==1{c=$2; s=$1; p=$1; next} $2!=c{printf "  %-7s %6.1f s -> %6.1f s  (%5.1f s)\n", c, s/1000, p/1000, (p-s)/1000; c=$2; s=$1} {p=$1}
       END{printf "  %-7s %6.1f s -> %6.1f s  (%5.1f s)\n", c, s/1000, p/1000, (p-s)/1000}' "$1"
  awk '{n[$2]++} END{for (k in n) printf "  total %-7s %5.1f s\n", k, n[k]*0.2}' "$1" | sort
}

run_upgrade() {
  local name="$1" target="$2" env="$3"
  log "$name: upgrade to $target ${env:+($env)}"
  vm "rm -f /tmp/probe.stop; nohup poc-probe /tmp/$name.probe >/dev/null 2>&1 &"
  sleep 2
  local t0; t0=$(date +%s)
  vm "cd /opt/broadcast && $env ./broadcast.sh upgrade $target --force" > "$RESULTS_DIR/$name.upgrade.log" 2>&1 \
    || log "$name: upgrade exited non-zero (see $RESULTS_DIR/$name.upgrade.log)"
  vm "for i in \$(seq 1 150); do [ \"\$(curl -s -o /dev/null -w '%{http_code}' -m 2 http://127.0.0.1/up)\" = 200 ] && break; sleep 1; done; sleep 3; touch /tmp/probe.stop"
  sleep 1
  log "$name: done in $(( $(date +%s) - t0 )) s"
  vm "cat /tmp/$name.probe" > "$RESULTS_DIR/$name.probe"
  vm "/usr/bin/docker ps --format '{{.Names}} {{.Image}} {{.Status}}'; /usr/bin/docker logs --tail 200 app 2>&1 | grep -v '\"Request\"\|Unable to proxy' | tail -15" > "$RESULTS_DIR/$name.state.txt" || true
  grep -q '^app .*Up' "$RESULTS_DIR/$name.state.txt" || log "$name: WARNING app is not Up, see $RESULTS_DIR/$name.state.txt"
  { echo "$name ($target${env:+, $env})"; summarize "$RESULTS_DIR/$name.probe"; echo; } | tee -a "$RESULTS_DIR/summary.txt"
}

log "R0: a real download of an older release image (what the baseline does while the site is down)"
vm "set -a; . /opt/broadcast/.image; set +a; old=\${DOCKER_IMAGE%:*}:3.16.0
s=\$(date +%s); su - broadcast -c \"/usr/bin/docker pull -q \$old\" >/dev/null; echo \"R0 real download of \$old: \$(( \$(date +%s) - s )) s\"
/usr/bin/docker image inspect -f '{{.Size}}' \$old | awk '{printf \"R0 image size: %.0f MB\n\", \$1/1000000}'" | tee -a "$RESULTS_DIR/summary.txt"
echo >> "$RESULTS_DIR/summary.txt"

run_upgrade R1 poc-a ""
run_upgrade R2 poc-b ""

log "R2 checks: the systemd unit and the containers after the recreate beside the unit"
vm "echo \"broadcast.service: \$(systemctl is-active broadcast), restarts: \$(systemctl show -p NRestarts --value broadcast)\"
/usr/bin/docker ps --format '{{.Names}} {{.Image}} {{.Status}}'
journalctl -u broadcast --since '-5 min' --no-pager | tail -15" | tee "$RESULTS_DIR/R2.checks.txt"

run_upgrade R3 poc-missing ""
log "R3 checks: a failed upgrade exits non-zero and poc-b keeps serving"
vm "echo \"image pin: \$(cat /opt/broadcast/.image | head -1)\"
/usr/bin/docker ps --format '{{.Names}} {{.Image}} {{.Status}}'" | tee "$RESULTS_DIR/R3.checks.txt"
grep -q 'Previous version restarted' "$RESULTS_DIR/R3.upgrade.log" && echo "R3: fail-safe message present" | tee -a "$RESULTS_DIR/R3.checks.txt"

log "A page other than /up during the window serves the same 502 page (any refresh, any path):"
vm "curl -s -o /dev/null -w 'GET / after the upgrades -> %{http_code}\n' http://127.0.0.1/ || true"

log "Results in $RESULTS_DIR"
cat "$RESULTS_DIR/summary.txt"
