#!/usr/bin/env bats
# Unit tests for the per-project allowlist: the 'allowlist' key of a profile
# (or JAIL_ALLOWLIST), the proxy claude-jailed creates for it, and 'make
# egress-prune'. Against the fake podman, which keeps track of the
# per-project proxies it was asked to create and start.

load helpers

setup() {
  setup_projects
  use_stubs
  mkdir -p "$PROJ/.git/hooks" "$JAIL_PROFILES_DIR"
  PROFILE="$JAIL_PROFILES_DIR/svc.conf"
  export STUB_PROXY_RUNNING=true STUB_NETWORKS="jail-internal jail-egress"
  export TMPDIR="$BATS_TEST_TMPDIR/tmp"
  mkdir -p "$TMPDIR"
}

launch()        { run bash -c 'cd "$1" && shift && "$@"' _ "$PROJ" "$REPO/claude-jail/launch_claude.sh" "$@"; }
launch_jailed() { run bash -c 'cd "$1" && shift && "$@"' _ "$PROJ" "$REPO/claude-jail/egress-hardening/launch_claude_jailed.sh" "$@"; }

# proxy_name: the per-project proxy the last launch said it used.
proxy_name() { sed -nE 's/^Proxy: (claude-proxy-[0-9a-f]{12}), .*/\1/p' <<<"$output"; }

# line_of LINE: number of the first podman call that is exactly LINE.
line_of() { grep -nxF -- "$1" "$STUB_LOG" | head -n 1 | cut -d: -f1; }

@test "allowlist: claude-jailed creates the project's proxy, hardened, with Anthropic plus the project's domains" {
  echo 'allowlist = gitlab.example.com Registry.Example.org' > "$PROFILE"
  launch_jailed
  echo "$output"
  [ "$status" -eq 0 ]
  local name; name="$(proxy_name)"
  [ -n "$name" ]
  contains "$output" "Profile: $PROFILE (allowlist)"
  contains "$output" "make egress-log JAIL_PROXY=$name"

  local create; create="$(cat "$STUB_LOG.create")"
  has_pair "$create" --name "$name"
  has_pair "$create" --network jail-egress
  has_pair "$create" --cap-drop ALL
  has_pair "$create" --security-opt no-new-privileges
  has_pair "$create" --userns keep-id:uid=1000,gid=1000
  has_pair "$create" --memory 256m
  has_pair "$create" --log-opt max-size=10m
  has_pair "$create" --label dev-infra.proxy-group=claude-proxy
  [ "$(tail -n 1 <<<"$create")" = claude-egress-proxy ]

  # Its own internal network, made first, with no route out and no DNS.
  local net="jail-internal-${name##*-}"
  local mknet="network create --internal --disable-dns --label dev-infra.proxy-group=claude-proxy $net"
  [ -n "$(line_of "$mknet")" ]
  [ "$(line_of "$mknet")" -lt "$(line_of "start $name")" ]
  # The filter goes in before tinyproxy starts; that network comes last.
  local cp_line; cp_line="$(grep -n "^cp .* $name:/etc/tinyproxy/allowlist\$" "$STUB_LOG" | cut -d: -f1)"
  [ -n "$cp_line" ]
  [ "$cp_line" -lt "$(line_of "start $name")" ]
  [ "$(line_of "start $name")" -lt "$(line_of "network connect $net $name")" ]
  not grep -qx "network connect jail-internal $name" "$STUB_LOG"

  grep -qxF '(^|\.)anthropic\.com$' "$STUB_LOG.cp"
  grep -qxF '(^|\.)gitlab\.example\.com$' "$STUB_LOG.cp"
  grep -qxF '(^|\.)registry\.example\.org$' "$STUB_LOG.cp"
  not grep -q 'github' "$STUB_LOG.cp"
  # tinyproxy runs as UID 1000, and podman cp keeps the mode.
  [ "$(cat "$STUB_LOG.cp.mode")" = "-rw-r--r--" ]

  # The jail runs on that network, not on the one of the main proxy.
  local args; args="$(run_args)"
  has_pair "$args" --network "$net"
  not has_pair "$args" --network jail-internal
  has_pair "$args" --add-host "$name:10.89.0.4"
  has_pair "$args" -e "HTTPS_PROXY=http://$name:8888"
  has_pair "$args" --label "dev-infra.proxy=$name"
  not has_pair "$args" --add-host claude-proxy:10.89.0.2
  # The temporary filter is gone.
  [ -z "$(ls -A "$TMPDIR")" ]
}

