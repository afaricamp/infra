#!/usr/bin/env bats
# Unit tests for the API key proxy ('make claude-auth', setup-auth.sh) and
# what claude-jailed does when it exists: Claude gets its address and a
# placeholder, never the key; its proxy leaves Anthropic out; a login in
# Claude's volume stops the launch. Against the fake podman.

load helpers

setup() {
  setup_projects
  use_stubs
  mkdir -p "$PROJ/.git/hooks" "$JAIL_PROFILES_DIR"
  PROFILE="$JAIL_PROFILES_DIR/svc.conf"
  KEY_FILE="$JAIL_SECRETS_DIR/claude-auth.env"
  export STUB_PROXY_RUNNING=true STUB_NETWORKS="jail-internal jail-egress"
  export TMPDIR="$BATS_TEST_TMPDIR/tmp"
  mkdir -p "$TMPDIR"
}

launch()        { run bash -c 'cd "$1" && shift && "$@"' _ "$PROJ" "$REPO/claude-jail/launch_claude.sh" "$@"; }
launch_jailed() { run bash -c 'cd "$1" && shift && "$@"' _ "$PROJ" "$REPO/claude-jail/egress-hardening/launch_claude_jailed.sh" "$@"; }
setup_auth()    { run "$REPO/claude-jail/egress-hardening/setup-auth.sh"; }

# proxy_name: the per-allowlist proxy the last launch said it used.
proxy_name() { sed -nE 's/^Proxy: (claude-proxy-[0-9a-f]{12}), .*/\1/p' <<<"$output"; }

# key_file LINE...: the key file, private, in a private folder.
key_file() {
  (umask 077 && mkdir -p "$JAIL_SECRETS_DIR" && printf '%s\n' "$@" > "$KEY_FILE")
}

line_of() { grep -nxF -- "$1" "$STUB_LOG" | head -n 1 | cut -d: -f1; }

# --- claude-jailed --------------------------------------------------------------------

@test "claude-jailed: without claude-auth, Claude keeps its own login and the strict allowlist" {
  launch_jailed
  [ "$status" -eq 0 ]
  local args; args="$(run_args)"
  not grep -q 'ANTHROPIC_\|CLAUDE_CODE_DISABLE_NONESSENTIAL\|--settings\|claude-auth' <<<"$args"
  has_pair "$args" -e HTTPS_PROXY=http://claude-proxy:8888
  has_pair "$args" --network jail-internal
  [ ! -e "$STUB_LOG.logincheck" ]
}

@test "claude-jailed with claude-auth: its address and a placeholder token, never a key; --settings before the arguments" {
  export STUB_AUTH_RUNNING=true
  launch_jailed --resume
  echo "$output"
  [ "$status" -eq 0 ]
  contains "$output" "API key: held by claude-auth"
  local args; args="$(run_args)"
  has_pair "$args" --add-host claude-auth:10.89.0.6
  has_pair "$args" -e ANTHROPIC_BASE_URL=http://claude-auth:8080
  has_pair "$args" -e ANTHROPIC_AUTH_TOKEN=held-by-claude-auth
  has_pair "$args" -e CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
  # claude-auth is reached directly, not through the jail's proxy.
  has_pair "$args" -e NO_PROXY=localhost,127.0.0.1,claude-auth
  has_pair "$args" -e no_proxy=localhost,127.0.0.1,claude-auth
  [ "$(tail -n 3 <<<"$args" | paste -sd'|' -)" = 'localhost/claude-jail:latest|--settings={"skipWebFetchPreflight":true}|--resume' ]
  not grep -q 'ANTHROPIC_API_KEY\|--env-file\|claude-auth.env' <<<"$args"
}

@test "claude-jailed with claude-auth: a proxy of its own without Anthropic, on a network claude-auth joins once" {
  export STUB_AUTH_RUNNING=true
  launch_jailed
  [ "$status" -eq 0 ]
  local name net; name="$(proxy_name)"; net="jail-internal-${name##*-}"
  [ -n "$name" ]
  contains "$output" "Proxy: $name, for this allowlist: none; Anthropic only through claude-auth"
  # Its filter has no pattern at all: tinyproxy refuses everything.
  [ -z "$(grep -v '^#' "$STUB_LOG.cp" | grep -v '^$')" ]
  grep -qx "network connect $net claude-auth" "$STUB_LOG"
  local args; args="$(run_args)"
  has_pair "$args" --network "$net"
  not has_pair "$args" --network jail-internal
  has_pair "$args" -e "HTTPS_PROXY=http://$name:8888"
  has_pair "$args" --label "dev-infra.proxy=$name"

  # Already there: not connected again.
  launch_jailed
  [ "$status" -eq 0 ]
  [ "$(grep -cx "network connect $net claude-auth" "$STUB_LOG")" -eq 1 ]
}

