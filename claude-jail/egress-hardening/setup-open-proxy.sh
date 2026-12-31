#!/bin/bash
# =============================================================================
# 'make open-proxy': builds and starts the open proxy of claude-jail
# ($JAIL_OPEN_PROXY, Squid): the public internet on ports 80 and 443, never
# your LAN, this host or any other private address. See "The open proxy" in
# common.sh and squid.conf.
#
# The proxy runs on an outbound network of its own ($JAIL_NET_OPEN_EGRESS)
# with no other container on it. It has no leg on any internal network:
# each claude-jail connects it to the network of its own launch, and
# disconnects it at exit.
#
# Run it once, and again after changing squid.conf or to pick up Ubuntu's
# updates of Squid (NO_CACHE=1). It refuses while a claude-jail runs: those
# use this proxy, and replacing it would cut them off. After a reboot the
# proxy is left stopped; the next claude-jail starts it.
# =============================================================================
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
# Only for the shared names and helpers; no guard applies here.
# shellcheck source=../common.sh
source ../common.sh

running="$(podman ps -q --filter "label=dev-infra.open-proxy=$JAIL_OPEN_PROXY" 2>/dev/null || true)"
if [ -n "$running" ]; then
  jail_die "a claude-jail is running and goes out through $JAIL_OPEN_PROXY." \
    "Exit it first ('podman ps --filter label=dev-infra.open-proxy' lists them), then run this again."
fi

# 1) Its outbound network: a normal bridge, with nothing else on it.
podman network exists "$JAIL_NET_OPEN_EGRESS" ||
  podman network create --label dev-infra.open-proxy-net=1 "$JAIL_NET_OPEN_EGRESS" >/dev/null

# 2) The image, from Ubuntu's squid package and squid.conf (checked at build).
jail_build -t "$JAIL_OPEN_PROXY_IMAGE" -f Containerfile.open .

# 3) The proxy: unprivileged, read-only, without capabilities, with limits,
#    and its log capped (every request is a line in it: podman logs).
podman run -d --replace --name "$JAIL_OPEN_PROXY" \
  --label dev-infra.open-proxy-net=1 \
  --log-opt max-size=10m \
  --security-opt no-new-privileges \
  --cap-drop ALL \
  --read-only \
  --tmpfs /tmp:rw,size=16m,mode=1777 \
  --tmpfs /run:rw,size=1m,mode=1777 \
  --pids-limit 256 \
  --memory 256m --memory-swap 256m \
  --network "$JAIL_NET_OPEN_EGRESS" \
  "$JAIL_OPEN_PROXY_IMAGE" >/dev/null

# 4) It answers, or it says why not.
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if [ "$(podman container inspect -f '{{.State.Running}}' "$JAIL_OPEN_PROXY" 2>/dev/null)" != true ]; then
    podman logs --tail 20 "$JAIL_OPEN_PROXY" >&2 || true
    jail_die "the open proxy stopped right after starting (its last lines are above)."
  fi
  if podman logs "$JAIL_OPEN_PROXY" 2>&1 | grep -q 'Accepting HTTP Socket connections'; then
    echo "OK. Open proxy '$JAIL_OPEN_PROXY' is up: the public internet on ports 80 and 443, no private addresses."
    echo "Its log, one line per request: podman logs -f $JAIL_OPEN_PROXY"
    exit 0
  fi
  sleep 1
done
podman logs --tail 20 "$JAIL_OPEN_PROXY" >&2 || true
jail_die "the open proxy did not say it was listening within 10s (its last lines are above)."
