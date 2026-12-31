# Shared setup for the integration tests: real rootless podman, isolated names.
#
# Everything the tests create is named 'claudetest-*' / ':test', never the
# names you use day to day, so they can run on your workstation without
# touching your volumes, proxy, networks or images.

REPO="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"

export JAIL_IMAGE="localhost/claude-jail:test"
export JAIL_VOLUME_PREFIX="claudetest"
export JAIL_PROXY="claudetest-proxy"
export JAIL_PROXY_IMAGE="localhost/claudetest-egress-proxy:latest"
export JAIL_NET_INTERNAL="claudetest-internal"
export JAIL_NET_EGRESS="claudetest-egress"
export JAIL_CACHE="claudetest-cache"
export JAIL_CACHE_IMAGE="localhost/claudetest-dep-cache:latest"
export JAIL_AUTH="claudetest-auth"
export JAIL_AUTH_IMAGE="localhost/claudetest-auth-proxy:latest"
export JAIL_MCP_PREFIX="claudetest-mcp"
export JAIL_OPEN_PROXY="claudetest-open-proxy"
export JAIL_OPEN_PROXY_IMAGE="localhost/claudetest-open-proxy:latest"
export JAIL_NET_OPEN_EGRESS="claudetest-open-egress"
export JAIL_NET_SESSION_PREFIX="claudetest-session"
TEST_VOLUMES=(claudetest-home claudetest-gopath claudetest-gocache)
# Your own personal-skills/ folder is never mounted into a test jail; the
# test that needs one points this at its own.
export JAIL_PERSONAL_SKILLS_DIR=""
# Nor your project profiles: setup_project gives each test its own directory.
export JAIL_PROFILES_DIR="/nonexistent/jail-profiles"
# Nor your secrets: the tests that need some make their own.
export JAIL_SECRETS_DIR="/nonexistent/jail-secrets"
# Nor your snapshots.
export JAIL_SNAPSHOTS_DIR="/nonexistent/jail-snapshots"
# Nor the key files of your agents.
export JAIL_AGENT_ENV_DIR="/nonexistent/agent-env"

require_podman() {
  command -v podman >/dev/null || skip "podman not installed"
  case "$(uname -s)" in
    Linux)  [ "$(id -u)" != 0 ] || skip "run as a normal user: the point is rootless podman" ;;
    Darwin) podman machine inspect --format '{{.State}}' 2>/dev/null | grep -q running ||
              skip "no podman machine running (make podman-setup)" ;;
    *)      skip "unsupported OS: $(uname -s)" ;;
  esac
}

# owner_of FILE: numeric owner on the host (GNU stat on Linux, BSD on macOS).
owner_of() {
  if [ "$(uname -s)" = Darwin ]; then stat -f %u "$1"; else stat -c %u "$1"; fi
}

# selinux_enforcing: SELinux enforcing on this host (Linux), so host-side
# labels ('ls -Z') can be checked.
selinux_enforcing() {
  command -v getenforce >/dev/null && [ "$(getenforce)" = Enforcing ]
}

# podman_selinux: SELinux active where the containers run. On macOS that is the
# podman machine VM, even though the Mac itself has no SELinux.
podman_selinux() {
  [ "$(podman info --format '{{.Host.Security.SELinuxEnabled}}' 2>/dev/null)" = true ]
}

# build_jail_image [VARIANT]: build the jail image (full by default, or the
# go, node or php variant) with the stub instead of the real binary, from a
# throwaway context so claude-jail/claude-bin is never touched. A variant is
# tagged like the launchers expect: localhost/claude-jail-php:test.
build_jail_image() {
  local variant="${1:-full}" ctx="$BATS_FILE_TMPDIR/jail-context" image="$JAIL_IMAGE"
  [ "$variant" = full ] || image="${JAIL_IMAGE%:*}-$variant:${JAIL_IMAGE##*:}"
  mkdir -p "$ctx"
  cp "$REPO/tests/integration/fixtures/claude-stub" "$ctx/claude-bin"
  podman build -q --build-arg VARIANT="$variant" -t "$image" -f "$REPO/claude-jail/Containerfile" "$ctx" >/dev/null
}

# limited SECONDS CMD...: CMD, stopped after SECONDS where timeout(1) exists
# (stock macOS has none). For the clean-ups: one that hangs is a named
# error, not a job that runs until CI cancels it.
limited() {
  local secs="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$secs" "$@" 3>&- 4>&- || { [ $? -ne 124 ] || echo "# timed out after ${secs}s: $*" >&3; return 1; }
  else
    "$@" 3>&- 4>&-
  fi
}

