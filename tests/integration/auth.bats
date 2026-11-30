#!/usr/bin/env bats
# Integration: the API key proxy of jailed mode ('make claude-auth'). A real
# proxy, a real claude-auth holding a fake key, real networks (all named
# claudetest-*), and real requests to api.anthropic.com: Anthropic's own
# "invalid x-api-key" shows that the key claude-auth holds was used, since
# the jail only ever had a placeholder. JAIL_TEST_OFFLINE=1 skips it.

load helpers

FAKE_KEY=sk-ant-api03-not-a-real-key-claudetest

setup_file() {
  require_podman
  [ "${JAIL_TEST_OFFLINE:-0}" != 1 ] || skip "JAIL_TEST_OFFLINE=1"
  build_jail_image
  "$REPO/claude-jail/egress-hardening/setup-egress.sh" >/dev/null
  export JAIL_SECRETS_DIR="$BATS_FILE_TMPDIR/secrets"
  (umask 077 && mkdir -p "$JAIL_SECRETS_DIR" &&
    printf 'ANTHROPIC_API_KEY=%s\n' "$FAKE_KEY" > "$JAIL_SECRETS_DIR/claude-auth.env")
  "$REPO/claude-jail/egress-hardening/setup-auth.sh" >/dev/null
}

teardown_file() {
  local p
  podman rm -f "$JAIL_AUTH" "$JAIL_PROXY" >/dev/null 2>&1 || true
  for p in $(podman ps -aq --filter "label=dev-infra.proxy-group=$JAIL_PROXY" 2>/dev/null); do
    podman rm -f "$p" >/dev/null 2>&1 || true
  done
  for p in $(podman network ls -q --filter "label=dev-infra.proxy-group=$JAIL_PROXY" 2>/dev/null); do
    podman network rm -f "$p" >/dev/null 2>&1 || true
  done
  podman network rm -f "$JAIL_NET_INTERNAL" "$JAIL_NET_EGRESS" >/dev/null 2>&1 || true
  remove_test_volumes
}

setup() {
  require_podman
  [ "${JAIL_TEST_OFFLINE:-0}" != 1 ] || skip "JAIL_TEST_OFFLINE=1"
  setup_project
}

