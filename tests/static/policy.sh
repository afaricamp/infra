#!/bin/bash
# =============================================================================
# Repo policies that linters do not know about. Fast, no containers needed.
# Run from the repo root: tests/static/policy.sh
# =============================================================================
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")/../.."

fail=0
bad() { printf 'FAIL  %s\n' "$1" >&2; fail=1; }
ok()  { printf 'ok    %s\n' "$1"; }
# check DESCRIPTION CMD...: ok if CMD succeeds, FAIL otherwise.
check() { local what="$1"; shift; if "$@"; then ok "$what"; else bad "$what"; fi; }
# not_in FILE -- REGEX: no line of FILE, comments aside, matches REGEX.
# shellcheck disable=SC2317  # called through check
not_in() { ! grep -vE '^[[:space:]]*(#|//)' "$1" | grep -qE -- "$3"; }

# Shell syntax of everything that is run or sourced.
for f in dev.sh doctor.sh bump-images.sh claude-jail/*.sh claude-jail/egress-hardening/*.sh tests/static/*.sh tests/unit/stubs/*; do
  if bash -n "$f"; then ok "bash -n $f"; else bad "bash -n $f"; fi
done

# Base images must be fully qualified: a short name like 'ubuntu:24.04' is
# resolved through registries.conf, which differs between machines and can be
# spoofed by a registry earlier in the search list. And pinned: a tag can be
# moved to other content, a digest cannot. 'name:tag@sha256:<index digest>',
# the tag kept so that readers and 'make bump-images' know what it is.
CONTAINERFILES=(claude-jail/Containerfile claude-jail/egress-hardening/Containerfile.* devcontainers/*/Containerfile mcp/*/Containerfile agents/*/Containerfile tests/Containerfile tests/integration/fixtures/mcp/*/Containerfile tests/integration/fixtures/agents/*/Containerfile)
pinned() { [[ $1 =~ ^[^@]+:[^/@]+@sha256:[0-9a-f]{64}$ ]]; }
# image_policy WHAT IMAGE
image_policy() {
  local registry=""
  case "$2" in */*) registry="${2%%/*}" ;; esac
  case "$registry" in
    localhost) ok "$1 (local image)" ;;
    *.*|*:*) if pinned "$2"; then ok "$1"; else bad "$1 is not pinned as name:tag@sha256:... (make bump-images)"; fi ;;
    *) bad "$1 is not fully qualified" ;;
  esac
}
# A FROM can also name a build stage of the same file ('FROM ubuntu-base AS
# go-tools'), or the one a build argument picks ('FROM ${VARIANT}-tools',
# when stages with that suffix exist): those pull nothing.
while IFS= read -r line; do
  file="${line%%:*}"
  image="$(printf '%s\n' "${line#*:}" | awk '{print $2}')"
  if grep -qiE "^FROM .* AS $image\$" "$file"; then
    ok "FROM $image ($file, a build stage)"
  elif [[ $image =~ ^\$\{[A-Z_]+\}(-[a-z0-9-]+)$ ]] && grep -qiE "^FROM .* AS [a-z0-9-]+${BASH_REMATCH[1]}\$" "$file"; then
    ok "FROM $image ($file, the build stage its argument picks)"
  else
    image_policy "FROM $image ($file)" "$image"
  fi
done < <(grep -H -E '^FROM ' "${CONTAINERFILES[@]}")

# COPY --from=<image> pulls an image too: same rules.
while IFS= read -r line; do
  ref="$(printf '%s\n' "$line" | sed -E 's/.*--from=([^ ]+).*/\1/')"
  case "$ref" in
    */*) image_policy "COPY --from=$ref" "$ref" ;;
    *)   ok "COPY --from=$ref (build stage)" ;;
  esac
done < <(grep -h -E '^COPY .*--from=' "${CONTAINERFILES[@]}" || true)

# The images the Makefile runs (lint, downloads, bump-images): same rules.
while IFS= read -r line; do
  name="$(printf '%s\n' "$line" | awk '{print $1}')"
  image="$(printf '%s\n' "$line" | sed -E 's/^[^=]*=[[:space:]]*//; s/[[:space:]]*$//')"
  image_policy "Makefile $name = $image" "$image"
done < <(grep -E '^[A-Z_]+[[:space:]]*:?=[[:space:]]*[a-z0-9-]+\.[a-z0-9.-]+(:[0-9]+)?/' Makefile)

# The dependency cache drops Authorization and Cookie with proxy_set_header
# at the http level. nginx only passes those down to a server or location
# that sets none of its own: one proxy_set_header further in would quietly
# send a project's npm token on to the registry again.
CACHE_CONF=claude-jail/egress-hardening/cache-nginx.conf
headers_ok=no
if grep -qxF '  proxy_set_header Authorization "";' "$CACHE_CONF" &&
   grep -qxF '  proxy_set_header Cookie "";' "$CACHE_CONF" &&
   ! grep -qE '^[[:space:]]{3,}proxy_set_header' "$CACHE_CONF"; then
  headers_ok=yes
fi
check "$CACHE_CONF drops Authorization and Cookie, and sets proxy headers only at the http level" [ "$headers_ok" = yes ]

# The API key proxy: the same rule, so the jail's placeholder never goes on
# and the key (from key.conf, at the http level too) is on every request.
# Only the two Messages API paths reach Anthropic: one proxy_pass each, and
# everything else gets a 403.
AUTH_CONF=claude-jail/egress-hardening/auth-nginx.conf
auth_ok=no
if grep -qxF '  proxy_set_header Authorization "";' "$AUTH_CONF" &&
   grep -qxF '  proxy_set_header Cookie "";' "$AUTH_CONF" &&
   grep -qxF '  include /tmp/key.conf;' "$AUTH_CONF" &&
   ! grep -qE '^[[:space:]]{3,}(proxy_set_header|include)' "$AUTH_CONF"; then
  auth_ok=yes
fi
check "$AUTH_CONF drops Authorization and Cookie, and sets proxy headers and the key only at the http level" [ "$auth_ok" = yes ]
paths_ok=no
if [ "$(grep -c 'proxy_pass ' "$AUTH_CONF")" = 2 ] &&
   [ "$(grep -E '^[[:space:]]*location ' "$AUTH_CONF" | tr -s ' ' | paste -sd'|' -)" = \
     ' location = /api/hello {| location = /v1/messages {| location = /v1/messages/count_tokens {| location / {' ] &&
   grep -A2 -E '^[[:space:]]*location / \{' "$AUTH_CONF" | grep -q 'return 403;'; then
  paths_ok=yes
fi
check "$AUTH_CONF forwards POST /v1/messages and count_tokens only, and refuses the rest" [ "$paths_ok" = yes ]
# And it sends those two paths upstream as written in it: a location
# matches the decoded, normalised path, and the path as the jail sent it
# ('/v1/files/..%2fmessages') would otherwise go on to Anthropic.
fixed_ok=no
# shellcheck disable=SC2016  # nginx variables, matched as written
if grep -qxF '      proxy_pass https://$upstream/v1/messages$is_args$args;' "$AUTH_CONF" &&
   grep -qxF '      proxy_pass https://$upstream/v1/messages/count_tokens$is_args$args;' "$AUTH_CONF"; then
  fixed_ok=yes
fi
check "$AUTH_CONF passes a fixed path upstream, never the one the jail sent" [ "$fixed_ok" = yes ]

# The jail runs the tests against what the dev containers installed, so its
# toolchains match theirs: the php variant uses the php dev container's PHP
# and Composer images (same tag and digest), and Node has the same major as
# in the react and vue ones.
jail_cf=claude-jail/Containerfile
for img in php composer; do
  jail_ref="$(grep -oE "docker\.io/library/$img:[^ ]+" "$jail_cf" | head -n 1)"
  dc_ref="$(grep -oE "docker\.io/library/$img:[^ ]+" devcontainers/php/Containerfile | head -n 1)"
  check "the jail's $img image is the php dev container's ($dc_ref)" [ "${jail_ref:-none}" = "$dc_ref" ]
done
jail_node="$(grep -oE 'library/node:[0-9]+' "$jail_cf" | head -n 1)"
for dc in react vue; do
  check "the jail's Node major is the $dc dev container's ($jail_node)" \
    grep -q "$jail_node" "devcontainers/$dc/Containerfile"
done

# Every agent in agents/ can be run: a usable name, its three files, and a
# Python one installs from hashes, as wheels only (no setup code runs).
for d in agents/*/; do
  n="$(basename "$d")"
  def_ok=no
  if [[ $n =~ ^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$ ]] && [ -f "$d/Containerfile" ] && [ -f "$d/agent.conf" ] && [ -f "$d/allowlist" ]; then
    def_ok=yes
  fi
  check "agents/$n: a usable name, a Containerfile, an agent.conf and an allowlist" [ "$def_ok" = yes ]
  if [ -f "$d/requirements.txt" ]; then
    pip_ok=no
    if grep -qE 'pip install .*--require-hashes.*--only-binary :all:|--require-hashes --only-binary :all:' "$d/Containerfile" &&
       ! grep -E '^[a-zA-Z0-9]' "$d/requirements.txt" | grep -vqE '==' ; then
      pip_ok=yes
    fi
    check "agents/$n: pip installs exact versions from hashes, wheels only" [ "$pip_ok" = yes ]
  fi
  if [ -f "$d/package.json" ]; then
    npm_ok=no
    if [ -f "$d/package-lock.json" ] && grep -qE 'npm ci .*--ignore-scripts' "$d/Containerfile"; then
      npm_ok=yes
    fi
    check "agents/$n: npm ci from package-lock.json, with --ignore-scripts" [ "$npm_ok" = yes ]
  fi
done

# Every MCP server definition in mcp/ can be started: a usable name (as
# JAIL_MCP_NAME_RE in common.sh), a Containerfile and an mcp.conf. One built
# with npm installs from its lockfile, checked, and runs no install script.
for d in mcp/*/; do
  n="$(basename "$d")"
  def_ok=no
  if [[ $n =~ ^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$ ]] && [[ $n != *-out ]] && [ -f "$d/Containerfile" ] && [ -f "$d/mcp.conf" ]; then
    def_ok=yes
  fi
  check "mcp/$n: a usable name (not ending in -out), a Containerfile and an mcp.conf" [ "$def_ok" = yes ]
  if [ -f "$d/package.json" ]; then
    npm_ok=no
    if [ -f "$d/package-lock.json" ] && grep -qE 'npm ci .*--ignore-scripts' "$d/Containerfile"; then
      npm_ok=yes
    fi
    check "mcp/$n: npm ci from package-lock.json, with --ignore-scripts" [ "$npm_ok" = yes ]
  fi
done

# Secrets never reach the Claude jail (see "Secrets" in common.sh): its
# launchers pass no env file and never name the secrets folder, and common.sh
# only defines JAIL_SECRETS_DIR (its functions take paths as arguments). The
# dev container templates load none either: 'make secrets' adds the line to
# a project's own copy.
for f in claude-jail/launch_claude.sh claude-jail/egress-hardening/launch_claude_jailed.sh; do
  check "$f passes no env file and no secrets" not_in "$f" -- '--env-file|JAIL_SECRETS_DIR|dev-infra/secrets'
done
# The one env file common.sh passes is the agent's own key file, built from
# JAIL_AGENT_ENV_DIR in jail_agent_env (see "The agent").
env_ok=no
# shellcheck disable=SC2016  # the lines are matched as they are written
if [ "$(grep -vE '^[[:space:]]*#' claude-jail/common.sh | grep -c -- '--env-file' || true)" = 1 ] &&
   grep -qxF '  JAIL_FLAGS+=(--env-file "$file")' claude-jail/common.sh &&
   grep -qxF '  local file="$JAIL_AGENT_ENV_DIR/$JAIL_AGENT.env"' claude-jail/common.sh; then
  env_ok=yes
fi
check "claude-jail/common.sh passes one env file only: the agent's own key file" [ "$env_ok" = yes ]
check "claude-jail/common.sh uses JAIL_SECRETS_DIR only to define it" \
  [ "$(grep -vE '^[[:space:]]*#' claude-jail/common.sh | grep -c JAIL_SECRETS_DIR)" = 1 ]
for f in devcontainers/*/devcontainer.json; do
  check "$f loads no env file (make secrets adds one per project)" not_in "$f" -- '--env-file'
done

# Every devcontainer.json parses, names an image we build, and keeps the
# hardening flags the README promises.
for f in devcontainers/*/devcontainer.json; do
  type="$(basename "$(dirname "$f")")"
  if ! python3 tests/lib/jsonc.py "$f" >/dev/null; then bad "$f does not parse"; continue; fi
  image="$(python3 tests/lib/jsonc.py --get image "$f")"
  check "$f image is localhost/devcontainer-$type:latest (got '$image')" [ "$image" = "localhost/devcontainer-$type:latest" ]
  args="$(python3 tests/lib/jsonc.py --get runArgs "$f")"
  for want in --cap-drop=ALL --security-opt=no-new-privileges --userns=keep-id:uid=1000,gid=1000; do
    check "$f has $want" grep -qxF -- "$want" <<<"$args"
  done
  check "$f has --pids-limit" grep -q -- '^--pids-limit=' <<<"$args"
  check "$f has --memory" grep -q -- '^--memory=' <<<"$args"
  # The project is shared with the Claude jail: shared SELinux label, mounted
  # where workspaceFolder says.
  mount="$(python3 tests/lib/jsonc.py --get workspaceMount "$f" || true)"
  folder="$(python3 tests/lib/jsonc.py --get workspaceFolder "$f" || true)"
  check "$f workspaceMount uses relabel=shared" grep -q 'relabel=shared' <<<"$mount"
  check "$f workspaceMount targets workspaceFolder ($folder)" grep -qE "(^|,)target=$folder(,|$)" <<<"$mount"
  # Dependency installs run arbitrary code: never automatic (see README).
  if python3 tests/lib/jsonc.py --get onCreateCommand "$f" | grep -qE '(npm|pnpm|yarn|composer) (install|i|ci)\b'; then
    bad "$f installs dependencies in onCreateCommand"
  else
    ok "$f onCreateCommand installs nothing"
  fi
done

# Workflows: every action pinned to a full commit SHA (a tag can be moved to
# other code), and actions/checkout never leaves the token in .git/config.
while IFS= read -r line; do
  file="${line%%:*}"
  ref="$(printf '%s\n' "${line#*:}" | sed -E 's/.*uses:[[:space:]]*([^[:space:]#]+).*/\1/')"
  case "$ref" in
    ./*) ok "uses $ref (local action)" ;;
    *) if printf '%s\n' "${ref##*@}" | grep -qE '^[0-9a-f]{40}$'; then
         ok "uses $ref ($file)"
       else
         bad "uses $ref is not pinned to a commit SHA ($file)"
       fi ;;
  esac
done < <(grep -H -E '^[[:space:]]*(-[[:space:]]*)?uses:' .github/workflows/*.yml)
# A ref given to a checkout of another repository is a commit SHA too.
while IFS= read -r line; do
  ref="$(printf '%s\n' "${line#*:}" | sed -E 's/.*ref:[[:space:]]*([^[:space:]#]+).*/\1/')"
  check "checkout ref $ref is a commit SHA (${line%%:*})" grep -qE '^[0-9a-f]{40}$' <<<"$ref"
done < <(grep -H -E '^[[:space:]]+ref:' .github/workflows/*.yml)
for f in .github/workflows/*.yml; do
  checkouts="$(grep -c 'uses: actions/checkout@' "$f" || true)"
  persist="$(grep -c 'persist-credentials: false' "$f" || true)"
  check "$f: every checkout sets persist-credentials: false ($persist/$checkouts)" [ "$checkouts" -eq "$persist" ]
done

# tests.yml names the integration files and the dev container types by hand
# (a job's name can be a required check, so it is not generated): every
# tests/integration/*.bats runs in integration-jail, devcontainers.bats in the
# matrix, and the matrix has every devcontainers/<type>/.
it_line="$(grep -E 'make test-integration TESTS="' .github/workflows/tests.yml || true)"
for f in tests/integration/*.bats; do
  case "$f" in
    tests/integration/devcontainers.bats)
      check "tests.yml runs $f in the dev container matrix" \
        grep -qF 'make test-integration TESTS=tests/integration/devcontainers.bats' .github/workflows/tests.yml ;;
    *) check "tests.yml runs $f in integration-jail" grep -qF -- "$f" <<<"$it_line" ;;
  esac
done
dc_matrix="$(sed -nE 's/^[[:space:]]+type:[[:space:]]*\[(.*)\][[:space:]]*$/\1/p' .github/workflows/tests.yml | tr -d ' ')"
for d in devcontainers/*/; do
  t="$(basename "$d")"
  check "tests.yml's dev container matrix has $t" grep -qE "(^|,)$t(,|\$)" <<<"$dc_matrix"
done

# The devkit plugin follows devkit/README.md: names, descriptions, no fields
# that run things without a prompt, links that resolve, enough eval cases.
python3 tests/lib/skills.py devkit || fail=1

# Every Makefile target the README table mentions exists.
while IFS= read -r t; do
  check "README's 'make $t' exists in the Makefile" grep -qE "^$t:" Makefile
done < <(grep -oE '^\| `make [a-z-]+' README.md | awk '{print $3}' | sort -u)

exit "$fail"
