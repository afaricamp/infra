#!/usr/bin/env bats
# Integration: claude-jail and its open proxy (Squid). A real proxy and real
# networks (all named claudetest-*), real connections to the internet: the
# public internet passes, your LAN, this host and every private address do
# not, and the jail has no route of its own. JAIL_TEST_OFFLINE=1 skips it.

load helpers

setup_file() {
  require_podman
  [ "${JAIL_TEST_OFFLINE:-0}" != 1 ] || skip "JAIL_TEST_OFFLINE=1"
  build_jail_image
  start_open_proxy
}

teardown_file() {
  remove_open_proxy
  remove_test_volumes
}

setup() {
  require_podman
  [ "${JAIL_TEST_OFFLINE:-0}" != 1 ] || skip "JAIL_TEST_OFFLINE=1"
  setup_project
}

# via_proxy METHOD TARGET: first line of the proxy's answer, sent from inside
# claude-jail with bash's /dev/tcp. CONNECT host:port, or GET http://...
via_proxy() {
  jail bash -c '
    hp=${HTTPS_PROXY#http://}
    exec 3<>"/dev/tcp/${hp%:*}/${hp##*:}" || exit 99
    if [ "$1" = CONNECT ]; then
      printf "CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n" "$2" "$2" >&3
    else
      h=${2#http://}; h=${h%%/*}
      printf "GET %s HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n" "$2" "$h" >&3
    fi
    IFS= read -r line <&3
    echo "${line%$'"'"'\r'"'"'}"' _ "$1" "$2"
}

@test "open proxy: public hosts pass, over HTTPS and plain HTTP" {
  via_proxy CONNECT api.anthropic.com:443
  contains "$output" " 200 "
  via_proxy CONNECT github.com:443
  contains "$output" " 200 "
  via_proxy GET http://example.com/
  contains "$output" " 200 "
}

@test "open proxy: curl in the jail goes through it by itself" {
  # A whole TLS handshake through the tunnel, to the host the jail cannot do
  # without. Any HTTP status will do (/ answers 404): what matters is that
  # one comes back. Not example.com: some networks reset TLS to it.
  jail curl -sS -o /dev/null -w '%{http_code}' https://api.anthropic.com/
  if [ "$status" -ne 0 ] || ! [[ $output =~ ^[1-5][0-9][0-9]$ ]]; then
    echo "curl: status $status, output: $output" >&2
    jail bash -c 'env | grep -i _proxy; command -v curl; curl --version | head -n 1; curl -v -o /dev/null https://api.anthropic.com/ 2>&1 | tail -n 25'
    echo "$output" >&2
    false
  fi
}

@test "open proxy: Node's own fetch and corepack go through it by themselves" {
  # Node reads HTTPS_PROXY only with NODE_USE_ENV_PROXY=1, which the launcher
  # sets. corepack, in an empty COREPACK_HOME, has to fetch pnpm from the
  # registry: what happens when a project asks for a pnpm the cache lacks.
  jail node -e 'fetch("https://api.anthropic.com/").then(r => console.log(r.status)).catch(e => { console.error(String(e.cause || e)); process.exit(1) })'
  if [ "$status" -ne 0 ] || ! [[ $output =~ ^[1-5][0-9][0-9]$ ]]; then
    echo "node fetch: status $status, output: $output" >&2
    false
  fi
  jail bash -c 'export COREPACK_HOME="$(mktemp -d)" && corepack pnpm@10.34.7 --version'
  if [ "$status" -ne 0 ] || [ "$(tail -n 1 <<<"$output")" != 10.34.7 ]; then
    echo "corepack: status $status, output: $output" >&2
    false
  fi
}

@test "open proxy: none of the host's DNS servers in the jail, and an init as PID 1" {
  # resolv.conf: only the loopback podman was given, not the host's (the
  # LAN's) servers.
  jail bash -c 'grep "^nameserver" /etc/resolv.conf'
  [ "$status" -eq 0 ]
  [ "$output" = "nameserver 127.0.0.1" ] || { echo "resolv.conf: $output" >&2; false; }
  # podman's init is PID 1, so the jail's orphans are reaped.
  jail bash -c 'tr "\0" " " </proc/1/cmdline'
  [ "$status" -eq 0 ]
  contains "$output" "init"
}

@test "open proxy: the LAN, this host and every private address are refused" {
  local gw
  # This host as podman sees it, and the gateway of a podman network.
  gw="$(podman network inspect -f '{{range .Subnets}}{{.Gateway}}{{end}}' "$JAIL_NET_OPEN_EGRESS")"
  for target in 192.168.1.1:443 192.168.0.1:80 10.0.0.1:443 172.16.0.1:443 100.100.100.100:443 \
                169.254.169.254:80 127.0.0.1:443 "$gw:443" host.containers.internal:443 \
                '[::1]:443' '[fd00::1]:443' '[fe80::1]:443' \
                192.168.1.1.nip.io:443 10.0.0.1.sslip.io:443; do
    via_proxy CONNECT "$target"
    contains "$output" " 403 " || { echo "not refused: $target" >&2; false; }
  done
  via_proxy GET http://192.168.1.1/
  contains "$output" " 403 "
  via_proxy GET http://3232235777/
  contains "$output" " 403 "
}

@test "open proxy: only ports 80 and 443, and CONNECT only to 443" {
  via_proxy CONNECT example.com:22
  contains "$output" " 403 "
  via_proxy CONNECT example.com:80
  contains "$output" " 403 "
  via_proxy GET http://example.com:8080/
  contains "$output" " 403 "
}

@test "open proxy: the jail has no route of its own and no DNS" {
  # Straight to a public address, to this host and to a LAN address: all fail.
  jail bash -c 'for t in 1.1.1.1/443 192.168.1.1/80 169.254.1.2/80; do
                  if timeout 5 bash -c "exec 3<>/dev/tcp/${t%/*}/${t#*/}" 2>/dev/null; then echo "reached $t"; fi
                done
                getent hosts example.com && echo "resolved"; true'
  [ "$status" -eq 0 ]
  not grep -q 'reached\|resolved' <<<"$output"
}

@test "open proxy: a network of its own for each launch, gone at exit" {
  local before
  # Only this launch's: a real claude-jail may be running next to the tests,
  # with a session network of its own.
  before="$(podman network ls -q --filter label=dev-infra.session-pid | sort)"
  jail bash -c 'cat /etc/hosts'
  [ "$status" -eq 0 ]
  contains "$output" "$JAIL_OPEN_PROXY"
  # Nothing of the session is left, and the proxy is back on its own network.
  [ "$(podman network ls -q --filter label=dev-infra.session-pid | sort)" = "$before" ]
  [ "$(podman container inspect -f '{{len .NetworkSettings.Networks}}' "$JAIL_OPEN_PROXY")" -eq 1 ]
}

@test "open proxy: two jails at once do not see each other" {
  # The other jail writes its address into the project, the one folder both
  # sides see (it is the jail's working directory), and serves HTTP on 8000
  # (python3 is in the full image).
  local other="$PROJ/other.addr" log="$BATS_TEST_TMPDIR/other.log"
  (cd "$PROJ" && "$REPO/claude-jail/launch_claude.sh" bash -c \
     'hostname -I > other.addr.tmp && mv other.addr.tmp other.addr; exec timeout 30 python3 -m http.server 8000') >"$log" 2>&1 &
  local pid=$!
  for _ in $(seq 60); do [ -s "$other" ] && break; sleep 0.5; done
  [ -s "$other" ] || { echo "the other jail wrote no address; its output:" >&2; cat "$log" >&2; false; }
  sleep 2
  local addr; addr="$(awk '{print $1}' "$other")"
  # Not directly (another network), and not through the proxy (a private address).
  jail bash -c 'timeout 5 bash -c "exec 3<>/dev/tcp/$1/8000" 2>/dev/null && echo reached; true' _ "$addr"
  local direct="$output"
  via_proxy GET "http://$addr:8000/"
  local proxied="$output"
  # The other jail ends by itself (timeout 30), and its launcher cleans up.
  wait "$pid" 2>/dev/null || true
  not grep -q reached <<<"$direct"
  contains "$proxied" " 403 "
}

@test "open proxy: the proxy itself runs read-only, as an unprivileged user, without capabilities" {
  [ "$(podman container inspect -f '{{.HostConfig.ReadonlyRootfs}}' "$JAIL_OPEN_PROXY")" = true ]
  [ "$(podman exec "$JAIL_OPEN_PROXY" id -un)" = proxy ]
  [ -z "$(podman container inspect -f '{{range .EffectiveCaps}}{{.}} {{end}}' "$JAIL_OPEN_PROXY" | tr -d ' ')" ]
}