@test "claude-jailed with claude-auth: the project's allowlist without the strict one, under another proxy than without claude-auth" {
  echo 'allowlist = gitlab.example.com' > "$PROFILE"
  launch_jailed
  [ "$status" -eq 0 ]
  local plain; plain="$(proxy_name)"
  grep -qxF '(^|\.)anthropic\.com$' "$STUB_LOG.cp"

  export STUB_AUTH_RUNNING=true
  launch_jailed
  [ "$status" -eq 0 ]
  local name; name="$(proxy_name)"
  [ -n "$name" ] && [ "$name" != "$plain" ]
  grep -qxF '(^|\.)gitlab\.example\.com$' "$STUB_LOG.cp"
  not grep -q 'anthropic\|claude' "$STUB_LOG.cp"
  contains "$output" "for this allowlist: gitlab.example.com; Anthropic only through claude-auth"
}

@test "claude-jailed with claude-auth: a login in Claude's volume stops the launch, with how to log out" {
  export STUB_AUTH_RUNNING=true STUB_VOLUMES="claude-home claude-gopath claude-gocache" STUB_LOGIN_CHECK=1
  launch_jailed
  [ "$status" -eq 1 ]
  contains "$output" "the volume claude-home holds a Claude login, and claude-auth holds your API key"
  contains "$output" "claude-jail auth logout"
  contains "$output" "make claude-auth-down"
  not podman_ran
  local check; check="$(cat "$STUB_LOG.logincheck")"
  has_pair "$check" --network none
  has_pair "$check" --cap-drop ALL
  has_pair "$check" --entrypoint test
  has_pair "$check" -v claude-home:/check:ro
  [ "$(tail -n 4 <<<"$check" | paste -sd'|' -)" = 'localhost/claude-jail:latest|!|-e|/check/.credentials.json' ]

  # Logged out: it starts.
  export STUB_LOGIN_CHECK=0
  launch_jailed
  [ "$status" -eq 0 ]
  podman_ran
}

@test "claude-jailed with claude-auth: a login check that cannot run stops the launch; no volume yet needs none" {
  export STUB_AUTH_RUNNING=true STUB_VOLUMES="claude-home claude-gopath claude-gocache" STUB_LOGIN_CHECK=125
  launch_jailed
  [ "$status" -eq 1 ]
  contains "$output" "could not look for a Claude login in the volume claude-home (podman exit status 125)"
  not podman_ran

  export STUB_VOLUMES=""
  rm -f "$STUB_LOG.logincheck"
  launch_jailed
  [ "$status" -eq 0 ]
  [ ! -e "$STUB_LOG.logincheck" ]
}

@test "claude-jailed: a stopped claude-auth stops the launch, with how to start or remove it" {
  export STUB_AUTH_RUNNING=false
  launch_jailed
  [ "$status" -eq 1 ]
  contains "$output" "the API key proxy 'claude-auth' is not running"
  contains "$output" "podman start claude-auth"
  contains "$output" "make claude-auth-down"
  not podman_ran
  not grep -q '^create ' "$STUB_LOG"
}

@test "claude-jailed: a claude-auth that cannot join the jail's network stops the launch" {
  export STUB_AUTH_RUNNING=true STUB_AUTH_IP=
  launch_jailed
  [ "$status" -eq 1 ]
  contains "$output" "could not put claude-auth on the network jail-internal-"
  not podman_ran
}

@test "claude-jailed: JAIL_AUTH names it" {
  export STUB_AUTH_RUNNING=true JAIL_AUTH=a1
  launch_jailed
  [ "$status" -eq 0 ]
  has_pair "$(run_args)" --add-host a1:10.89.0.6
  has_pair "$(run_args)" -e ANTHROPIC_BASE_URL=http://a1:8080
  grep -q "^network connect jail-internal-[0-9a-f]* a1\$" "$STUB_LOG"
}

@test "agent-jailed: another agent never uses claude-auth" {
  export JAIL_AGENTS_DIR="$BATS_TEST_TMPDIR/agents"
  mkdir -p "$JAIL_AGENTS_DIR/tool"
  echo 'FROM scratch' > "$JAIL_AGENTS_DIR/tool/Containerfile"
  echo 'home = /home/agent' > "$JAIL_AGENTS_DIR/tool/agent.conf"
  echo '(^|\.)example\.com$' > "$JAIL_AGENTS_DIR/tool/allowlist"
  export STUB_AUTH_RUNNING=true STUB_VOLUMES="claude-home" STUB_LOGIN_CHECK=1
  JAIL_AGENT=tool launch_jailed
  [ "$status" -eq 0 ]
  not grep -q 'ANTHROPIC_\|claude-auth\|--settings' <<<"$(run_args)"
  not grep -q 'claude-auth' "$STUB_LOG"
  [ ! -e "$STUB_LOG.logincheck" ]
}