@test "allowlist: @dev adds the development allowlist; the same list in another order or case shares the proxy" {
  echo 'allowlist = @dev gitlab.example.com' > "$PROFILE"
  launch_jailed
  [ "$status" -eq 0 ]
  local first; first="$(proxy_name)"
  grep -qxF '(^|\.)github\.com$' "$STUB_LOG.cp"
  grep -qxF '(^|\.)registry\.npmjs\.org$' "$STUB_LOG.cp"
  grep -qxF '(^|\.)gitlab\.example\.com$' "$STUB_LOG.cp"

  echo 'allowlist = GitLab.example.com @dev' > "$PROFILE"
  launch_jailed
  [ "$status" -eq 0 ]
  [ "$(proxy_name)" = "$first" ]
  # It was there and running: not created or started again.
  [ "$(grep -c '^create ' "$STUB_LOG")" -eq 1 ]
  [ "$(grep -cx "start $first" "$STUB_LOG")" -eq 1 ]

  echo 'allowlist = gitlab.example.com' > "$PROFILE"
  launch_jailed
  [ "$status" -eq 0 ]
  [ -n "$(proxy_name)" ]
  [ "$(proxy_name)" != "$first" ]
}

@test "allowlist: a stopped proxy (after a reboot) is started again, not recreated" {
  echo 'allowlist = gitlab.example.com' > "$PROFILE"
  launch_jailed
  local name; name="$(proxy_name)"

  export STUB_LOG="$BATS_TEST_TMPDIR/podman2.log" STUB_PROJECT_PROXIES="$name" STUB_PROJECT_STOPPED=1
  launch_jailed
  [ "$status" -eq 0 ]
  grep -qx "start $name" "$STUB_LOG"
  not grep -q '^create \|^cp ' "$STUB_LOG"
  has_pair "$(run_args)" -e "HTTPS_PROXY=http://$name:8888"
}

@test "allowlist: a proxy left created but never started is never started here: its filter may not be in" {
  echo 'allowlist = gitlab.example.com' > "$PROFILE"
  launch_jailed
  local name; name="$(proxy_name)"

  export STUB_LOG="$BATS_TEST_TMPDIR/podman2.log" STUB_PROJECT_PROXIES="$name"
  export STUB_PROJECT_STOPPED=1 STUB_PROJECT_NEVER_STARTED=1 JAIL_PROXY_WAIT_TRIES=2
  launch_jailed
  [ "$status" -eq 1 ]
  contains "$output" "the proxy $name was created but never started"
  contains "$output" "make egress-prune"
  not grep -q "^start " "$STUB_LOG"
  [ "$(grep -c "inspect -f {{.State.Status}} $name" "$STUB_LOG")" -eq 3 ]
  not podman_ran
}

@test "allowlist: a running proxy that is not on its network yet is waited for" {
  echo 'allowlist = gitlab.example.com' > "$PROFILE"
  launch_jailed
  local name; name="$(proxy_name)"

  # Another launch started it, and connects it after two looks.
  export STUB_LOG="$BATS_TEST_TMPDIR/podman2.log" STUB_PROJECT_PROXIES="$name"
  export STUB_PROJECT_PROXY_IP_AFTER=2 JAIL_PROXY_WAIT_TRIES=3
  launch_jailed
  echo "$output"
  [ "$status" -eq 0 ]
  has_pair "$(run_args)" --add-host "$name:10.89.0.4"

  # It never gets there: the advice is about this proxy, not 'make egress'.
  export STUB_LOG="$BATS_TEST_TMPDIR/podman3.log" STUB_PROJECT_PROXY_IP=
  launch_jailed
  [ "$status" -eq 1 ]
  contains "$output" "the proxy $name runs but is not on its network, jail-internal-${name##*-}"
  contains "$output" "make egress-prune"
  not podman_ran
}