# start_open_proxy: the open proxy claude-jail goes out through, built and
# started under the test names (its image builds from Ubuntu's archive the
# first time, so that needs the internet; later runs use podman's cache).
# Without fds 3 and 4: in setup_file both are bats' output pipe, and bats
# does not end the file while any process still holds them. Its network is
# a bridge, and a podman helper that stays up for it (the rootless network
# namespace's, with podman 4.9 on the CI runners) would hold them for good:
# every test passed and the job ran until CI cancelled it.
start_open_proxy() {
  "$REPO/claude-jail/egress-hardening/setup-open-proxy.sh" >/dev/null 3>&- 4>&-
}

remove_open_proxy() {
  limited 60 podman rm -f "$JAIL_OPEN_PROXY" >/dev/null 2>&1 || true
  limited 60 podman network rm "$JAIL_NET_OPEN_EGRESS" >/dev/null 2>&1 || true
}

remove_test_volumes() {
  local v
  for v in "${TEST_VOLUMES[@]}"; do limited 60 podman volume rm -f "$v" >/dev/null 2>&1 || true; done
}

# A fresh project for each test, inside a fresh projects directory. On macOS
# it has to be a path the podman machine shares: the default machine shares
# /Users, /private and /var/folders (where bats puts its temp dirs); with a
# machine that shares less, point JAIL_TEST_TMPDIR at a shared directory.
setup_project() {
  local root="$BATS_TEST_TMPDIR"
  if [ -n "${JAIL_TEST_TMPDIR:-}" ]; then
    root="$(mktemp -d "$JAIL_TEST_TMPDIR/claudetest.XXXXXX")"
    JAIL_TEST_ROOT="$root"
  fi
  export DEV_PROJECTS="$root/projects"
  PROJ="$DEV_PROJECTS/svc"
  mkdir -p "$PROJ"
  export JAIL_PROFILES_DIR="$root/profiles"
}

# Run by bats after every test: remove what setup_project made under
# JAIL_TEST_TMPDIR (bats cleans up its own temp dirs by itself).
teardown() {
  [ -z "${JAIL_TEST_ROOT:-}" ] || rm -rf -- "$JAIL_TEST_ROOT"
}

# Concurrent writes. WRITER is a sh snippet ('sh -c "$WRITER" _ FILE N') that
# appends 1..N to FILE every half second and fails on the first write that
# fails: what a container cut off from the project would see.
WRITER='i=0; while [ "$i" -lt "$2" ]; do i=$((i + 1)); echo "$i" >> "$1" || exit 1; sleep 0.5; done'
WRITES=16

# wait_for_file FILE: until FILE has content (the background writer is up).
wait_for_file() {
  local _
  for _ in $(seq 60); do
    [ -s "$1" ] && return 0
    sleep 0.5
  done
  echo "timed out waiting for $1" >&2
  return 1
}

# check_writer PID LOG OUT: the background writer PID finished cleanly and
# wrote all its lines to LOG; OUT is its output, shown if it did not.
check_writer() {
  if ! wait "$1"; then
    echo "background writer failed:" >&2
    cat "$3" >&2
    return 1
  fi
  [ "$(wc -l < "$2" | tr -d " ")" -eq "$WRITES" ]
}

# ip_on NET CONTAINER: its address on NET, empty when it is not on it.
ip_on() { podman container inspect -f "{{with index .NetworkSettings.Networks \"$1\"}}{{.IPAddress}}{{end}}" "$2"; }

# jail CMD...: run CMD inside the normal-network jail, from the project.
# The launchers get no fds 3 and 4 (see start_open_proxy): one may start the
# proxy again, and jail() runs in setup too.
jail()        { run bash -c 'cd "$1" && shift && "$@" 3>&- 4>&-' _ "$PROJ" "$REPO/claude-jail/launch_claude.sh" "$@"; }
jail_jailed() { run bash -c 'cd "$1" && shift && "$@" 3>&- 4>&-' _ "$PROJ" "$REPO/claude-jail/egress-hardening/launch_claude_jailed.sh" "$@"; }

contains() {
  grep -qF -- "$2" <<<"$1" && return 0
  printf 'expected to find: %s\nin: %s\n' "$2" "$1" >&2
  return 1
}

not() {
  if "$@"; then
    printf 'unexpectedly succeeded: %s\n' "$*" >&2
    return 1
  fi
}
