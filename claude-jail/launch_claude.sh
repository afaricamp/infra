#!/bin/bash
# =============================================================================
# Launcher for Claude Code in a hardened Podman container, with the PUBLIC
# INTERNET through the open proxy and no route to your LAN or this host
# ('make open-proxy' once; see "The open proxy" in common.sh).
#
# For egress restricted to Anthropic only, use these instead:
#   claude-jail/egress-hardening/setup-egress.sh   (once)
#   claude-jail/egress-hardening/launch_claude_jailed.sh
#
# The hardening flags, limits, mounts and guards live in claude-jail/common.sh
# (shared with the jailed launcher).
#
# RULE: run this from a single project directory under $DEV_PROJECTS
#       (the :z relabel is recursive; common.sh refuses anything else).
# =============================================================================
set -euo pipefail

# shellcheck source=common.sh
source "$(dirname "$(readlink -f "$0")")/common.sh"

jail_guard
jail_settings
jail_check_volumes
jail_project_flags

# Network: an internal one for this launch, with the open proxy as the only
# way out (jail_open_proxy, below). pasta and slirp4netns gave the jail a
# route to your LAN and to this host, so they are no longer an option.
if [ -n "${JAIL_NETWORK:-}" ]; then
  jail_die "$JAIL_FROM_NETWORK: claude-jail no longer picks a network ($JAIL_NETWORK)." \
    "It goes out through the open proxy only, with no route to your LAN: remove 'network' from the profile (or unset JAIL_NETWORK)."
fi

# The API key proxy ('make claude-auth') is for claude-jailed: here Claude
# gets no key, and a login made here would stop claude-jailed.
if [ "$JAIL_AGENT" = claude ] && podman container exists "$JAIL_AUTH" 2>/dev/null; then
  printf 'NOTE: %s holds your API key for claude-jailed only: here Claude has no key.\n' "$JAIL_AUTH" >&2
  printf '      A login made here stays in %s, readable from the jail, and claude-jailed refuses to start then.\n' \
    "${JAIL_VOLUMES[0]}" >&2
fi

# Save the project first, when its profile asks for it ('snapshot = on').
[ "$JAIL_SNAPSHOT" = off ] || jail_snapshot_take

# Report the host-run files Claude changed, when the container exits.
jail_watch_start

# The session's services, then this launch's network with the open proxy;
# both removed again when the jail exits.
jail_services_start
jail_open_proxy

# Arguments are handed to claude: 'claude-jail --resume', 'claude-jail -p ...'
# --init: podman's init (catatonit) is PID 1 and reaps the processes whose
# parent is gone; claude as PID 1 left them as zombies.
podman run --rm --init \
  "${JAIL_FLAGS[@]}" \
  --label dev-infra.open-proxy="$JAIL_OPEN_PROXY" \
  "${JAIL_OPEN_FLAGS[@]}" \
  ${JAIL_SERVICE_FLAGS[@]+"${JAIL_SERVICE_FLAGS[@]}"} \
  "${JAIL_PROJECT_FLAGS[@]}" \
  "$JAIL_IMAGE" "$@"
