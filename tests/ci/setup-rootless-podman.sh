#!/bin/bash
# =============================================================================
# Prepares a GitHub Actions Ubuntu runner for the tests: rootless podman with
# netavark/aardvark-dns, and a systemd user session so cgroup v2 limits
# (--memory, --pids-limit) work rootless, as they do on a desktop.
#
# CI ONLY: it resets podman storage and changes sysctls. It refuses to run
# anywhere else.
# =============================================================================
set -euo pipefail

if [ "${GITHUB_ACTIONS:-}" != true ]; then
  echo "ERROR: this script is for GitHub Actions runners only (it wipes podman storage)." >&2
  exit 1
fi

# apt_get LIMIT ARGS...: apt-get with a time limit, apt's own retries and up
# to three tries. A mirror that stops answering once kept 'apt-get update'
# silent for ten minutes, until the job's own timeout cancelled it; now a try
# gives up after LIMIT seconds and the next one starts.
apt_get() {
  local limit="$1" try
  shift
  for try in 1 2 3; do
    sudo timeout "$limit" apt-get -o Acquire::Retries=3 -o Acquire::http::Timeout=30 \
      -o Acquire::https::Timeout=30 "$@" && return 0
    echo "apt-get $1 failed or took more than $limit s (try $try of 3)" >&2
    [ "$try" -eq 3 ] || sleep 5
  done
  return 1
}

set -x
apt_get 120 update -qq
# catatonit: the init of podman run --init (claude-jail uses it); the runner's
# podman may come without it.
apt_get 300 install -y -qq podman netavark aardvark-dns uidmap catatonit bats make python3 >/dev/null

# Ubuntu 24.04 restricts unprivileged user namespaces through AppArmor, which
# breaks rootless podman.
sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0 || true

# Subordinate IDs for keep-id (the runner user is not UID 1000, which is good:
# it exercises the UID mapping for real).
grep -q "^$USER:" /etc/subuid || sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "$USER"

# netavark, not CNI: aardvark-dns resolves container names on custom networks,
# which jailed mode needs to find the proxy.
mkdir -p ~/.config/containers
printf '[network]\nnetwork_backend = "netavark"\n' > ~/.config/containers/containers.conf

# A systemd user manager, so podman uses the systemd cgroup manager and the
# memory/pids controllers are delegated to this user.
sudo loginctl enable-linger "$USER"
uid="$(id -u)"
for _ in $(seq 30); do
  [ -S "/run/user/$uid/bus" ] && break
  sleep 1
done
# Without the bus podman falls back to cgroupfs, the limits test skips, and a
# skip fails nothing: stop here instead.
if [ ! -S "/run/user/$uid/bus" ]; then
  echo "ERROR: the systemd user bus (/run/user/$uid/bus) did not appear in 30 s: no cgroup limits rootless." >&2
  exit 1
fi
export XDG_RUNTIME_DIR="/run/user/$uid"
export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus"
echo "XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR" >> "$GITHUB_ENV"
echo "DBUS_SESSION_BUS_ADDRESS=$DBUS_SESSION_BUS_ADDRESS" >> "$GITHUB_ENV"

podman system reset -f >/dev/null 2>&1 || true
podman system migrate || true
podman info --format 'podman {{.Version.Version}}, network {{.Host.NetworkBackend}}, cgroups {{.Host.CgroupsVersion}} via {{.Host.CgroupManager}}'
cat "/sys/fs/cgroup/user.slice/user-$uid.slice/user@$uid.service/cgroup.controllers" || true