@test "allowlist: a proxy pruned while the snapshot is taken stops the launch, instead of a jail with no way out" {
  echo 'allowlist = gitlab.example.com' > "$PROFILE"
  launch_jailed
  [ "$status" -eq 0 ]
  local name; name="$(proxy_name)"
  rm "$STUB_LOG.run"

  # 'make egress-prune' in another terminal, during the tar.
  mkdir "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/bash\npodman rm -f %s\nexec %s "$@"\n' "$name" "$(command -v tar)" > "$BATS_TEST_TMPDIR/bin/tar"
  chmod +x "$BATS_TEST_TMPDIR/bin/tar"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" JAIL_SNAPSHOT=on launch_jailed
  echo "$output"
  [ "$status" -eq 1 ]
  contains "$output" "the proxy '$name' was removed or replaced while this launch was getting ready"
  not podman_ran
}

@test "allowlist: without the image or the networks of 'make egress', it says so and creates nothing" {
  echo 'allowlist = gitlab.example.com' > "$PROFILE"
  export STUB_NETWORKS="jail-internal"
  launch_jailed
  [ "$status" -eq 1 ]
  contains "$output" "Run 'make egress' once"
  not grep -q '^create \|^network create ' "$STUB_LOG"
  not podman_ran

  export STUB_NETWORKS="jail-internal jail-egress" STUB_IMAGES_MISSING=claude-egress-proxy
  launch_jailed
  [ "$status" -eq 1 ]
  contains "$output" "Run 'make egress' once"
  not podman_ran
}

@test "allowlist: a proxy that cannot be created stops the launch and leaves no temporary file" {
  echo 'allowlist = gitlab.example.com' > "$PROFILE"
  export STUB_CREATE_FAIL=1
  launch_jailed
  [ "$status" -eq 1 ]
  contains "$output" "could not create the proxy claude-proxy-"
  not podman_ran
  [ -z "$(ls -A "$TMPDIR")" ]
}

@test "allowlist: every entry is checked by both launchers, before anything starts" {
  # A '*' is never expanded: with globbing it would become this file's name.
  touch "$PROJ/evil.example.com"
  for bad in 'com' '*' 'x.example.com/path' 'http://x.example.com' 'a_b.example.com' '-x.example.com' 'x..example.com'; do
    echo "allowlist = gitlab.example.com $bad" > "$PROFILE"
    launch
    [ "$status" -eq 1 ] || { echo "accepted: $bad" >&2; false; }
    contains "$output" "allowlist in $PROFILE: '$bad' is not a domain"
    not podman_ran
  done

  echo 'allowlist = @prod' > "$PROFILE"
  launch_jailed
  [ "$status" -eq 1 ]
  contains "$output" "unknown set '@prod'"
  not grep -q '^create ' "$STUB_LOG"
  not podman_ran
}

@test "allowlist: a JAIL_ALLOWLIST of more than one line is refused, so no line reaches the filter unchecked" {
  JAIL_ALLOWLIST="example.com
com" launch_jailed
  [ "$status" -eq 1 ]
  contains "$output" "the allowlist is one line of domains separated by spaces"
  not grep -q '^create ' "$STUB_LOG"
  not podman_ran
}

@test "allowlist: the dependency cache joins the network of the project's proxy, on the first launch there" {
  echo 'allowlist = gitlab.example.com' > "$PROFILE"
  export STUB_CACHE_RUNNING=true
  launch_jailed
  [ "$status" -eq 0 ]
  local name net; name="$(proxy_name)"; net="jail-internal-${name##*-}"
  grep -qx "network connect $net claude-cache" "$STUB_LOG"
  local args; args="$(run_args)"
  has_pair "$args" --add-host claude-cache:10.89.0.3
  has_pair "$args" -e GOPROXY=http://claude-cache:3000,direct
  has_pair "$args" -e NO_PROXY=localhost,127.0.0.1,claude-cache

  # Already there: not connected again.
  launch_jailed
  [ "$status" -eq 0 ]
  [ "$(grep -cx "network connect $net claude-cache" "$STUB_LOG")" -eq 1 ]
  has_pair "$(run_args)" --add-host claude-cache:10.89.0.3

  # One that does not get an address there is a note, as on the main network.
  export STUB_CACHE_IP=
  launch_jailed
  [ "$status" -eq 0 ]
  contains "$output" "is stopped or not on $net"
  not grep -q GOPROXY <<<"$(run_args)"
}

