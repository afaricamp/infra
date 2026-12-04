#!/bin/sh
# Entry point of the API key proxy image (Containerfile.auth).
# The key comes in as ANTHROPIC_API_KEY (podman --env-file, from the file
# 'make claude-auth' keeps on the host). It is written into nginx's config on
# the tmpfs, mode 600, and left out of nginx's environment. As in
# cache-entrypoint.sh, the DNS server is read from resolv.conf here, since
# nginx only looks names up at run time through a 'resolver'.
set -eu

key="${ANTHROPIC_API_KEY:-}"
unset ANTHROPIC_API_KEY
case "$key" in
  '')
    echo "claude-auth: no ANTHROPIC_API_KEY; put it in the key file and run 'make claude-auth' again" >&2
    exit 1 ;;
  *[!A-Za-z0-9_-]*)
    echo "claude-auth: ANTHROPIC_API_KEY holds characters an API key does not (quotes, spaces?)" >&2
    exit 1 ;;
esac

ns="$(awk '/^nameserver/ { print $2; exit }' /etc/resolv.conf)"
if [ -z "$ns" ]; then
  echo "claude-auth: no nameserver in /etc/resolv.conf; start it on the egress network (make claude-auth)" >&2
  exit 1
fi
case "$ns" in *:*) ns="[$ns]" ;; esac
printf 'resolver %s valid=300s ipv6=off;\n' "$ns" > /tmp/resolver.conf

umask 077
printf 'proxy_set_header x-api-key "%s";\n' "$key" > /tmp/key.conf
unset key
exec nginx -e stderr -c /etc/nginx/claude-auth.conf -g 'daemon off;'
