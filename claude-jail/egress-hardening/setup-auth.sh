#!/bin/bash
# =============================================================================
# 'make claude-auth': starts the API key proxy for the jailed Claude
# ($JAIL_AUTH, claude-auth). It holds your Anthropic API key and adds it to
# Claude's requests to api.anthropic.com, so the key never enters the jail,
# and it lets through nothing but the Messages API. See "The API key proxy"
# in common.sh and auth-nginx.conf; docs/claude-token-isolation.md says why.
#
# The key stays on this machine, in $JAIL_SECRETS_DIR/claude-auth.env
# (ANTHROPIC_API_KEY=...), mode 600. The first run writes that file and
# stops: put the key in it and run this again. podman reads the file when the
# proxy starts (--env-file), and the proxy writes the key into its config on
# a tmpfs. For API keys from the Claude Console only: the login of a Claude
# subscription may not go through a proxy (Anthropic's terms, see the docs).
#
# Like the cache, the proxy sits on jail-egress, where it reaches
# api.anthropic.com, and joins the network of a jail's proxy on the first
# launch there. Running this again replaces it: a claude-jailed already
# running loses its way to Anthropic until it is started again. After a
# reboot it is left stopped, and claude-jailed refuses to start: 'podman
# start claude-auth', or run this again. 'make claude-auth-down' removes it,
# and claude-jailed uses Claude's own login again.
# Needs the networks and the proxy image of 'make egress'.
# =============================================================================
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"

# shellcheck source=../common.sh
source ../common.sh

KEY_FILE="$JAIL_SECRETS_DIR/claude-auth.env"

podman network exists "$JAIL_NET_EGRESS" ||
  jail_die "network $JAIL_NET_EGRESS does not exist: the API key proxy is for claude-jailed." \
    "Set up the egress proxy first with 'make egress' (or 'make egress-dev'), then run this again."

# The key file: private, outside the projects, one key that looks like one.
# Its value is never printed.
if [ ! -e "$KEY_FILE" ]; then
  "$JAIL_INFRA/claude-jail/secrets.sh" auth
  jail_die "no API key in $KEY_FILE yet." \
    "Put it in that file as ANTHROPIC_API_KEY=sk-ant-api03-..., then run 'make claude-auth' again."
fi
jail_outside_projects "$KEY_FILE" "the key file" \
  "Keep it in ~/.config/dev-infra/secrets, or point JAIL_SECRETS_DIR outside DEV_PROJECTS."
[ -f "$KEY_FILE" ] || jail_die "$KEY_FILE is not a regular file."
jail_private_file "$KEY_FILE" ||
  jail_die "$KEY_FILE is not private: others can read it, or it is not yours." "Make it private with 'chmod 600 $KEY_FILE'."
lines="$(grep -c '^ANTHROPIC_API_KEY=' "$KEY_FILE" || true)"
[ "$lines" -le 1 ] || jail_die "$KEY_FILE sets ANTHROPIC_API_KEY $lines times; keep one line."
grep -qE '^ANTHROPIC_API_KEY=.' "$KEY_FILE" ||
  jail_die "no API key in $KEY_FILE yet." \
    "Put it in that file as ANTHROPIC_API_KEY=sk-ant-api03-..., then run 'make claude-auth' again."
if grep -q '^ANTHROPIC_API_KEY=sk-ant-oat' "$KEY_FILE"; then
  jail_die "the key in $KEY_FILE is the token of a Claude subscription, not an API key." \
    "Anthropic's terms do not let a proxy hold it. Use an API key from the Claude Console."
fi
grep -qE '^ANTHROPIC_API_KEY=[A-Za-z0-9_-]+$' "$KEY_FILE" ||
  jail_die "the ANTHROPIC_API_KEY line in $KEY_FILE holds characters an API key does not (quotes, spaces?)." \
    "Write it as ANTHROPIC_API_KEY=sk-ant-api03-..., with nothing else on the line."

podman build -t "$JAIL_AUTH_IMAGE" -f Containerfile.auth .

# On the egress network only: the jails' networks come at their first launch.
# Read-only root: it only writes to /tmp, where the key goes. Its log lists
# every request, never a header.
podman run -d --replace --name "$JAIL_AUTH" \
  --log-opt max-size=10m \
  --userns keep-id:uid=1000,gid=1000 \
  --security-opt no-new-privileges \
  --cap-drop ALL \
  --read-only \
  --tmpfs /tmp:rw,size=64m,mode=1777 \
  --pids-limit 64 \
  --memory 256m \
  --memory-swap 256m \
  --network "$JAIL_NET_EGRESS" \
  --env-file "$KEY_FILE" \
  "$JAIL_AUTH_IMAGE" >/dev/null

# Its entry point, or nginx, stops at once on a key or a config it cannot
# use: watched for two seconds (JAIL_AUTH_WAIT_TRIES half seconds, for the
# tests).
state="" tries="${JAIL_AUTH_WAIT_TRIES:-4}"
while :; do
  state="$(podman container inspect -f '{{.State.Status}}' "$JAIL_AUTH" 2>/dev/null || true)"
  if [ "$state" != running ] || [ "$tries" -le 0 ]; then break; fi
  tries=$((tries - 1))
  sleep 0.5
done
if [ "$state" != running ]; then
  podman logs --tail 5 "$JAIL_AUTH" >&2 || true
  jail_die "the API key proxy '$JAIL_AUTH' did not stay up (its log is above)."
fi

echo
echo "OK. API key proxy '$JAIL_AUTH' is up: http://$JAIL_AUTH:8080 -> api.anthropic.com"
echo "    (POST /v1/messages and count_tokens only), with the key in $KEY_FILE."
echo "The next claude-jailed uses it: Claude gets a placeholder, and its proxy no longer"
echo "lets Anthropic through. Stop it with: make claude-auth-down"
if podman image exists "$JAIL_IMAGE" 2>/dev/null; then
  status=0
  jail_auth_login || status=$?
  if [ "$status" = 0 ]; then
    echo
    echo "NOTE: the volume ${JAIL_VOLUMES[0]} holds a Claude login, which the jail could read."
    echo "      claude-jailed refuses to start until you log out: claude-jail auth logout"
  fi
fi