@test "allowlist: JAIL_ALLOWLIST wins over the profile; claude-jail ignores the allowlist" {
  echo 'allowlist = gitlab.example.com' > "$PROFILE"
  JAIL_ALLOWLIST=other.example.net launch_jailed
  [ "$status" -eq 0 ]
  grep -qxF '(^|\.)other\.example\.net$' "$STUB_LOG.cp"
  not grep -q 'gitlab' "$STUB_LOG.cp"

  : > "$STUB_LOG"
  launch
  [ "$status" -eq 0 ]
  not grep -q '^create \|^cp ' "$STUB_LOG"
  not grep -q 'dev-infra.proxy' <<<"$(run_args)"
}

@test "allowlist: without one, claude-jailed uses the main proxy and labels the jail with it" {
  launch_jailed
  [ "$status" -eq 0 ]
  has_pair "$(run_args)" --label dev-infra.proxy=claude-proxy
  has_pair "$(run_args)" -e HTTPS_PROXY=http://claude-proxy:8888
  not grep -q '^create ' "$STUB_LOG"
  not grep -q '^Proxy:' <<<"$output"
}

# --- make egress-prune ----------------------------------------------------------------

@test "make egress-prune: removes the per-project proxies no jail uses and their networks, keeps the others and the main proxy" {
  export STUB_PROJECT_PROXIES="claude-proxy-aaaaaaaaaaaa claude-proxy-bbbbbbbbbbbb"
  export STUB_PROXIES_IN_USE="claude-proxy-bbbbbbbbbbbb"
  # cccc...: a network whose proxy is already gone.
  export STUB_PROJECT_NETS="jail-internal-aaaaaaaaaaaa jail-internal-bbbbbbbbbbbb jail-internal-cccccccccccc"
  run make_repo egress-prune
  [ "$status" -eq 0 ]
  grep -q -- '--filter label=dev-infra.proxy-group=claude-proxy ' "$STUB_LOG"
  grep -qx 'rm -f claude-proxy-aaaaaaaaaaaa' "$STUB_LOG"
  not grep -qx 'rm -f claude-proxy-bbbbbbbbbbbb' "$STUB_LOG"
  not grep -qx 'rm -f claude-proxy' "$STUB_LOG"
  contains "$output" "kept claude-proxy-bbbbbbbbbbbb: a jailed Claude is using it"
  contains "$output" "1 removed, 1 still in use"

  # The proxy goes first, then the cache leaves its network, then the network.
  [ "$(line_of 'rm -f claude-proxy-aaaaaaaaaaaa')" -lt "$(line_of 'network disconnect -f jail-internal-aaaaaaaaaaaa claude-cache')" ]
  [ "$(line_of 'network disconnect -f jail-internal-aaaaaaaaaaaa claude-cache')" -lt "$(line_of 'network rm jail-internal-aaaaaaaaaaaa')" ]
  grep -qx 'network rm jail-internal-cccccccccccc' "$STUB_LOG"
  not grep -q 'jail-internal-bbbbbbbbbbbb' <<<"$(grep '^network \(rm\|disconnect\)' "$STUB_LOG")"
  not grep -qx 'network rm jail-internal' "$STUB_LOG"
}

@test "make egress-prune: a network something is still on is kept, with a note" {
  export STUB_PROJECT_NETS="jail-internal-aaaaaaaaaaaa" STUB_NET_RM_FAIL=1
  run make_repo egress-prune
  [ "$status" -eq 0 ]
  contains "$output" "kept the network jail-internal-aaaaaaaaaaaa: a container is still on it"
}

@test "make egress-prune: follows JAIL_PROXY and JAIL_CACHE, and nothing to prune is fine" {
  run make_repo egress-prune JAIL_PROXY=p1
  [ "$status" -eq 0 ]
  grep -q -- '--filter label=dev-infra.proxy-group=p1 ' "$STUB_LOG"
  not grep -q '^rm \|^network rm ' "$STUB_LOG"
  contains "$output" "0 removed, 0 still in use"

  export STUB_PROJECT_NETS="n1-aaaaaaaaaaaa"
  run make_repo egress-prune JAIL_PROXY=p1 JAIL_CACHE=c9
  [ "$status" -eq 0 ]
  grep -q -- 'network ls --filter label=dev-infra.proxy-group=p1 ' "$STUB_LOG"
  grep -qx 'network disconnect -f n1-aaaaaaaaaaaa c9' "$STUB_LOG"
  grep -qx 'network rm n1-aaaaaaaaaaaa' "$STUB_LOG"
}