@test "claude-jail: with claude-auth, a note that Claude has no key there; nothing of claude-auth's" {
  launch
  [ "$status" -eq 0 ]
  not grep -q 'claude-auth' <<<"$output"

  export STUB_AUTH_RUNNING=true
  launch
  [ "$status" -eq 0 ]
  contains "$output" "NOTE: claude-auth holds your API key for claude-jailed only: here Claude has no key."
  contains "$output" "claude-jailed refuses to start then"
  not grep -q 'ANTHROPIC_\|claude-auth\|--settings' <<<"$(run_args)"
}

# --- setup-auth.sh, make claude-auth, make claude-auth-down -----------------------------

@test "setup-auth: refuses without the egress network, and says to run make egress first" {
  export STUB_NETWORKS=""
  setup_auth
  [ "$status" -eq 1 ]
  contains "$output" "network jail-egress does not exist"
  contains "$output" "make egress"
  not grep -q '^build \|^run ' "$STUB_LOG"
  [ ! -e "$KEY_FILE" ]
}

@test "setup-auth: the first run writes a private key file to fill in, and starts nothing" {
  setup_auth
  echo "$output"
  [ "$status" -eq 1 ]
  contains "$output" "OK: $KEY_FILE written, mode 600"
  contains "$output" "no API key in $KEY_FILE yet"
  contains "$output" "ANTHROPIC_API_KEY=sk-ant-api03-"
  # shellcheck disable=SC2012
  [ "$(ls -ln "$KEY_FILE" | cut -c1-10)" = "-rw-------" ]
  # shellcheck disable=SC2012
  [ "$(ls -lnd "$JAIL_SECRETS_DIR" | cut -c5-10)" = "------" ]
  grep -qx 'ANTHROPIC_API_KEY=' "$KEY_FILE"
  not grep -q '^build \|^run ' "$STUB_LOG"

  # Run again without filling it in: still no key, the file is kept.
  setup_auth
  [ "$status" -eq 1 ]
  contains "$output" "no API key in $KEY_FILE yet"
  not contains "$output" "written"
}

@test "setup-auth: refuses a key file others can read, one in DEV_PROJECTS, and keys that are not one; never prints them" {
  key_file 'ANTHROPIC_API_KEY=sk-ant-api03-secretvalue1'
  chmod 644 "$KEY_FILE"
  setup_auth
  [ "$status" -eq 1 ]
  contains "$output" "is not private"
  chmod 600 "$KEY_FILE"

  key_file 'ANTHROPIC_API_KEY=sk-ant-api03-secretvalue1' 'ANTHROPIC_API_KEY=sk-ant-api03-secretvalue2'
  setup_auth
  [ "$status" -eq 1 ]
  contains "$output" "sets ANTHROPIC_API_KEY 2 times"

  key_file 'ANTHROPIC_API_KEY="sk-ant-api03-secretvalue1"'
  setup_auth
  [ "$status" -eq 1 ]
  contains "$output" "holds characters an API key does not"

  key_file 'ANTHROPIC_API_KEY=sk-ant-oat01-secretvalue1'
  setup_auth
  [ "$status" -eq 1 ]
  contains "$output" "the token of a Claude subscription, not an API key"

  not grep -q 'secretvalue' <<<"$output"
  not grep -q '^build \|^run ' "$STUB_LOG"

  JAIL_SECRETS_DIR="$DEV_PROJECTS/svc/.secrets" setup_auth
  [ "$status" -eq 1 ]
  contains "$output" "DEV_PROJECTS"
  [ ! -e "$DEV_PROJECTS/svc/.secrets" ]
}

@test "setup-auth: builds it and starts it hardened on the egress network, with the key file and nothing else" {
  key_file '# my key' 'ANTHROPIC_API_KEY=sk-ant-api03-secretvalue1'
  setup_auth
  echo "$output"
  [ "$status" -eq 0 ]
  grep -q '^build -t claude-auth-proxy -f Containerfile.auth ' "$STUB_LOG"
  local args; args="$(run_args)"
  has_line "$args" -d
  has_line "$args" --replace
  has_pair "$args" --name claude-auth
  has_pair "$args" --network jail-egress
  has_pair "$args" --cap-drop ALL
  has_pair "$args" --security-opt no-new-privileges
  has_pair "$args" --userns keep-id:uid=1000,gid=1000
  has_line "$args" --read-only
  has_pair "$args" --tmpfs /tmp:rw,size=64m,mode=1777
  has_pair "$args" --memory 256m
  has_pair "$args" --memory-swap 256m
  has_pair "$args" --pids-limit 64
  has_pair "$args" --log-opt max-size=10m
  has_pair "$args" --env-file "$KEY_FILE"
  [ "$(grep -c -- '^--network$' <<<"$args")" -eq 1 ]
  not grep -q '^-v$' <<<"$args"
  [ "$(tail -n 1 <<<"$args")" = claude-auth-proxy ]
  # Only the egress network: the jails' networks come at their first launch.
  not grep -q '^network connect ' "$STUB_LOG"
  contains "$output" "OK. API key proxy 'claude-auth' is up"
  not grep -q 'secretvalue' <<<"$output"
  not grep -q 'secretvalue' "$STUB_LOG"
}