# to_auth METHOD PATH [BETA]: the status line and the last line of the body
# of a request sent from inside the jail to ANTHROPIC_BASE_URL, with the
# placeholder token the jail has (and anthropic-beta: BETA).
to_auth() {
  jail_jailed bash -c '
    hp=${ANTHROPIC_BASE_URL#http://}
    exec 3<>"/dev/tcp/${hp%:*}/${hp##*:}" || exit 99
    beta=""
    [ -z "$3" ] || beta="anthropic-beta: $3"$'"'"'\r\n'"'"'
    printf "%s %s HTTP/1.1\r\nHost: %s\r\nAuthorization: Bearer %s\r\nanthropic-version: 2023-06-01\r\n%scontent-type: application/json\r\ncontent-length: 2\r\nConnection: close\r\n\r\n{}" \
      "$1" "$2" "$hp" "$ANTHROPIC_AUTH_TOKEN" "$beta" >&3
    tr -d "\r" <&3 | sed -n "1p; \$p"' _ "$1" "$2" "${3:-}"
}

# via_proxy HOST:PORT: the jail's own proxy's answer to a CONNECT.
via_proxy() {
  jail_jailed bash -c '
    hp=${HTTPS_PROXY#http://}
    exec 3<>"/dev/tcp/${hp%:*}/${hp##*:}" || exit 99
    printf "CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n" "$1" "$1" >&3
    IFS= read -r line <&3
    echo "${line%$'"'"'\r'"'"'}"' _ "$1"
}

@test "the jail has a placeholder and claude-auth's address; Anthropic answers for the key claude-auth holds" {
  jail_jailed bash -c 'echo "url=$ANTHROPIC_BASE_URL token=$ANTHROPIC_AUTH_TOKEN quiet=$CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"
    echo "settings=$CLAUDE_STUB_SETTINGS"
    env | grep -c "$1" || true' _ "$FAKE_KEY"
  echo "$output"
  [ "$status" -eq 0 ]
  contains "$output" "API key: held by $JAIL_AUTH"
  contains "$output" "url=http://$JAIL_AUTH:8080 token=held-by-claude-auth quiet=1"
  contains "$output" 'settings={"skipWebFetchPreflight":true}'
  # The key is nowhere in the jail's environment.
  [ "$(tail -n 1 <<<"$output")" = 0 ]

  to_auth POST '/v1/messages?beta=true'
  echo "$output"
  contains "$output" " 401 "
  contains "$output" '"message":"invalid x-api-key"'
  contains "$output" '"request_id":"req_'
  to_auth POST /v1/messages/count_tokens
  contains "$output" '"message":"invalid x-api-key"'
}

@test "claude-auth refuses everything else: other paths and methods, and the MCP connector; it answers the warm-up probe itself" {
  local req
  for req in "GET /v1/models" "POST /v1/files" "POST /v1/messages/batches" "GET /v1/messages" "GET /v1/messages/count_tokens" "POST /api/oauth/token"; do
    # shellcheck disable=SC2086
    to_auth $req
    contains "$output" " 403 " || { echo "not refused: $req" >&2; false; }
  done
  to_auth POST /v1/messages mcp-client-2025-11-20
  contains "$output" " 403 "
  to_auth HEAD /api/hello
  contains "$output" " 200 "
}

@test "the jail's own proxy lets no Anthropic host through, nor anything else without an allowlist" {
  local target
  for target in api.anthropic.com:443 claude.ai:443 statsig.anthropic.com:443 example.com:443; do
    via_proxy "$target"
    contains "$output" " 403 " || { echo "not filtered: $target" >&2; false; }
  done
  contains "$output" "Proxy: $JAIL_PROXY-"
  contains "$output" "for this allowlist: none; Anthropic only through $JAIL_AUTH"
}

@test "a project's allowlist goes on its proxy without Anthropic, and claude-auth joins that network too; make egress-prune takes it off" {
  mkdir -p "$JAIL_PROFILES_DIR"
  echo 'allowlist = example.com' > "$JAIL_PROFILES_DIR/svc.conf"
  via_proxy example.com:443
  echo "$output"
  contains "$output" " 200 "
  local name; name="$(sed -nE "s/^Proxy: ($JAIL_PROXY-[0-9a-f]{12}), .*/\1/p" <<<"$output")"
  [ -n "$name" ]
  via_proxy api.anthropic.com:443
  contains "$output" " 403 "
  to_auth POST /v1/messages
  contains "$output" '"message":"invalid x-api-key"'

  local net="$JAIL_NET_INTERNAL-${name##*-}"
  [ -n "$(ip_on "$net" "$JAIL_AUTH")" ]
  run "$REPO/claude-jail/egress-hardening/prune-proxies.sh"
  echo "$output"
  contains "$output" "removed $name"
  not podman network exists "$net"
  [ "$(podman container inspect -f '{{.State.Running}}' "$JAIL_AUTH")" = true ]
}

@test "claude-auth's log lists the requests, never the key or the placeholder" {
  to_auth POST '/v1/messages?beta=true'
  run podman logs "$JAIL_AUTH"
  echo "$output"
  contains "$output" '"POST /v1/messages?beta=true HTTP/1.1" 401'
  not grep -q "$FAKE_KEY\|not-a-real-key\|held-by-claude-auth" <<<"$output"
}

@test "a login in Claude's volume stops claude-jailed until it is gone" {
  jail_jailed true
  [ "$status" -eq 0 ]
  podman run --rm --userns keep-id:uid=1000,gid=1000 --entrypoint sh -v claudetest-home:/h "$JAIL_IMAGE" \
    -c 'echo "{}" > /h/.credentials.json'
  jail_jailed true
  echo "$output"
  [ "$status" -eq 1 ]
  contains "$output" "the volume claudetest-home holds a Claude login, and $JAIL_AUTH holds your API key"
  contains "$output" "claude-jail auth logout"
  podman run --rm --userns keep-id:uid=1000,gid=1000 --entrypoint rm -v claudetest-home:/h "$JAIL_IMAGE" /h/.credentials.json
  jail_jailed true
  [ "$status" -eq 0 ]
}
