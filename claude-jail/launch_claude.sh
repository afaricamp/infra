#!/bin/bash
# =============================================================================
# Launcher for Claude Code in a hardened Podman container (NORMAL NETWORK).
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

# Network: by default, whatever your podman uses for rootless containers
# (pasta on podman >= 5, slirp4netns before). Force one with JAIL_NETWORK, or
# network in the project's profile (jail_settings checks it).
# Either way this mode has a normal route out: the internet and your LAN.
NETWORK_FLAGS=()
[ -n "${JAIL_NETWORK:-}" ] && NETWORK_FLAGS=(--network "$JAIL_NETWORK")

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

# Arguments are handed to claude: 'claude-jail --resume', 'claude-jail -p ...'
podman run --rm \
  "${JAIL_FLAGS[@]}" \
  ${NETWORK_FLAGS[@]+"${NETWORK_FLAGS[@]}"} \
  "${JAIL_PROJECT_FLAGS[@]}" \
  "$JAIL_IMAGE" "$@"