@test "setup-auth: a proxy that stops at once is an error, with its log" {
  key_file 'ANTHROPIC_API_KEY=sk-ant-api03-secretvalue1'
  export STUB_AUTH_DIES=1
  setup_auth
  [ "$status" -eq 1 ]
  contains "$output" "the API key proxy 'claude-auth' did not stay up"
  grep -qx 'logs --tail 5 claude-auth' "$STUB_LOG"
}

@test "setup-auth: a login in Claude's volume is a note that claude-jailed will refuse to start" {
  key_file 'ANTHROPIC_API_KEY=sk-ant-api03-secretvalue1'
  export STUB_VOLUMES="claude-home" STUB_LOGIN_CHECK=1
  setup_auth
  [ "$status" -eq 0 ]
  contains "$output" "NOTE: the volume claude-home holds a Claude login"
  contains "$output" "claude-jail auth logout"

  export STUB_LOGIN_CHECK=0
  setup_auth
  [ "$status" -eq 0 ]
  not grep -q 'NOTE' <<<"$output"
}

@test "make claude-auth: passes the Makefile's names to setup-auth.sh" {
  export STUB_NETWORKS="e1" JAIL_SECRETS_DIR="$BATS_TEST_TMPDIR/s2"
  KEY_FILE="$JAIL_SECRETS_DIR/claude-auth.env"
  key_file 'ANTHROPIC_API_KEY=sk-ant-api03-secretvalue1'
  run make_repo claude-auth JAIL_NET_EGRESS=e1 JAIL_AUTH=a1 JAIL_AUTH_IMAGE=img3 JAIL_SECRETS_DIR="$JAIL_SECRETS_DIR" DEV_PROJECTS="$DEV_PROJECTS"
  echo "$output"
  [ "$status" -eq 0 ]
  grep -q '^build -t img3 ' "$STUB_LOG"
  local args; args="$(run_args)"
  has_pair "$args" --name a1
  has_pair "$args" --network e1
  has_pair "$args" --env-file "$KEY_FILE"
  [ "$(tail -n 1 <<<"$args")" = img3 ]
  not grep -q -- '--no-cache' "$STUB_LOG"

  : > "$STUB_LOG"
  run make_repo claude-auth NO_CACHE=1 JAIL_NET_EGRESS=e1 JAIL_AUTH=a1 JAIL_AUTH_IMAGE=img3 JAIL_SECRETS_DIR="$JAIL_SECRETS_DIR" DEV_PROJECTS="$DEV_PROJECTS"
  [ "$status" -eq 0 ]
  grep -q '^build --no-cache -t img3 ' "$STUB_LOG"
}

@test "make claude-auth-down: removes it and keeps the key file; nothing to do without one" {
  key_file 'ANTHROPIC_API_KEY=sk-ant-api03-secretvalue1'
  export STUB_AUTH_RUNNING=true
  run make_repo claude-auth-down JAIL_SECRETS_DIR="$JAIL_SECRETS_DIR"
  [ "$status" -eq 0 ]
  grep -qx 'rm -f claude-auth' "$STUB_LOG"
  contains "$output" "claude-jailed uses Claude's own login again"
  contains "$output" "Your key stays in $KEY_FILE"
  [ -f "$KEY_FILE" ]

  unset STUB_AUTH_RUNNING
  : > "$STUB_LOG"
  run make_repo claude-auth-down
  [ "$status" -eq 0 ]
  contains "$output" "nothing to stop"
  not grep -q '^rm ' "$STUB_LOG"
}

@test "make egress-prune: claude-auth leaves a network before it goes, like the cache" {
  export STUB_PROJECT_NETS="jail-internal-aaaaaaaaaaaa"
  run make_repo egress-prune JAIL_AUTH=a1
  [ "$status" -eq 0 ]
  [ -n "$(line_of 'network disconnect -f jail-internal-aaaaaaaaaaaa a1')" ]
  [ "$(line_of 'network disconnect -f jail-internal-aaaaaaaaaaaa a1')" -lt "$(line_of 'network rm jail-internal-aaaaaaaaaaaa')" ]
}
