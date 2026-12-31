#!/bin/bash
# =============================================================================
# Flags and guards SHARED by the two Claude jail launchers:
#
#   claude-jail/launch_claude.sh                          (normal network)
#   claude-jail/egress-hardening/launch_claude_jailed.sh  (proxy-only egress)
#
# Not run directly: it is sourced by both. Any change to limits, mounts or
# hardening goes HERE, once, so the two modes cannot drift apart.
#
# PERMISSIONS GUARANTEE (read this):
#   'keep-id:uid=1000,gid=1000' -> inside the container the process is ALWAYS
#   UID 1000 (matching the image's home directory, so Claude can write), and on
#   the host the files show up owned by your real user. Bidirectional, and
#   independent of what your host UID actually is.
# =============================================================================

# Names of everything the jail creates. The defaults are what you use day to
# day; the integration tests override them so they never touch your real
# volumes, proxy or networks. The Makefile carries the same defaults.
JAIL_IMAGE="${JAIL_IMAGE:-localhost/claude-jail:latest}"
JAIL_VOLUME_PREFIX="${JAIL_VOLUME_PREFIX:-claude}"
JAIL_VOLUMES=("$JAIL_VOLUME_PREFIX-home" "$JAIL_VOLUME_PREFIX-gopath" "$JAIL_VOLUME_PREFIX-gocache")
JAIL_PROXY="${JAIL_PROXY:-claude-proxy}"
JAIL_PROXY_IMAGE="${JAIL_PROXY_IMAGE:-claude-egress-proxy}"
JAIL_NET_INTERNAL="${JAIL_NET_INTERNAL:-jail-internal}"
JAIL_NET_EGRESS="${JAIL_NET_EGRESS:-jail-egress}"
# The dependency cache of claude-jailed ('make caches'). Its volume is not one
# of JAIL_VOLUMES: the jail never mounts it.
JAIL_CACHE="${JAIL_CACHE:-claude-cache}"
JAIL_CACHE_IMAGE="${JAIL_CACHE_IMAGE:-claude-dep-cache}"
# shellcheck disable=SC2034  # used by setup-caches.sh
JAIL_CACHE_VOLUME="$JAIL_VOLUME_PREFIX-depcache"
# The API key proxy of claude-jailed ('make claude-auth'), which holds your
# Anthropic API key so the jail never has it. See "The API key proxy".
JAIL_AUTH="${JAIL_AUTH:-claude-auth}"
# shellcheck disable=SC2034  # used by setup-auth.sh
JAIL_AUTH_IMAGE="${JAIL_AUTH_IMAGE:-claude-auth-proxy}"

# The open proxy of claude-jail ('make open-proxy'): the public internet and
# nothing else. See "The open proxy".
JAIL_OPEN_PROXY="${JAIL_OPEN_PROXY:-claude-open-proxy}"
JAIL_OPEN_PROXY_IMAGE="${JAIL_OPEN_PROXY_IMAGE:-localhost/claude-open-proxy:latest}"
JAIL_NET_OPEN_EGRESS="${JAIL_NET_OPEN_EGRESS:-jail-open-egress}"

# Root of this repo, derived from where common.sh lives (claude-jail/..).
JAIL_INFRA="$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")"

jail_die() {
  printf 'ERROR: %s\n' "$1" >&2
  shift
  [ $# -gt 0 ] && printf '       %s\n' "$@" >&2
  exit 1
}

# jail_build ARGS...: podman build ARGS. With JAIL_NO_CACHE=1 ('make egress
# NO_CACHE=1', and the other targets that build) without podman's layer
# cache: the base images are pinned by digest, but what apt-get installs on
# top of them is fetched anew only when that layer is built again.
jail_build() {
  case "${JAIL_NO_CACHE:-}" in
    ''|0) podman build "$@" ;;
    1) podman build --no-cache "$@" ;;
    *) jail_die "JAIL_NO_CACHE is 1 or 0, not '$(jail_printable "$JAIL_NO_CACHE")'." ;;
  esac
}

# jail_trim VAR TEXT: TEXT without leading and trailing whitespace, into VAR.
jail_trim() {
  local s="$2"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf -v "$1" '%s' "$s"
}

# jail_conf_read FILE PREFIX KEYS: parse FILE into PREFIX<key> for each of the
# space-separated KEYS it sets; JAIL_CONF_SET is the list of keys it set.
# 'key = value' lines and '#' comment lines, read literally: no quotes, $ or
# backslashes, so nothing in it can run. An unknown key, a key set twice or a
# line without '=' stops here, so a typo cannot leave a default in place
# without a word. Used for project profiles and MCP server definitions.
jail_conf_read() {
  local file="$1" prefix="$2" keys="$3" line key value n=0 k
  for k in $keys; do unset "$prefix$k"; done
  JAIL_CONF_SET=""
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    jail_trim line "$line"
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in
      *=*) ;;
      *) jail_die "$file, line $n: expected 'key = value', got: $line" ;;
    esac
    jail_trim key "${line%%=*}"
    jail_trim value "${line#*=}"
    case " $keys " in
      *" $key "*) ;;
      *) jail_die "$file, line $n: unknown key '$key'." "Known keys: $keys" ;;
    esac
    case " $JAIL_CONF_SET " in
      *" $key "*) jail_die "$file, line $n: '$key' is set twice." ;;
    esac
    case "$value" in
      *'"'*|*"'"*|*'`'*|*'$'*|*\\*)
        jail_die "$file, line $n: values are read literally and never run:" \
          "no quotes, \$ or backslashes (got: $value)." ;;
    esac
    printf -v "$prefix$key" '%s' "$value"
    JAIL_CONF_SET="${JAIL_CONF_SET:+$JAIL_CONF_SET }$key"
  done < "$file"
}

# --- The agent ---
# claude, the default, is this folder (claude-jail/). Another agent is a
# folder in agents/ (JAIL_AGENTS_DIR): a Containerfile, an agent.conf and an
# allowlist, see agents/README.md. JAIL_AGENT picks it ('agent-jail aider').
# Everything else, the guards, limits, mounts, read-only paths, profiles,
# proxies, snapshots and the report at exit, is the same for every agent.
# What only Claude has: the devkit plugin and personal skills, the image
# variants, MCP servers, and its own volumes and image (JAIL_IMAGE).
#   home      where its user's home is, in its image: the project is mounted
#             at <home>/project, the tmpfs at <home>/tmp
#   volumes   name:path pairs, the volume $JAIL_VOLUME_PREFIX-<agent>-<name>
#             mounted at <home>/<path>
# Its image is localhost/<agent>-jail:latest (JAIL_AGENT_IMAGE overrides it),
# built by 'make build-agent AGENT=<agent>'. Its own API key, if it needs
# one, is in $JAIL_AGENT_ENV_DIR/<agent>.env (see jail_settings).
JAIL_AGENT="${JAIL_AGENT:-claude}"
JAIL_AGENTS_DIR="${JAIL_AGENTS_DIR:-$JAIL_INFRA/agents}"
JAIL_AGENT_ENV_DIR="${JAIL_AGENT_ENV_DIR:-$HOME/.config/dev-infra/agents}"
JAIL_AGENT_NAME_RE='^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$'
JAIL_HOME=/home/claudeuser
JAIL_VOLUME_TARGETS=(.claude go .cache)
JAIL_AGENT_ALLOWLIST=""

# jail_agent_load: JAIL_AGENT checked, and its agent.conf read into
# JAIL_IMAGE, JAIL_HOME, JAIL_VOLUMES, JAIL_VOLUME_TARGETS and
# JAIL_AGENT_ALLOWLIST. Nothing to do for claude.
jail_agent_load() {
  local dir pair name path names=" "
  [[ $JAIL_AGENT =~ $JAIL_AGENT_NAME_RE ]] ||
    jail_die "JAIL_AGENT: '$JAIL_AGENT' is not an agent name (lowercase letters, digits and '-')."
  [ "$JAIL_AGENT" != claude ] || return 0
  dir="$JAIL_AGENTS_DIR/$JAIL_AGENT"
  if [ ! -f "$dir/agent.conf" ] || [ ! -f "$dir/Containerfile" ] || [ ! -f "$dir/allowlist" ]; then
    jail_die "there is no agent '$JAIL_AGENT': $dir needs a Containerfile, an agent.conf and an allowlist." \
      "The agents are claude and the folders in $JAIL_AGENTS_DIR."
  fi
  jail_conf_read "$dir/agent.conf" JAIL_AGENTCONF_ "home volumes"
  if ! [[ ${JAIL_AGENTCONF_home:-} =~ ^/[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ ]] || [[ $JAIL_AGENTCONF_home == *..* ]]; then
    jail_die "$dir/agent.conf: home has to be an absolute path such as /home/agent (got '${JAIL_AGENTCONF_home:-}')."
  fi
  JAIL_HOME="$JAIL_AGENTCONF_home"
  JAIL_VOLUMES=() JAIL_VOLUME_TARGETS=()
  for pair in ${JAIL_AGENTCONF_volumes:-}; do
    name="${pair%%:*}" path="${pair#*:}"
    if ! [[ $name =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || [ "$name" = "$pair" ] ||
       ! [[ $path =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ ]] || [[ /$path/ == */../* ]]; then
      jail_die "$dir/agent.conf: '$pair' in volumes is not name:path, a path inside the home such as home:.aider."
    fi
    case "$names" in *" $name "*) jail_die "$dir/agent.conf: the volume '$name' is there twice." ;; esac
    names="$names$name "
    JAIL_VOLUMES+=("$JAIL_VOLUME_PREFIX-$JAIL_AGENT-$name")
    JAIL_VOLUME_TARGETS+=("$path")
  done
  JAIL_IMAGE="${JAIL_AGENT_IMAGE:-localhost/$JAIL_AGENT-jail:latest}"
  JAIL_AGENT_ALLOWLIST="$dir/allowlist"
}
jail_agent_load


# --- Guard: only launch from a project directory under $DEV_PROJECTS ---
# The project bind mount uses :z, which relabels SELinux recursively, and
# everything under it becomes writable by whatever runs in the jail. So the
# mount must be exactly one project: not $HOME, not the projects root (that
# would expose every project at once), and never this repo (the launchers
# live here and run on the host).
jail_guard() {
  local here projects
  here="$(pwd -P)"

  [ -n "${DEV_PROJECTS:-}" ] || jail_die "DEV_PROJECTS is not set." \
    "Source dev.sh ('make aliases') or export DEV_PROJECTS=<your projects dir>."
  [ -d "$DEV_PROJECTS" ] || jail_die "DEV_PROJECTS ($DEV_PROJECTS) is not a directory." \
    "Create it, or point it at your projects folder: make aliases DEV_PROJECTS=<dir>."
  projects="$(readlink -f "$DEV_PROJECTS")"
  if [ "$projects" = "/" ] || [ "$projects" = "$(readlink -f "$HOME")" ]; then
    jail_die "DEV_PROJECTS cannot be / or \$HOME: it has to be a dedicated directory."
  fi

  case "$here/" in
    "$projects"/?*) ;;
    *) jail_die "run this from a project directory inside $projects (you are in $here)." ;;
  esac

  case "$here/" in
    "$JAIL_INFRA"/*) jail_die "do not run the jail from inside the infra repo ($JAIL_INFRA)." \
      "The launchers live there and run on the host." ;;
  esac
  case "$JAIL_INFRA/" in
    "$here"/*) jail_die "this directory contains the infra repo ($JAIL_INFRA); pick a single project." ;;
  esac
}

# --- Guard: named volumes left unusable by an old ':Z' mount ---
# Early versions mounted the named volumes with ':Z'. That relabels them with
# the private MCS category of THAT container (e.g. container_file_t:s0:c12,c345),
# and the label stays after ':Z' is dropped: every later container gets a new
# category and SELinux denies it ~/.claude/*.json, even though the POSIX
# permissions look fine. Claude then fails at login.
# The same symptom comes from a volume owned by another UID (e.g. after a run
# with a different --userns).
#
# Checked from inside a throwaway container with the jail's own user namespace
# and no network, so it sees the volumes exactly as Claude will (owner 1000 is
# you, through keep-id). Looking from the host does not work everywhere: on
# Linux a volume owned by one of your subordinate UIDs cannot even be stat'ed,
# and on macOS the volumes live inside the podman machine VM. Costs one short
# container start per launch; JAIL_SKIP_VOLUME_CHECK=1 skips it.
jail_check_volumes() {
  [ "${JAIL_SKIP_VOLUME_CHECK:-0}" = "1" ] && return 0
  local v mounts=() present=() out line owner ctx fix who
  [ "${#JAIL_VOLUMES[@]}" -gt 0 ] || return 0
  for v in "${JAIL_VOLUMES[@]}"; do
    podman volume inspect "$v" >/dev/null 2>&1 || continue
    mounts+=(-v "$v:/check/$v")
    present+=("$v")
  done
  [ ${#present[@]} -gt 0 ] || return 0

  out="$(podman run --rm --userns keep-id:uid=1000,gid=1000 --cap-drop ALL \
    --security-opt no-new-privileges --network none --entrypoint stat \
    "${mounts[@]}" "$JAIL_IMAGE" -c '%n %u %C' "${present[@]/#//check/}" 2>&1)" || true

  for v in "${present[@]}"; do
    # Claude's volumes hold its login: repaired in place. Another agent's
    # only hold its own state: removed, and made again at the next launch.
    fix="make fix-volumes" who=Claude
    [ "$JAIL_AGENT" = claude ] || fix="podman volume rm $v (it only holds $JAIL_AGENT's own state)" who="$JAIL_AGENT"
    line="$(printf '%s\n' "$out" | grep -m1 "^/check/$v " || true)"
    if [ -z "$line" ]; then
      case "$out" in
        *"/check/$v"*) jail_die "volume '$v' cannot be read from inside the jail." \
          "Most likely a private SELinux label left by ':Z', or files owned by another UID." \
          "$who would get 'Permission denied' on its files. Fix it with: $fix" ;;
        *) jail_die "the volume check could not run (skip it with JAIL_SKIP_VOLUME_CHECK=1):" "$out" ;;
      esac
    fi
    read -r _ owner ctx <<<"$line"
    case "$ctx" in
      *:c[0-9]*) jail_die "volume '$v' has a private SELinux label ($ctx)." \
        "$who will get 'Permission denied' on its files. Fix it with: $fix" ;;
    esac
    if [ "$owner" != 1000 ]; then
      jail_die "volume '$v' is not owned by you (UID $owner inside the jail, expected 1000)." \
        "$who will get 'Permission denied' on its files. Fix it with: $fix"
    fi
  done
}

# --- Project mount, with the host-executed paths read-only ---
# The project directory is shared with the host and with the dev container,
# and some files in it are executed OUTSIDE the jail:
#   .devcontainer  Gateway reads runArgs/mounts from it, and 'initializeCommand'
#                  runs on the host by spec. Writable, it is a way out. The
#                  nested ones of a monorepo too (see JAIL_RO_NESTED_DEPTH).
#   .devcontainer.json
#                  the same file, in the other place the spec allows.
#   .git/hooks     run by git on the host (commit, checkout, ...).
#   .git/config    core.fsmonitor / core.hooksPath / aliases run commands on the
#                  host; this also means 'git config'/'git remote add' fail in
#                  the jail.
#   .git/config.worktree, .git/commondir
#                  git reads config from the first (extensions.worktreeConfig),
#                  and takes its config and hooks from the folder the second
#                  names: one created by the jail would point git elsewhere
#                  without touching .git/config or .git/hooks.
#   .gitmodules    'git submodule update' on the host fetches from the URLs in it.
#   .envrc         direnv runs it on the host.
#   .claude/settings.json, .mcp.json
#                  Claude Code on the HOST runs the hooks, statusLine,
#                  apiKeyHelper and MCP server commands they declare, if you
#                  also open the project with Claude outside the jail.
#                  (.claude/settings.local.json stays writable, because Claude
#                  saves "always allow" there; the exit report watches it.)
#   .vscode, .idea editor settings and tasks, which run on the host side.
# Only paths that exist at launch can be overmounted: anything Claude creates
# later (e.g. a 'git init' in a project that had no .git) is not covered; the
# exit report (JAIL_WATCH_PATHS) lists the ones it creates.
# JAIL_RO_PATHS overrides the list (space separated, relative to the project);
# ro_paths in the project's profile adds to it (see jail_settings).
#
# A mount pins one path, not the folders above it: the jail could rename
# .git, make a new one with a config and hooks of its own, and the host's git
# would read those. So every folder between the project and a read-only path
# is mounted onto itself as well, read-write: a mount point cannot be renamed
# or removed (EBUSY). The price is that rename(2) across one of those folders
# fails with EXDEV: 'mv' copies instead, 'git mv' from one part of a monorepo
# to another does not work in the jail (see jail_ro_mounts).
#
# The label is the SHARED one (:z, container_file_t with no MCS category), not
# a private ':Z'. The project is meant to be open in several containers at
# once (this jail, the dev container, a second jail), and ':Z' relabels the
# whole tree for one container only: whichever starts last would cut the
# others off mid-session with 'Permission denied'. A project left with a
# private label by an older version is fixed by the next launch.
JAIL_DEFAULT_RO_PATHS=".devcontainer .devcontainer.json .git/hooks .git/config .git/config.worktree .git/commondir .gitmodules .envrc .claude/settings.json .mcp.json .vscode .idea"

# Below the top level, the same host-run files show up in more places, found
# at launch down to JAIL_RO_NESTED_DEPTH levels (default 4; 0 turns this scan
# off), skipping node_modules and vendor so a big tree stays fast:
#   - nested .devcontainer folders: a monorepo with one dev container per
#     part (api/.devcontainer, web/.devcontainer, see newproj-mono);
#   - nested git repositories: their hooks, config, config.worktree and
#     commondir;
#   - .git FILES (submodule checkouts, worktrees): the file itself, whose
#     'gitdir:' line decides where git goes, and the git directory it points
#     to when that is inside the project. When it is outside, the jail cannot
#     reach it (it is not mounted): a note says git will not work for it
#     inside the jail. Submodules keep theirs under .git/modules: the hooks
#     and config there too;
#   - what those git files point git to, the top-level .git's included:
#     the folder a commondir names, the files a config includes, and the
#     hooks folder core.hooksPath names (see jail_ro_gitrefs).
# The top-level .devcontainer and the files in .git stay under JAIL_RO_PATHS,
# so overriding that list still decides about them.
JAIL_RO_NESTED_DEPTH="${JAIL_RO_NESTED_DEPTH:-4}"

# Paths the exit report watches besides JAIL_WATCH_PATHS, found by the scan:
# whole paths, relative to the project, never split or globbed.
JAIL_WATCH_MORE=()
# Every path the launcher tried to mount read-only, there or not: the exit
# report lists the ones that appear, or that are a symlink and change.
JAIL_WATCH_RO=()

# jail_printable TEXT: TEXT with its control characters as '?', for a name
# that comes from the project (the jail can create it) on its way to your
# terminal: an escape sequence there could rewrite or hide earlier lines.
jail_printable() {
  printf '%s' "${1//[[:cntrl:]]/?}"
}

# jail_ro_add REL: mount the project's REL read-only, if it exists and is not
# queued yet. Uses jail_project_flags's locals 'here', 'ro_rels' and
# 'ro_reals'; jail_ro_mounts turns them into flags.
# REL can be a symlink, or go through one: Claude can leave one in the
# project for the next launch (.idea -> somewhere). The mount source follows
# it on the host, while crun refuses a target that is a symlink inside the
# container, so podman would either fail to start or mount whatever the link
# points to. The path is resolved first: what it points to inside the project
# is mounted at its real place, and anything that leads out of the project
# (also a '..') is not mounted at all, with a note.
# Paths are compared whole: they can hold spaces, so a list joined with
# spaces would let one name ('x .git/hooks y') hide another.
jail_ro_add() {
  local real rel r
  case "/$1/" in
    */../*) jail_die "the read-only path '$(jail_printable "$1")' leads out of the project." \
      "Check JAIL_RO_PATHS, or ro_paths in the project's profile." ;;
  esac
  JAIL_WATCH_RO+=("$1")
  [ -e "$here/$1" ] || return 0
  real="$(readlink -f "$here/$1")"
  case "$real/" in
    "$here"/?*) rel="${real#"$here"/}" ;;
    *) printf 'NOTE: %s leads out of the project (to %s): not mounted in the jail.\n' \
         "$(jail_printable "$1")" "$(jail_printable "$real")" >&2
       return 0 ;;
  esac
  for r in ${ro_rels[@]+"${ro_rels[@]}"}; do
    [ "$r" != "$rel" ] || return 0
  done
  ro_rels+=("$rel")
  ro_reals+=("$real")
}

# jail_ro_named PATH BASE: a path that a git config file names (an included
# file, core.hooksPath), PATH as written there and BASE the folder it is
# relative to. Inside the project it is watched, since the jail could create
# it, and mounted read-only if it exists. The config may name anything, so
# nothing here stops the launch.
jail_ro_named() {
  local path="$1" rest="" real
  case "$path" in
    \~/*) path="$HOME/${path#\~/}" ;;
    /*) ;;
    *) path="$2/$path" ;;
  esac
  # The nearest part that exists, resolved; the rest as written.
  while [ ! -e "$path" ] && [ ! -L "$path" ]; do
    rest="/$(basename "$path")$rest"
    path="$(dirname "$path")"
  done
  case "$rest/" in */../*|*/./*) return 0 ;; esac
  real="$(readlink -f "$path")" || return 0
  real="$real$rest"
  case "$real/" in
    "$here"/?*) real="${real#"$here"/}" ;;
    *) return 0 ;;
  esac
  JAIL_WATCH_MORE+=("$real")
  [ -n "$rest" ] || jail_ro_add "$real"
}

# jail_ro_gitconfig CONFIG WORKTREE: CONFIG is a git config file in the
# project, WORKTREE the folder its repository checks out (both relative). What
# it makes git read from elsewhere, when that is in the project: the files it
# includes (include.path, includeIf.*.path), and the hooks folder core.hooksPath
# names (husky, lefthook; .git/hooks is then unused). Read with 'git config
# --file' from /, so no repository is opened and nothing in it runs. Without
# git on this machine there is nothing to read it with, and nothing to run it
# either.
jail_ro_gitconfig() {
  local cfg="$here/$1" wt="$here/$2" origin kv
  { [ -f "$cfg" ] && command -v git >/dev/null 2>&1; } || return 0
  # -z: 'file:<path>' NUL '<key>' LF '<value>' NUL, for each entry.
  while IFS= read -r -d '' origin && IFS= read -r -d '' kv; do
    case "$kv" in *$'\n'*) ;; *) continue ;; esac
    origin="${origin#file:}"
    case "${kv%%$'\n'*}" in
      core.hookspath)
        jail_ro_named "${kv#*$'\n'}" "$wt" ;;
      include.path|includeif.*.path)
        jail_ro_named "${kv#*$'\n'}" "$(dirname "$origin")" ;;
    esac
  done < <(cd / && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR \
             git config -z --file "$cfg" --includes --show-origin --list 2>/dev/null)
}

# jail_ro_gitrefs DIR WORKTREE [main]: what git reads besides the files in
# DIR, a git directory in the project, WORKTREE the folder it checks out (both
# relative). DIR/commondir names the folder whose config and hooks git uses:
# the git directory of a worktree has one, a repository's own .git ('main')
# never does, so there a note says so. That folder's hooks and config are
# protected when it is in the project. Then the configs (jail_ro_gitconfig).
jail_ro_gitrefs() {
  local dir="$1" wt="$2" line common=""
  if [ -f "$here/$dir/commondir" ]; then
    line="$(head -n 1 "$here/$dir/commondir")"
    case "$line" in /*) common="$line" ;; *) common="$here/$dir/$line" ;; esac
    common="$(cd "$common" 2>/dev/null && pwd -P)" || common=""
    if [ -n "$common" ] && [ -n "${3:-}" ]; then
      printf 'NOTE: %s/commondir makes git, here and on your host, read its config and hooks from %s.\n' \
        "$(jail_printable "$dir")" "$(jail_printable "$common")" >&2
      printf '      A repository'\''s .git does not have one: look at it before you use git there.\n' >&2
    fi
    case "$common/" in
      /) ;;
      "$here"/?*)
        common="${common#"$here"/}"
        jail_ro_add "$common/hooks"
        jail_ro_add "$common/config"
        jail_ro_add "$common/config.worktree" ;;
      *) [ -n "${3:-}" ] || printf 'NOTE: %s/commondir points to a git directory outside the project (%s).\n' \
           "$(jail_printable "$dir")" "$(jail_printable "$common")" >&2
         common="" ;;
    esac
  fi
  jail_ro_gitconfig "$dir/config" "$wt"
  jail_ro_gitconfig "$dir/config.worktree" "$wt"
  [ -z "$common" ] || jail_ro_gitconfig "$common/config" "$wt"
}

# jail_ro_gitdir DIR WORKTREE [main]: protect DIR, a git directory in the
# project: the files in it that run commands on the host or point git
# elsewhere, then what they point to (jail_ro_gitrefs).
jail_ro_gitdir() {
  local f
  for f in hooks config config.worktree commondir; do jail_ro_add "$1/$f"; done
  jail_ro_gitrefs "$@"
}

# jail_ro_gitfile REL: REL is a .git file ('gitdir: <path>'). It is mounted
# read-only itself, so its gitdir line cannot be pointed elsewhere, and the
# git directory it names is protected, or noted as out of reach.
jail_ro_gitfile() {
  local line target
  [ -f "$here/$1" ] || return 0
  jail_ro_add "$1"
  line="$(head -n 1 "$here/$1" 2>/dev/null)"
  case "$line" in
    "gitdir: "*) target="${line#gitdir: }" ;;
    *) return 0 ;;
  esac
  case "$target" in /*) ;; *) target="$(dirname "$here/$1")/$target" ;; esac
  target="$(cd "$target" 2>/dev/null && pwd -P)" || return 0
  case "$target/" in
    "$here"/?*)
      jail_ro_gitdir "${target#"$here"/}" "$(dirname "$1")" ;;
    *) printf 'NOTE: %s points to a git directory outside the project (%s):\n      git cannot use it inside the jail, and the jail cannot change it.\n' \
         "$(jail_printable "$1")" "$(jail_printable "$target")" >&2 ;;
  esac
}

# jail_find_nested DIR and jail_find_modules DIR: what the nested scan looks
# for in the project DIR, as absolute paths ending in NUL. The launch mounts
# what they find; the exit report runs them again to list what is new.
jail_find_nested() {
  # "$1/." so the project's own name never matches a pruned name.
  find "$1/." -maxdepth "$JAIL_RO_NESTED_DEPTH" \
    \( -name node_modules -o -name vendor \) -prune -o \
    \( -name .devcontainer -o -name .git \) -print0 -prune 2>/dev/null
}
# Submodules keep their git directories under .git/modules/<name>.
jail_find_modules() {
  [ -d "$1/.git/modules" ] || return 0
  find "$1/.git/modules" -maxdepth $((JAIL_RO_NESTED_DEPTH * 2)) \
    \( -type d -name hooks -o -type f -name config -o \
       -type l \( -name hooks -o -name config \) \) -print0 -prune 2>/dev/null
}

# jail_ro_scan: the nested scan described above JAIL_RO_NESTED_DEPTH.
jail_ro_scan() {
  local p
  while IFS= read -r -d '' p; do
    jail_ro_add "${p#"$here"/}"
  done < <(jail_find_modules "$here")

  while IFS= read -r -d '' p; do
    p="${p#"$here"/./}"
    case "$p" in
      .devcontainer) ;;                              # top level: JAIL_RO_PATHS
      .git)
        if [ -f "$here/.git" ]; then
          jail_ro_gitfile .git
        elif [ -d "$here/.git" ]; then
          jail_ro_gitrefs .git . main                # its files: JAIL_RO_PATHS
        fi ;;
      */.devcontainer) jail_ro_add "$p" ;;
      */.git)
        if [ -d "$here/$p" ]; then
          jail_ro_gitdir "$p" "$(dirname "$p")" main
        else
          jail_ro_gitfile "$p"
        fi ;;
    esac
  done < <(jail_find_nested "$here")
}

# jail_bind SRC DST [OPTION]: add a bind mount to JAIL_PROJECT_FLAGS. OPTION is
# ro (read-only) or z (shared SELinux label). -v splits its value at every
# colon and cannot escape one, so a folder called 'a:b' in the project would
# stop every launch: those paths go through --mount, whose value is a CSV
# record (each field in double quotes, a quote in it doubled).
jail_bind() {
  local src="$1" dst="$2" opt="${3:-}" q='"'
  case "$src$dst" in
    *:*)
      src="${src//$q/$q$q}" dst="${dst//$q/$q$q}"
      case "$opt" in ro) opt=",ro=true" ;; z) opt=",relabel=shared" ;; esac
      JAIL_PROJECT_FLAGS+=(--mount "type=bind,${q}src=$src$q,${q}dst=$dst$q$opt") ;;
    *) JAIL_PROJECT_FLAGS+=(-v "$src:$dst${opt:+:$opt}") ;;
  esac
}

# jail_ro_mounts: JAIL_PROJECT_FLAGS gets each folder above a read-only path
# mounted onto itself, read-write and shallowest first, then the read-only
# paths. A folder that is a mount point cannot be renamed or removed, so the
# path the host reads stays the one that was checked (see the note above
# JAIL_DEFAULT_RO_PATHS). A folder that is, or is inside, a read-only path is
# left alone: it is read-only already, and mounting it read-write would undo
# that.
jail_ro_mounts() {
  local rel rest up r skip pinned=() i
  for rel in ${ro_rels[@]+"${ro_rels[@]}"}; do
    rest="$rel" up=""
    while :; do
      case "$rest" in */*) ;; *) break ;; esac
      up="${up:+$up/}${rest%%/*}"
      rest="${rest#*/}"
      skip=0
      for r in "${ro_rels[@]}"; do
        case "$up/" in "$r"/*) skip=1; break ;; esac
      done
      for r in ${pinned[@]+"${pinned[@]}"}; do
        [ "$r" != "$up" ] || { skip=1; break; }
      done
      [ "$skip" = 1 ] && continue
      pinned+=("$up")
      jail_bind "$here/$up" "$JAIL_HOME/project/$up"
    done
  done
  [ "${#ro_rels[@]}" -gt 0 ] || return 0
  for i in "${!ro_rels[@]}"; do
    jail_bind "${ro_reals[$i]}" "$JAIL_HOME/project/${ro_rels[$i]}" ro
  done
}

jail_project_flags() {
  local here p ro_rels=() ro_reals=()
  here="$(pwd -P)"
  # The label tells 'make restore-snapshot' a jail is using this project.
  JAIL_PROJECT_FLAGS=(--label "dev-infra.project=$here")
  jail_bind "$here" "$JAIL_HOME/project" z
  JAIL_WATCH_MORE=() JAIL_WATCH_RO=()
  for p in $JAIL_RO_PATHS; do jail_ro_add "$p"; done
  case "$JAIL_RO_NESTED_DEPTH" in
    ''|*[!0-9]*) jail_die "JAIL_RO_NESTED_DEPTH must be a number (got '$JAIL_RO_NESTED_DEPTH')." ;;
  esac
  [ "$JAIL_RO_NESTED_DEPTH" -eq 0 ] || jail_ro_scan
  jail_ro_mounts
}

# --- Container name: unique per launch, so several projects can run at once ---
jail_name() {
  local base
  base="$(basename "$(pwd -P)" | tr -c 'a-zA-Z0-9_.-' '-')"
  printf '%s-%s-%s' "$JAIL_AGENT" "${base%-}" "$$"
}

# --- Shared limits and hardening ---
# --memory-swap equal to --memory disables swap on purpose.
# Note: --memory/--pids-limit require cgroups v2 delegation (the default on
# current systemd distributions). If podman warns that it is ignoring them,
# check the delegation of user@.service; it does not affect writability.
# JAIL_MEMORY and JAIL_PIDS, or the profile's memory and pids, change them;
# jail_settings adds the flags.
JAIL_DEFAULT_MEMORY=16g
JAIL_DEFAULT_PIDS=2048

# -t only with a terminal on both ends, so the launchers also work from
# scripts and tests ('claude-jail -p "..." < prompt.txt').
JAIL_TTY_FLAGS=(-i)
if [ -t 0 ] && [ -t 1 ]; then JAIL_TTY_FLAGS=(-it); fi

# Used by the launchers that source this file; the commas belong to keep-id.
# shellcheck disable=SC2034,SC2054
JAIL_FLAGS=(
  "${JAIL_TTY_FLAGS[@]}"
  --name "$(jail_name)"
  --label "dev-infra.agent=$JAIL_AGENT"
  --userns "keep-id:uid=1000,gid=1000"
  --security-opt no-new-privileges
  --cap-drop ALL
  -e TMPDIR="$JAIL_HOME/tmp"
  --tmpfs "$JAIL_HOME/tmp:rw,size=1g,mode=1777"
  --tmpfs /tmp:rw,size=1g,mode=1777
)
# Named volumes (claude: claude-home on ~/.claude, claude-gopath on ~/go,
# claude-gocache on ~/.cache): podman already labels these for container
# use, so :Z is unnecessary here, and harmful: see jail_check_volumes.
if [ "${#JAIL_VOLUMES[@]}" -gt 0 ]; then
  for i in "${!JAIL_VOLUMES[@]}"; do
    JAIL_FLAGS+=(-v "${JAIL_VOLUMES[$i]}:$JAIL_HOME/${JAIL_VOLUME_TARGETS[$i]}")
  done
  unset i
fi

# --- Shared skills: the devkit plugin, read-only ---
# Loaded in every project as /devkit:<skill> (see devkit/README.md). A plugin
# and not ~/.claude/skills because personal skills replace project skills of
# the same name, and plugin skills are namespaced. Read-only so Claude cannot
# edit the skills it runs with: an injection in one project must not be able
# to plant instructions that load in every later session. Shared label (:z)
# for the same reason as the project mount: several jails read it at once.
# JAIL_PLUGIN_DIR= (empty) leaves it out.
JAIL_PLUGIN_DIR="${JAIL_PLUGIN_DIR-$JAIL_INFRA/devkit}"
if [ "$JAIL_AGENT" = claude ] && [ -n "$JAIL_PLUGIN_DIR" ] && [ -d "$JAIL_PLUGIN_DIR" ]; then
  # The comma belongs to the mount options (ro,z).
  # shellcheck disable=SC2054
  JAIL_FLAGS+=(
    -v "$JAIL_PLUGIN_DIR":/opt/devkit:ro,z
    -e CLAUDE_CODE_PLUGIN_DIRS=/opt/devkit
  )
fi

# --- Personal skills, read-only ---
# Your own skills, loaded as on the host: ~/.claude/skills, no prefix.
# 'make personal-skills' copies them into <repo>/personal-skills (gitignored),
# a path the podman machine shares on macOS; ~/.claude itself is never
# mounted, it holds your host credentials. Read-only for the same reason as
# devkit. Mounted over the claude-home volume, so a skills/ folder inside that
# volume is hidden while this is in place.
# JAIL_PERSONAL_SKILLS_DIR=<dir> picks another directory, empty leaves it out.
JAIL_PERSONAL_SKILLS_DIR="${JAIL_PERSONAL_SKILLS_DIR-$JAIL_INFRA/personal-skills}"
if [ "$JAIL_AGENT" = claude ] && [ -n "$JAIL_PERSONAL_SKILLS_DIR" ] && [ -d "$JAIL_PERSONAL_SKILLS_DIR" ]; then
  # :z relabels the directory recursively, and the mount exposes all of it.
  case "$(readlink -f "$JAIL_PERSONAL_SKILLS_DIR")" in
    /|"$(readlink -f "$HOME")"|"$(readlink -f "$HOME")/.claude")
      jail_die "JAIL_PERSONAL_SKILLS_DIR cannot be /, \$HOME or ~/.claude ($JAIL_PERSONAL_SKILLS_DIR)." \
        "Point it at a folder that only holds skills, or run 'make personal-skills'." ;;
  esac
  # shellcheck disable=SC2054
  JAIL_FLAGS+=(-v "$JAIL_PERSONAL_SKILLS_DIR":/home/claudeuser/.claude/skills:ro,z)
fi

# --- Watched files: what changed in the project while Claude ran ---
# Read-only mounts only protect paths that exist at launch, and the host also
# runs files that cannot be read-only because Claude has to edit them: the
# Makefile, package.json scripts, CI workflows, shell scripts. So the launcher
# takes a snapshot of those before the container starts and, when it exits
# (normally, with an error or on Ctrl-C), lists the ones that were created,
# changed or deleted, for you to review before running them on the host.
# Computed on the host, never in the jail; Claude's exit code is kept.
# JAIL_WATCH_PATHS: space-separated paths or globs relative to the project
# (directories are walked); empty turns the report off. watch_paths in the
# project's profile adds to the list (see jail_settings).
# Most read-only paths are watched too: a read-only mount only covers what
# exists at launch, so this lists the ones Claude creates. And
# .claude/settings.local.json, which stays writable on purpose. The scan adds
# what git's own files name (JAIL_WATCH_MORE: a core.hooksPath folder, an
# included config), which may not exist yet either.
# Every read-only path, nested ones included, is also watched as a whole: one
# that appears during the session gets one line ('created .idea/'), unless its
# files are listed already. What is inside a .idea or .vscode that was there
# at launch is not compared: the jail cannot write it, but your IDE does.
JAIL_DEFAULT_WATCH_PATHS="Makefile GNUmakefile makefile package.json composer.json go.mod .envrc .github/workflows *.sh .git/hooks .git/config .git/config.worktree .git/commondir .gitmodules .claude/settings.json .claude/settings.local.json .mcp.json .devcontainer .devcontainer.json"

# jail_sha256: the SHA-256 of stdin, with whatever this host has.
jail_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 | cut -d' ' -f1
  else openssl dgst -sha256 -r | cut -d' ' -f1
  fi
}

# jail_watch_files: the watched files and symlinks under the current folder,
# each ending in NUL. A symlink is listed, never followed into a folder: it
# can lead anywhere on the host.
jail_watch_files() {
  local p f
  {
    for p in $JAIL_WATCH_PATHS; do
      for f in $p; do printf '%s\0' "$f"; done
    done
    for f in ${JAIL_WATCH_MORE[@]+"${JAIL_WATCH_MORE[@]}"}; do printf '%s\0' "$f"; done
  } | while IFS= read -r -d '' f; do
    if [ -L "$f" ] || [ -f "$f" ]; then printf '%s\0' "$f"
    elif [ -d "$f" ]; then find "$f" \( -type f -o -type l \) -print0 2>/dev/null || true
    fi
  done
}

# jail_watch_roots: the paths watched as a whole, each ending in NUL: the
# read-only ones of this launch, and what the nested scan finds now.
jail_watch_roots() {
  local p
  for p in ${JAIL_WATCH_RO[@]+"${JAIL_WATCH_RO[@]}"}; do printf '%s\0' "$p"; done
  [ "$JAIL_RO_NESTED_DEPTH" -gt 0 ] || return 0
  { jail_find_nested "$PWD" || true; jail_find_modules "$PWD" || true; } |
    while IFS= read -r -d '' p; do
      p="${p#"$PWD"/}"
      printf '%s\0' "${p#./}"
    done
}

# jail_watch_hash FILE: its SHA-256, or a word when the host cannot read it.
# Nothing here may fail: the launchers run with 'set -e', and a 'chmod 000' in
# the jail would cut the report short.
jail_watch_hash() {
  if [ -r "$1" ]; then jail_sha256 < "$1"; else echo unreadable; fi
}

# jail_watch_snapshot DIR: what the report compares, one line per entry:
#   F<TAB>path<TAB>type<TAB>link target<TAB>sha256   a watched file
#   R<TAB>path<TAB>type<TAB>link target<TAB>         a path watched as a whole
# type is l (symlink), d (folder), x (executable file) or - (other). The hash
# of a symlink is that of the file it leads to, when that is in the project.
# Names come from the jail: control characters, which could break the lines or
# reach your terminal, become '?'.
# A file found under two names that only differ in case is listed once, by
# inode: on a case-insensitive file system (the macOS default) 'makefile' and
# 'Makefile' are the same file. A hard link has the inode too, but another
# name, and stays.
jail_watch_snapshot() {
  (
    cd "$1" || exit 0
    jail_watch_files | while IFS= read -r -d '' f; do
      t=- to="" sum=""
      if [ -L "$f" ]; then
        t=l to="$(readlink "$f")"
        case "$(readlink -f "$f" 2>/dev/null)" in
          "$PWD"/*) [ ! -f "$f" ] || sum="$(jail_watch_hash "$f")" ;;
        esac
      else
        [ ! -x "$f" ] || t=x
        sum="$(jail_watch_hash "$f")"
      fi
      # 'ls -di' is the portable way to read an inode ('stat' takes different
      # flags on GNU and BSD); only the number is used, never the name.
      # shellcheck disable=SC2012
      printf '%s\tF\t%s\t%s\t%s\t%s\n' "$(ls -di -- "$f" | awk 'NR == 1 { print $1 }')" \
        "${f//[[:cntrl:]]/?}" "$t" "${to//[[:cntrl:]]/?}" "$sum"
    done | awk -F'\t' '!seen[$1 FS tolower($3)]++ { sub(/^[^\t]*\t/, ""); print }'
    jail_watch_roots | while IFS= read -r -d '' f; do
      t=- to=""
      if [ -L "$f" ]; then t=l to="$(readlink "$f")"
      elif [ -d "$f" ]; then t=d
      elif [ ! -e "$f" ]; then continue
      fi
      printf 'R\t%s\t%s\t%s\t\n' "${f//[[:cntrl:]]/?}" "$t" "${to//[[:cntrl:]]/?}"
    done
  ) | sort -u
}

# jail_watch_compare BEFORE: compare that snapshot with the one on stdin, one
# line per change: "path<TAB>what happened<TAB>link target". A path watched as
# a whole is left out when its files, or itself, are listed already.
jail_watch_compare() {
  awk -F'\t' '
    { key = $1 FS $2; state = $3 FS $4 FS $5 }
    side == "before" { before[key] = state; next }
    { after[key] = state }
    END {
      for (pass = 1; pass <= 2; pass++) {
        kind = pass == 1 ? "F" : "R"
        split("", verbs)
        for (key in after) if (substr(key, 1, 1) == kind && before[key] != after[key])
          verbs[key] = before[key] != "" ? "changed" : "created"
        for (key in before) if (substr(key, 1, 1) == kind && before[key] != "" && !(key in after))
          verbs[key] = "deleted"
        for (key in verbs) {
          path = substr(key, 3)
          split((verbs[key] == "deleted") ? before[key] : after[key], part, FS)
          if (kind == "R" && ((path in out) || (part[1] != "l" && (path in inside)))) continue
          out[path] = path (part[1] == "d" ? "/" : "") FS verbs[key] FS part[2]
          if (kind == "F") while (sub(/\/[^\/]*$/, "", path)) inside[path] = 1
        }
      }
      for (path in out) print out[path]
    }
  ' side=before "$1" side=after - | sort
}

# jail_watch_start: snapshot now, report from an EXIT trap. Call it right
# before 'podman run'. The trap also points at the project's snapshot, when
# jail_snapshot_take took one (see "Snapshots").
jail_watch_start() {
  [ -z "${JAIL_SNAPSHOT_FILE:-}" ] || jail_at_exit jail_watch_report
  [ -n "$JAIL_WATCH_PATHS" ] || return 0
  if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1 &&
     ! command -v openssl >/dev/null 2>&1; then
    echo "WARNING: no sha256sum, shasum or openssl on this host: no report of changed files." >&2
    return 0
  fi
  JAIL_WATCH_DIR="$(pwd -P)"
  JAIL_WATCH_BEFORE="$(mktemp "${TMPDIR:-/tmp}/claude-jail-watch.XXXXXX")"
  jail_watch_snapshot "$JAIL_WATCH_DIR" > "$JAIL_WATCH_BEFORE"
  jail_at_exit jail_watch_report
}

# jail_watch_report: compare with the snapshot and print what changed to
# stderr, then where the project's snapshot is. Runs as the EXIT trap, so it
# does not change the exit status.
jail_watch_report() {
  local changes=""
  if [ -n "${JAIL_WATCH_BEFORE:-}" ] && [ -f "$JAIL_WATCH_BEFORE" ]; then
    changes="$(jail_watch_snapshot "$JAIL_WATCH_DIR" | jail_watch_compare "$JAIL_WATCH_BEFORE")"
    rm -f -- "$JAIL_WATCH_BEFORE"
  fi
  if [ -n "$changes" ]; then
    {
      echo ""
      echo ">> Claude changed files that your host runs (make, npm scripts, git hooks,"
      echo "   direnv, CI, your editor). Review them before you run anything from this"
      echo "   project or open it in your editor:"
      printf '%s\n' "$changes" | awk -F'\t' '
        $3 == "" { printf "     %-8s %s\n", $2, $1; next }
        { links = links sprintf("     %-8s %s -> %s\n", $2, $1, $3) }
        END { if (links != "") printf "   Symlinks, and where they lead:\n%s", links }'
      if printf '%s\n' "$changes" | grep -qE '(^|/)\.git/(commondir|config\.worktree)'$'\t'; then
        echo "   .git/commondir and .git/config.worktree change where git on your host reads"
        echo "   its config and hooks from: look at them before you run git in this project."
      fi
    } >&2
  fi
  if [ -n "${JAIL_SNAPSHOT_FILE:-}" ]; then
    printf '\n>> The project as it was before this session: %s\n' "$JAIL_SNAPSHOT_FILE" >&2
    printf "   To go back to it: make restore-snapshot PROJECT='%s'\n" "$JAIL_SNAPSHOT_PROJECT" >&2
  fi
}

# --- Snapshots ---
# 'snapshot = on' in a project's profile (or JAIL_SNAPSHOT=on) makes both
# launchers save the project before the jail starts: a tar.gz of the whole
# directory, .git included, without the dependency folders (JAIL_SNAPSHOT_
# EXCLUDE, by name at any depth: node_modules vendor .pnpm-store; pnpm
# puts its store at the root of a project on its own filesystem), in
#   $JAIL_SNAPSHOTS_DIR/<project>/<date>-<time>.tar.gz
# outside every project, where the jail cannot reach it (in the project, the
# jail could delete it along with everything else). Only you can read it: it
# holds what the project holds, .env files too. The last JAIL_SNAPSHOT_KEEP
# (default 5) of each project are kept.
# It is taken with tar on the host, never with git: git reads the project's
# .git/config, which the jail may have written (a core.fsmonitor or a clean
# filter would run on the host). tar only reads files; symlinks are stored as
# symlinks, never followed.
# 'make restore-snapshot PROJECT=<path>' puts one back (snapshot.sh).
JAIL_SNAPSHOTS_DIR="${JAIL_SNAPSHOTS_DIR:-$HOME/.local/share/dev-infra/snapshots}"
JAIL_SNAPSHOT_EXCLUDE="${JAIL_SNAPSHOT_EXCLUDE-node_modules vendor .pnpm-store}"
JAIL_SNAPSHOT_KEEP="${JAIL_SNAPSHOT_KEEP:-5}"

# jail_project_rel: the current directory's path under $DEV_PROJECTS (a
# project: jail_guard checks that first).
jail_project_rel() {
  local here projects
  here="$(pwd -P)"
  projects="$(readlink -f "$DEV_PROJECTS")"
  printf '%s\n' "${here#"$projects"/}"
}

# jail_snapshot_dir: the snapshots folder of the current project, checked to
# be outside $DEV_PROJECTS.
jail_snapshot_dir() {
  local dir
  dir="$JAIL_SNAPSHOTS_DIR/$(jail_project_rel)"
  jail_outside_projects "$dir" "the snapshots folder" \
    "Keep snapshots in ~/.local/share/dev-infra/snapshots, or point JAIL_SNAPSHOTS_DIR outside DEV_PROJECTS."
  printf '%s\n' "$dir"
}

# jail_snapshot_take: save the current project (see above), drop the oldest
# beyond JAIL_SNAPSHOT_KEEP, and set JAIL_SNAPSHOT_FILE and
# JAIL_SNAPSHOT_PROJECT for the report at exit. tar writes to a file of its
# own (.part.<random>), which gets the snapshot's name once it is complete:
# two launches in the same second do not write to the same one, and an
# interrupted launch (Ctrl-C) removes it. One that could not (the machine
# went down) is removed by a later launch, when it is over a day old.
jail_snapshot_take() {
  local here dir name file e old count args=()
  here="$(pwd -P)"
  case "$JAIL_SNAPSHOT_KEEP" in
    ''|*[!0-9]*|0) jail_die "JAIL_SNAPSHOT_KEEP must be a whole number above 0 (got '$JAIL_SNAPSHOT_KEEP')." ;;
  esac
  dir="$(jail_snapshot_dir)" || exit 1
  (umask 077 && mkdir -p "$dir") || jail_die "could not create the snapshots folder $dir."
  chmod go-rwx "$JAIL_SNAPSHOTS_DIR" 2>/dev/null || true
  name="$(date +%Y%m%d-%H%M%S)"
  # A global: the trap runs after this function's locals are gone.
  JAIL_SNAPSHOT_PART="$(mktemp "$dir/$name.tar.gz.part.XXXXXX")" ||
    jail_die "could not write to the snapshots folder $dir."
  trap 'rm -f -- "$JAIL_SNAPSHOT_PART"' EXIT
  # read -a: no glob expansion of an exclude pattern here.
  read -r -a e <<<"$JAIL_SNAPSHOT_EXCLUDE"
  for old in ${e[@]+"${e[@]}"}; do args+=("--exclude=$old"); done
  if ! (umask 077 && tar -czf "$JAIL_SNAPSHOT_PART" ${args[@]+"${args[@]}"} -C "$here" .); then
    jail_die "could not save a snapshot of the project (see the tar error above)." \
      "Turn snapshots off for this launch with JAIL_SNAPSHOT=off."
  fi
  # Another launch of the same second may have taken the name by now.
  [ ! -e "$dir/$name.tar.gz" ] || name="$name-$$"
  file="$dir/$name.tar.gz"
  mv -f -- "$JAIL_SNAPSHOT_PART" "$file"
  trap - EXIT
  [ "${#JAIL_EXIT_HOOKS[@]}" -eq 0 ] || trap jail_exit_run EXIT
  find "$dir" -maxdepth 1 -type f -name '*.tar.gz.part*' -mtime +1 -exec rm -f -- {} +
  # Names sort by date: keep the newest JAIL_SNAPSHOT_KEEP.
  count=0
  while IFS= read -r old; do
    count=$((count + 1))
    [ "$count" -le "$JAIL_SNAPSHOT_KEEP" ] || rm -f -- "$old"
  done < <(find "$dir" -maxdepth 1 -type f -name '*.tar.gz' | sort -r)
  JAIL_SNAPSHOT_FILE="$file" JAIL_SNAPSHOT_PROJECT="$here"
  printf 'Snapshot: %s (%s)\n' "$file" "$(du -h "$file" | cut -f1 | tr -d ' ')" >&2
}

# --- Per-project profile ---
# Settings for one project, kept on the HOST and outside every project:
#   ~/.config/dev-infra/projects/<project>.conf
# <project> is the launch directory relative to $DEV_PROJECTS: a jail started
# in $DEV_PROJECTS/acme/api reads acme/api.conf. Never inside the project:
# the jail can write there, and can create a file that did not exist at
# launch. A profile that is, or leads to, a path inside $DEV_PROJECTS is
# refused for the same reason. 'make profile PROJECT=<path>' writes one with
# every key commented out.
#
# Parsed, never sourced: 'key = value' lines and '#' comment lines, read
# literally (no quotes, $ or backslashes, so nothing in it can run). An
# unknown key, a key set twice or a line without '=' stops the launch, so a
# typo cannot leave the default in place without a word.
#   memory       memory limit, swap off             as JAIL_MEMORY
#   pids         process limit                      as JAIL_PIDS
#   network      no longer used: claude-jail refuses as JAIL_NETWORK
#                it, claude-jailed ignores it      (see "The open proxy")
#   ro_paths     more paths to mount read-only      added to the defaults
#   watch_paths  more paths for the exit report     added to the defaults
#   allowlist    more hosts for claude-jailed       as JAIL_ALLOWLIST (see
#                                                   "Per-project allowlist")
#   mcp          MCP servers for claude-jailed      as JAIL_MCP_SERVERS (see
#                                                   "MCP servers")
#   image        full, go, node or php              as JAIL_VARIANT (see
#                                                   "Image variants")
#   snapshot     on or off                          as JAIL_SNAPSHOT (see
#                                                   "Snapshots")
#   postgres     a PostgreSQL for each launch       as JAIL_POSTGRES (see
#   postgres_*   (db, user, alias, env, init,       "Services of a session")
#                memory)
# The two lists only add: a profile can protect more, never less, and a path
# added to the defaults later also covers the projects that have a profile.
# The environment wins over the profile, and JAIL_RO_PATHS and
# JAIL_WATCH_PATHS still replace their whole list.
JAIL_PROFILES_DIR="${JAIL_PROFILES_DIR:-$HOME/.config/dev-infra/projects}"
JAIL_PROFILE_KEYS="memory pids network ro_paths watch_paths allowlist mcp image snapshot postgres postgres_db postgres_user postgres_alias postgres_env postgres_init postgres_memory"

# jail_profile_path: the profile file of the current directory, a project
# under $DEV_PROJECTS (jail_guard checks that first).
jail_profile_path() {
  printf '%s/%s.conf\n' "$JAIL_PROFILES_DIR" "$(jail_project_rel)"
}

# jail_realpath PATH: PATH with its symlinks resolved, also when it does not
# exist yet: its nearest existing part resolved, then the rest as written.
# (BSD readlink -f fails on a path that does not exist, and on a dangling
# symlink: that part is then kept as it is.)
jail_realpath() {
  local path="$1" rest="" real
  while [ ! -e "$path" ] && [ ! -L "$path" ]; do
    rest="/$(basename "$path")$rest"
    path="$(dirname "$path")"
  done
  real="$(readlink -f "$path" 2>/dev/null)" || real="$path"
  printf '%s%s\n' "$real" "$rest"
}

# jail_outside_projects FILE WHAT HINT: stop when FILE is, or leads to, a path
# inside $DEV_PROJECTS, where the jail can write (and read). FILE need not
# exist yet; its nearest existing parent is resolved. WHAT names it in the
# message, HINT says where it belongs. Without DEV_PROJECTS (a script run by
# hand, not through make) there is nothing to compare with.
jail_outside_projects() {
  local real projects
  [ -n "${DEV_PROJECTS:-}" ] || return 0
  real="$(jail_realpath "$1")"
  projects="$(jail_realpath "$DEV_PROJECTS")"
  case "$real/" in
    "$projects"/*) jail_die "$2 $1 is inside DEV_PROJECTS ($real), where the jail can write." "$3" ;;
  esac
}

# jail_profile_check FILE: refuse a profile the jail could write.
jail_profile_check() {
  jail_outside_projects "$1" "the profile" \
    "Keep profiles in ~/.config/dev-infra/projects, or point JAIL_PROFILES_DIR outside $DEV_PROJECTS."
}

# jail_profile_load: read the current project's profile, if it has one, into
# JAIL_PROFILE_<key>. JAIL_PROFILE is its path and JAIL_PROFILE_SET the keys
# it sets, both empty without a profile.
jail_profile_load() {
  local file k
  for k in $JAIL_PROFILE_KEYS; do unset "JAIL_PROFILE_$k"; done
  JAIL_PROFILE="" JAIL_PROFILE_SET=""
  file="$(jail_profile_path)"
  [ -e "$file" ] || return 0
  jail_profile_check "$file"
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    jail_die "the profile $file is not a file you can read."
  fi
  jail_conf_read "$file" JAIL_PROFILE_ "$JAIL_PROFILE_KEYS"
  JAIL_PROFILE_SET="$JAIL_CONF_SET"
  JAIL_PROFILE="$file"
}

# jail_pick VAR KEY DEFAULT: VAR as set in the environment, else KEY from the
# profile, else DEFAULT. JAIL_FROM says which, for error messages.
jail_pick() {
  local key="JAIL_PROFILE_$2"
  if [ -n "${!1:-}" ]; then
    JAIL_FROM="$1"
  elif [ -n "${!key:-}" ]; then
    JAIL_FROM="$2 in $JAIL_PROFILE"
    printf -v "$1" '%s' "${!key}"
  else
    JAIL_FROM="the default $1"
    printf -v "$1" '%s' "$3"
  fi
}

# jail_settings: the limits, network and path lists of this launch, from the
# environment, else the project's profile, else the defaults. Checked here,
# so a bad value stops the launch with a clear message instead of reaching
# podman. Run by the launchers right after jail_guard, in the project.
jail_settings() {
  jail_profile_load
  jail_pick JAIL_MEMORY memory "$JAIL_DEFAULT_MEMORY"
  [[ $JAIL_MEMORY =~ ^[1-9][0-9]*[bkmgBKMG]?$ ]] ||
    jail_die "$JAIL_FROM: '$JAIL_MEMORY' is not a memory size; write it like 8g or 512m."
  jail_pick JAIL_PIDS pids "$JAIL_DEFAULT_PIDS"
  [[ $JAIL_PIDS =~ ^[1-9][0-9]*$ ]] ||
    jail_die "$JAIL_FROM: '$JAIL_PIDS' is not a process limit; write a whole number such as 2048." \
      "There is no unlimited: -1 and 0 are refused."
  jail_pick JAIL_NETWORK network ""
  # shellcheck disable=SC2034  # used by launch_claude.sh
  JAIL_FROM_NETWORK="$JAIL_FROM"
  case "$JAIL_NETWORK" in
    ''|pasta|slirp4netns) ;;
    *) jail_die "$JAIL_FROM: '$JAIL_NETWORK' is not pasta or slirp4netns." \
         "Other podman networks are refused: 'host', for one, gives the jail your host's network and its local services." ;;
  esac
  [ -n "${JAIL_RO_PATHS:-}" ] ||
    JAIL_RO_PATHS="$JAIL_DEFAULT_RO_PATHS${JAIL_PROFILE_ro_paths:+ $JAIL_PROFILE_ro_paths}"
  [ -n "${JAIL_WATCH_PATHS+set}" ] ||
    JAIL_WATCH_PATHS="$JAIL_DEFAULT_WATCH_PATHS${JAIL_PROFILE_watch_paths:+ $JAIL_PROFILE_watch_paths}"
  jail_pick JAIL_ALLOWLIST allowlist ""
  # Another agent's jail always goes through a proxy of its own, with the
  # hosts in its allowlist file plus the project's.
  if [ "$JAIL_AGENT" = claude ]; then
    jail_allowlist_build "$JAIL_EGRESS_DIR/allowlist"
  else
    jail_allowlist_build "$JAIL_AGENT_ALLOWLIST" always
  fi
  jail_pick JAIL_MCP_SERVERS mcp ""
  jail_mcp_list_check
  JAIL_MCP_FROM="$JAIL_FROM"
  jail_pick JAIL_VARIANT image full
  jail_variant_pick
  jail_agent_env
  jail_pick JAIL_SNAPSHOT snapshot off
  case "$JAIL_SNAPSHOT" in
    on|1) JAIL_SNAPSHOT=on ;;
    off|0) JAIL_SNAPSHOT=off ;;
    *) jail_die "$JAIL_FROM: '$JAIL_SNAPSHOT' is not on or off." ;;
  esac
  jail_postgres_settings
  JAIL_FLAGS+=(--pids-limit "$JAIL_PIDS" --memory "$JAIL_MEMORY" --memory-swap "$JAIL_MEMORY")
  if [ -n "$JAIL_PROFILE" ]; then
    local set="${JAIL_PROFILE_SET// /, }"
    printf 'Profile: %s (%s)\n' "$JAIL_PROFILE" "${set:-nothing set}" >&2
  fi
}

# --- Image variants ---
# The jail image comes in four variants, built from one Containerfile by
# 'make build-claude': full (Go and Node, the default), go, node and php.
# 'image' in a project's profile (or JAIL_VARIANT) picks one. full is
# JAIL_IMAGE itself; the others add the variant to its name:
# localhost/claude-jail:latest -> localhost/claude-jail-php:latest. They
# share the volumes: each tool keeps its cache in its own folder of ~/.cache.
JAIL_VARIANTS="full go node php"

# jail_variant_image BASE VARIANT: the image of VARIANT when full is BASE.
jail_variant_image() {
  local name="$1" tag=""
  if [ "$2" = full ]; then printf '%s\n' "$name"; return 0; fi
  # A tag is a ':' in the last part of the name (not a registry's port).
  case "${name##*/}" in *:*) tag=":${name##*:}" name="${name%:*}" ;; esac
  printf '%s-%s%s\n' "$name" "$2" "$tag"
}

# jail_variant_pick: JAIL_VARIANT checked, JAIL_IMAGE pointed at its image,
# which has to be built. Then a note when the project has a file whose tool
# this image lacks: composer.json without PHP, go.mod without Go, or
# package.json in the go image. Run by jail_settings, in the project, after
# jail_pick has set JAIL_VARIANT.
# shellcheck disable=SC2153
jail_variant_pick() {
  if [ "$JAIL_AGENT" != claude ]; then
    [ "$JAIL_VARIANT" = full ] ||
      printf "NOTE: 'image = %s' is for Claude's jail; %s has an image of its own.\n" "$JAIL_VARIANT" "$JAIL_AGENT" >&2
    podman image exists "$JAIL_IMAGE" 2>/dev/null ||
      jail_die "the image of $JAIL_AGENT, $JAIL_IMAGE, is not built." \
        "Build it with 'make build-agent AGENT=$JAIL_AGENT'."
    printf 'Agent: %s (%s)\n' "$JAIL_AGENT" "$JAIL_IMAGE" >&2
    return 0
  fi
  case " $JAIL_VARIANTS " in
    *" $JAIL_VARIANT "*) ;;
    *) jail_die "$JAIL_FROM: '$JAIL_VARIANT' is not an image variant: full, go, node or php." ;;
  esac
  JAIL_IMAGE="$(jail_variant_image "$JAIL_IMAGE" "$JAIL_VARIANT")"
  podman image exists "$JAIL_IMAGE" 2>/dev/null ||
    jail_die "the jail image $JAIL_IMAGE is not built." \
      "Build it with 'make build-claude VARIANT=$JAIL_VARIANT' (or all of them with 'make build-claude')."
  [ "$JAIL_VARIANT" = full ] || printf 'Image: %s (%s)\n' "$JAIL_VARIANT" "$JAIL_IMAGE" >&2
  case "$JAIL_VARIANT" in
    full|go|node) [ ! -f composer.json ] || jail_variant_note composer.json "PHP and Composer" php ;;
  esac
  case "$JAIL_VARIANT" in
    node|php) [ ! -f go.mod ] || jail_variant_note go.mod Go "go (or full)" ;;
    go) [ ! -f package.json ] || jail_variant_note package.json Node "full (or node)" ;;
  esac
  return 0
}

# jail_agent_env: the agent's own API key, if it needs one: the env file
# $JAIL_AGENT_ENV_DIR/<agent>.env ('make agent-env AGENT=<agent>'), passed
# to its jail with --env-file. Unlike the secrets of a dev container (see
# "Secrets"), this one is meant for the jail: the agent cannot work without
# it, as Claude cannot without its login. It has to be private and outside
# the projects. Claude's jail never gets one: its key, if you use one, stays
# with 'make claude-auth', and a claude.env written by hand is left out.
jail_agent_env() {
  local file="$JAIL_AGENT_ENV_DIR/$JAIL_AGENT.env"
  [ -e "$file" ] || return 0
  if [ "$JAIL_AGENT" = claude ]; then
    printf "NOTE: %s is not passed to Claude's jail; a key for Claude belongs in 'make claude-auth'.\n" "$file" >&2
    return 0
  fi
  jail_outside_projects "$file" "the key file" \
    "Keep it in ~/.config/dev-infra/agents, or point JAIL_AGENT_ENV_DIR outside DEV_PROJECTS."
  jail_private_file "$file" ||
    jail_die "$file is not private: others can read it, or it is not yours." "Make it private with 'chmod 600 $file'."
  JAIL_FLAGS+=(--env-file "$file")
}

# jail_variant_note FILE TOOL VARIANT: the project has FILE, this image has
# no TOOL, and 'image = VARIANT' would give it.
jail_variant_note() {
  printf "NOTE: this project has %s, and the '%s' image has no %s.\n" "$1" "$JAIL_VARIANT" "$2" >&2
  printf "      'image = %s' in its profile (make profile) picks one that has.\n" "$3" >&2
}

# --- Per-project allowlist (claude-jailed) ---
# 'allowlist' in a project's profile (or JAIL_ALLOWLIST) lets that project's
# jailed Claude reach more hosts than the strict allowlist, without opening
# them to every other project the way 'make egress-dev' does. Its value is a
# space-separated list of:
#   gitlab.example.com  that host and its subdomains. At least two labels: a
#                       bare 'com' would open a whole top-level domain.
#   @dev                the development allowlist (allowlist-dev: Go
#                       modules, GitHub, npm), for this project only.
# The strict allowlist (Anthropic) is always included. Domains only, never a
# regex: the profile cannot hold backslashes, and a domain cannot be written
# so that it matches more than it says.
#
# tinyproxy reads a single filter file, so every distinct allowlist gets its
# own proxy, $JAIL_PROXY-<first 12 hex of the filter's SHA-256>; projects with
# the same allowlist share it. claude-jailed creates it when it is missing,
# from the image 'make egress' built and with the main proxy's hardening; the
# filter goes in with 'podman cp' before it starts (on macOS the podman
# machine cannot see ~/.config). It starts it again when it is stopped, and
# leaves it running for the next launch.
#
# Each of these proxies has an internal network of its own,
# $JAIL_NET_INTERNAL-<the same 12 hex>, and the jails of that allowlist run on
# it instead of $JAIL_NET_INTERNAL. Containers on one network reach each other
# by address, so on a shared network a jail could connect to the proxy of
# another project and leave through that project's allowlist. Here a jail
# reaches its own proxy and no other. The dependency cache joins the network
# on the first launch there.
#
# 'make egress-prune' removes the proxies no running jail uses, with their
# networks, and so does 'make egress', so they come back from the new image.
JAIL_EGRESS_DIR="$JAIL_INFRA/claude-jail/egress-hardening"

# How every egress proxy runs, the main one (setup-egress.sh) and the
# per-project ones. Its log is the record of every connection ('make
# egress-log'): capped where podman writes it to a file (journald rotates on
# its own and ignores the option).
# The comma belongs to the --userns value.
# shellcheck disable=SC2054
JAIL_PROXY_RUN_FLAGS=(
  --log-opt max-size=10m
  --userns keep-id:uid=1000,gid=1000
  --security-opt no-new-privileges
  --cap-drop ALL
  --pids-limit 256
  --memory 256m
  --memory-swap 256m
)

# jail_filter_lines FILE: the patterns of an allowlist file, without comments.
jail_filter_lines() { grep -vE '^[[:space:]]*(#|$)' "$1" || true; }

# jail_ip_on NET CONTAINER: CONTAINER's address on NET; empty when it is not
# on NET (or does not exist).
jail_ip_on() {
  podman container inspect -f "{{with index .NetworkSettings.Networks \"$1\"}}{{.IPAddress}}{{end}}" \
    "$2" 2>/dev/null || true
}

# jail_allowlist_build BASE [always]: JAIL_ALLOWLIST checked and turned into
# a tinyproxy filter, sorted: the patterns of the allowlist file BASE (none
# when BASE is empty) plus the entries. Sets JAIL_ALLOWLIST_FILTER (empty
# without an allowlist, unless 'always': then BASE alone) and
# JAIL_ALLOWLIST_HASH. Stops on an entry that is not a
# domain or @dev. Run by jail_settings with the strict allowlist, so both
# launchers refuse a bad one, and by mcp-servers.sh with no BASE.
jail_allowlist_build() {
  local entries entry domain lines="" label='[a-z0-9]([a-z0-9-]*[a-z0-9])?'
  local pattern="^($label\\.)+$label\$"
  JAIL_ALLOWLIST_FILTER="" JAIL_ALLOWLIST_HASH=""
  # One line: 'read' below would check the first one only, and the rest
  # would reach the filter file as patterns of their own.
  case "$JAIL_ALLOWLIST" in
    *$'\n'*|*$'\r'*)
      jail_die "$JAIL_FROM: the allowlist is one line of domains separated by spaces." ;;
  esac
  [ -n "$JAIL_ALLOWLIST" ] || [ "${2:-}" = always ] || return 0
  [ -z "$1" ] || lines="$(jail_filter_lines "$1")"
  # read -a, not 'for in $JAIL_ALLOWLIST': no glob expansion of a '*'.
  entries=()
  [ -z "$JAIL_ALLOWLIST" ] || read -r -a entries <<<"$JAIL_ALLOWLIST"
  for entry in ${entries[@]+"${entries[@]}"}; do
    case "$entry" in
      @dev)
        lines="$lines
$(jail_filter_lines "$JAIL_EGRESS_DIR/allowlist-dev")" ;;
      @*)
        jail_die "$JAIL_FROM: unknown set '$entry' in the allowlist; the only one is @dev." ;;
      *)
        domain="$(printf '%s' "$entry" | tr '[:upper:]' '[:lower:]')"
        [[ $domain =~ $pattern ]] ||
          jail_die "$JAIL_FROM: '$entry' is not a domain such as gitlab.example.com." \
            "Each domain also allows its subdomains, so one label alone (com) is refused."
        lines="$lines
(^|\\.)$(printf '%s' "$domain" | sed 's/\./\\./g')\$" ;;
    esac
  done
  JAIL_ALLOWLIST_FILTER="$(printf '%s\n' "$lines" | sed '/^$/d' | sort -u)"
  JAIL_ALLOWLIST_HASH="$(printf '%s\n' "$JAIL_ALLOWLIST_FILTER" | jail_sha256 | cut -c1-12)"
}

# jail_internal_network NET LABEL: create NET with LABEL unless it exists:
# no route out and no DNS, like $JAIL_NET_INTERNAL (see setup-egress.sh).
# Another launch may be creating it at the same moment.
jail_internal_network() {
  podman network exists "$1" 2>/dev/null && return 0
  podman network create --internal --disable-dns --label "$2" "$1" >/dev/null ||
    podman network exists "$1" 2>/dev/null ||
    jail_die "could not create the network $1 (see the podman error above)."
}

# jail_proxy_create NAME NET LABEL: create the proxy NAME, with LABEL, from the
# image 'make egress' built and JAIL_ALLOWLIST_FILTER as its filter, on the
# egress network and on NET (which must exist), and start it. Returns 1 when
# 'podman create' fails, leaving nothing behind; stops on a later failure,
# after removing NAME.
jail_proxy_create() {
  local name="$1" net="$2" label="$3" filter status=0
  filter="$(mktemp "${TMPDIR:-/tmp}/claude-allowlist.XXXXXX")" ||
    jail_die "could not write a temporary file for the proxy's filter."
  {
    printf '# Made from the allowlist: %s\n' "$JAIL_ALLOWLIST"
    printf '%s\n' "$JAIL_ALLOWLIST_FILTER"
  } > "$filter"
  # podman cp keeps the mode, and tinyproxy runs as UID 1000, not root.
  chmod 644 "$filter"
  # Egress network first, so its resolv.conf points at that network's DNS
  # (as in setup-egress.sh); the filter goes in before tinyproxy starts.
  if podman create --name "$name" "${JAIL_PROXY_RUN_FLAGS[@]}" --label "$label" \
       --network "$JAIL_NET_EGRESS" "$JAIL_PROXY_IMAGE" >/dev/null; then
    if ! podman cp "$filter" "$name:/etc/tinyproxy/allowlist" ||
       ! podman start "$name" >/dev/null ||
       ! podman network connect "$net" "$name"; then
      rm -f -- "$filter"
      podman rm -f "$name" >/dev/null 2>&1 || true
      jail_die "could not set up the proxy $name (see the podman error above)."
    fi
  else
    status=1
  fi
  rm -f -- "$filter"
  return "$status"
}

# jail_project_proxy: make sure the proxy of this launch's allowlist exists
# and runs, on its own internal network, and point JAIL_PROXY at it and
# JAIL_PROXY_NET at that network. claude-jailed calls it when
# JAIL_ALLOWLIST_FILTER is set.
jail_project_proxy() {
  local name="$JAIL_PROXY-$JAIL_ALLOWLIST_HASH" net="$JAIL_NET_INTERNAL-$JAIL_ALLOWLIST_HASH"
  if ! podman container exists "$name" 2>/dev/null; then
    if ! podman image exists "$JAIL_PROXY_IMAGE" 2>/dev/null ||
       ! podman network exists "$JAIL_NET_EGRESS" 2>/dev/null; then
      jail_die "this project's allowlist needs the proxy image and the networks of 'make egress'." \
        "Run 'make egress' once, then launch again."
    fi
    echo ">> Starting $name, the proxy of this project's allowlist (first launch with it)." >&2
    jail_internal_network "$net" "dev-infra.proxy-group=$JAIL_PROXY"
    # When create fails but the proxy exists, another launch made it a moment ago.
    jail_proxy_create "$name" "$net" "dev-infra.proxy-group=$JAIL_PROXY" ||
      podman container exists "$name" 2>/dev/null ||
      jail_die "could not create the proxy $name (see the podman error above)."
  fi
  # Created but never started: another launch is copying the filter in.
  # Starting it here could run tinyproxy before the copy, with the filter
  # baked into the image (maybe the development one), so wait for that launch
  # instead, and never start one that stays in that state. A stopped one
  # (after a reboot) has its filter already: it is started again.
  # JAIL_PROXY_WAIT_TRIES (half seconds, default 20) is for the tests.
  local tries="${JAIL_PROXY_WAIT_TRIES:-20}" state
  while :; do
    state="$(podman container inspect -f '{{.State.Status}}' "$name" 2>/dev/null)"
    if [ "$state" != created ] || [ "$tries" -le 0 ]; then break; fi
    tries=$((tries - 1))
    sleep 0.5
  done
  case "$state" in
    running) ;;
    created)
      jail_die "the proxy $name was created but never started (a launch stopped halfway?)." \
        "Remove it with 'make egress-prune', then launch again." ;;
    *)
      podman start "$name" >/dev/null ||
        jail_die "could not start the proxy $name." "Remove it with 'make egress-prune', then launch again." ;;
  esac
  # Running, but the launch that started it connects it to its network a
  # moment later: wait for that too.
  while [ -z "$(jail_ip_on "$net" "$name")" ]; do
    [ "$tries" -gt 0 ] ||
      jail_die "the proxy $name runs but is not on its network, $net (a launch stopped halfway?)." \
        "Remove it with 'make egress-prune', then launch again."
    tries=$((tries - 1))
    sleep 0.5
  done
  # shellcheck disable=SC2034  # used by launch_claude_jailed.sh
  JAIL_PROXY="$name" JAIL_PROXY_NET="$net"
  printf 'Proxy: %s, for this allowlist: %s (make egress-log JAIL_PROXY=%s)\n' \
    "$name" "${JAIL_PROXY_FOR:-${JAIL_ALLOWLIST:-$JAIL_AGENT\'s own}}" "$name" >&2
}

# jail_prune_proxies: remove the per-project proxies that no running jail
# uses (each jailed Claude carries a dev-infra.proxy label with its proxy),
# then the networks whose proxy is gone.
jail_prune_proxies() {
  local name net kept=0 removed=0
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if [ -n "$(podman ps -q --filter "label=dev-infra.proxy=$name" 2>/dev/null)" ]; then
      echo "   kept $name: a jailed Claude is using it"
      kept=$((kept + 1))
    elif podman rm -f "$name" >/dev/null; then
      echo "   removed $name"
      removed=$((removed + 1))
    fi
  done < <(podman ps -a --filter "label=dev-infra.proxy-group=$JAIL_PROXY" --format '{{.Names}}' 2>/dev/null)
  # $JAIL_NET_INTERNAL-<hash> belongs to $JAIL_PROXY-<hash>. The dependency
  # cache and the API key proxy may be on it (claude-jailed connects them):
  # they leave the network first, since 'network rm -f' would remove them
  # with it.
  while IFS= read -r net; do
    [ -n "$net" ] || continue
    podman container exists "$JAIL_PROXY-${net##*-}" 2>/dev/null && continue
    podman network disconnect -f "$net" "$JAIL_CACHE" >/dev/null 2>&1 || true
    podman network disconnect -f "$net" "$JAIL_AUTH" >/dev/null 2>&1 || true
    podman network rm "$net" >/dev/null 2>&1 ||
      echo "   kept the network $net: a container is still on it ('podman network inspect $net')"
  done < <(podman network ls --filter "label=dev-infra.proxy-group=$JAIL_PROXY" --format '{{.Name}}' 2>/dev/null)
  echo ">> Per-project proxies: $removed removed, $kept still in use."
}

# --- The API key proxy (claude-jailed) ---
# 'make claude-auth' (setup-auth.sh) starts $JAIL_AUTH: nginx holding an
# Anthropic API key, which it adds to Claude's requests on their way to
# api.anthropic.com, and only to POST /v1/messages and count_tokens
# (auth-nginx.conf; the reasons in docs/claude-token-isolation.md). While
# it exists, every jailed Claude uses it:
#   - Claude gets ANTHROPIC_BASE_URL=http://$JAIL_AUTH:8080 and a
#     placeholder token, never the key, and runs with non-essential traffic
#     off, so that address is the only place it calls.
#   - Its proxy no longer lets Anthropic through: the jail's allowlist is the
#     project's alone (nothing, without one). With Anthropic on it, code in
#     the jail could still reach api.anthropic.com with a key of its own and
#     upload your files to that account. It is a per-allowlist proxy, named
#     apart from the others ('auth' goes into its hash), so no other agent's
#     jail shares its network; claude-auth joins that network on the first
#     launch there.
#   - It refuses to start while Claude's home volume holds a login, which
#     the jail could read.
# A claude-auth that exists but is stopped stops the launch. 'make
# claude-auth-down' goes back to Claude's own login. claude-jail does not use
# it: that jail has a route to everything, and no key at all while
# claude-auth exists.

# jail_auth_on: true when this launch uses $JAIL_AUTH: it is Claude's, and
# $JAIL_AUTH exists. Stops when it exists but is not running.
jail_auth_on() {
  [ "$JAIL_AGENT" = claude ] || return 1
  podman container exists "$JAIL_AUTH" 2>/dev/null || return 1
  [ "$(podman container inspect -f '{{.State.Running}}' "$JAIL_AUTH" 2>/dev/null)" = true ] ||
    jail_die "the API key proxy '$JAIL_AUTH' is not running (stopped after a reboot?)." \
      "Start it with 'podman start $JAIL_AUTH' (or 'make claude-auth')," \
      "or remove it with 'make claude-auth-down' to use Claude's own login again."
}

# jail_auth_login: whether Claude's home volume holds a login
# (.credentials.json, where Claude keeps it on Linux): 0 yes, 1 no (or no
# volume yet), 2 it could not be looked for (JAIL_AUTH_LOOK_STATUS says
# podman's exit status). Looked for from a throwaway container, as in
# jail_check_volumes.
jail_auth_login() {
  local status=0
  podman volume inspect "${JAIL_VOLUMES[0]}" >/dev/null 2>&1 || return 1
  podman run --rm --userns keep-id:uid=1000,gid=1000 --cap-drop ALL \
    --security-opt no-new-privileges --network none --entrypoint test \
    -v "${JAIL_VOLUMES[0]}:/check:ro" "$JAIL_IMAGE" ! -e /check/.credentials.json >/dev/null 2>&1 || status=$?
  case "$status" in
    0) return 1 ;;
    1) return 0 ;;
    *) JAIL_AUTH_LOOK_STATUS="$status"; return 2 ;;
  esac
}

# jail_auth_login_check: stop when Claude's home volume holds a login.
jail_auth_login_check() {
  local status=0
  jail_auth_login || status=$?
  case "$status" in
    0) jail_die "the volume ${JAIL_VOLUMES[0]} holds a Claude login, and $JAIL_AUTH holds your API key." \
         "The jail could read that login. Log out first with: claude-jail auth logout" \
         "(or remove $JAIL_AUTH with 'make claude-auth-down' to use the login instead)." ;;
    2) jail_die "could not look for a Claude login in the volume ${JAIL_VOLUMES[0]} (podman exit status $JAIL_AUTH_LOOK_STATUS)." ;;
  esac
}

# jail_auth_allowlist: the allowlist of a jail that uses $JAIL_AUTH: the
# project's entries without the strict allowlist, through a proxy of its own
# even when that leaves nothing.
jail_auth_allowlist() {
  jail_allowlist_build "" always
  JAIL_ALLOWLIST_HASH="$(printf 'auth\n%s\n' "$JAIL_ALLOWLIST_FILTER" | jail_sha256 | cut -c1-12)"
  JAIL_PROXY_FOR="${JAIL_ALLOWLIST:-none}; Anthropic only through $JAIL_AUTH"
}

# jail_auth_flags: JAIL_AUTH_FLAGS, what the jail needs to use $JAIL_AUTH
# (its address on JAIL_PROXY_NET, where it is connected on the first launch,
# and Claude's settings), and JAIL_AUTH_SETTINGS, a --settings= argument for
# claude. Run once the jail's proxy network is known.
jail_auth_flags() {
  local ip
  ip="$(jail_ip_on "$JAIL_PROXY_NET" "$JAIL_AUTH")"
  if [ -z "$ip" ]; then
    # (It fails when another launch connected it a moment ago: read again.)
    podman network connect "$JAIL_PROXY_NET" "$JAIL_AUTH" >/dev/null 2>&1 || true
    ip="$(jail_ip_on "$JAIL_PROXY_NET" "$JAIL_AUTH")"
  fi
  [ -n "$ip" ] || jail_die "could not put $JAIL_AUTH on the network $JAIL_PROXY_NET." \
    "Try 'podman network connect $JAIL_PROXY_NET $JAIL_AUTH' to see why."
  # shellcheck disable=SC2034  # used by launch_claude_jailed.sh
  JAIL_AUTH_FLAGS=(
    --add-host "$JAIL_AUTH:$ip"
    -e ANTHROPIC_BASE_URL="http://$JAIL_AUTH:8080"
    # Claude does not start without a credential; claude-auth drops this one.
    -e ANTHROPIC_AUTH_TOKEN=held-by-claude-auth
    # Telemetry, feature flags and the like go to api.anthropic.com, which
    # the jail's proxy no longer lets through.
    -e CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
  )
  # WebFetch asks api.anthropic.com about each host itself, not through the
  # base URL: without this it could fetch nothing.
  # shellcheck disable=SC2034  # used by launch_claude_jailed.sh
  JAIL_AUTH_SETTINGS='--settings={"skipWebFetchPreflight":true}'
  printf 'API key: held by %s (make claude-auth); the jail has a placeholder.\n' "$JAIL_AUTH" >&2
}

# --- MCP servers (claude-jailed) ---
# An MCP server runs in a container of its own, defined in mcp/<name>/ (a
# Containerfile and an mcp.conf) and started with 'make mcp-up NAME=<name>'
# (mcp-servers.sh). 'mcp' in a project's profile (or JAIL_MCP_SERVERS) lists
# the ones that project's claude-jailed gets: the jail joins each server's
# network, and Claude gets the servers with --mcp-config, over HTTP. The
# server never sees a project (nothing is mounted) and runs as an unprivileged
# user that is not you, read-only, without capabilities.
#
# Two networks per server, both internal and without DNS:
#   $JAIL_NET_INTERNAL-mcp-<name>      the server and the jails of the
#                                      projects that list it
#   $JAIL_NET_INTERNAL-mcp-<name>-out  the server and its own proxy,
#                                      $JAIL_PROXY-mcp-<name>, which lets
#                                      through the allowlist of its mcp.conf
#                                      (no allowlist: no proxy, no way out)
# So a project that does not list a server cannot reach it, and a jail never
# shares a network with a server's proxy: listing a server gives Claude its
# tools, not the hosts the server can reach.
JAIL_MCP_DIR="${JAIL_MCP_DIR:-$JAIL_INFRA/mcp}"
JAIL_MCP_PREFIX="${JAIL_MCP_PREFIX:-claude-mcp}"
# Lowercase letters, digits and '-', up to 32: it goes into container,
# network and image names, and into Claude's tool names (mcp__<name>__...).
JAIL_MCP_NAME_RE='^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$'
JAIL_MCP_NAME_RULE="lowercase letters, digits and '-', not ending in -out"

# jail_mcp_name NAME: NAME can name a server. Not one ending in '-out':
# server x's outbound network is <net>-mcp-x-out, and a server named x-out
# would have that as its own network, where the jails that list it would sit
# next to x's proxy.
jail_mcp_name() {
  [[ $1 =~ $JAIL_MCP_NAME_RE ]] && [[ $1 != *-out ]]
}

# jail_mcp_list_check: JAIL_MCP_SERVERS checked, each one a server name, and
# without repeats. Run by jail_settings, so both launchers refuse a bad one.
jail_mcp_list_check() {
  local names n list=""
  read -r -a names <<<"$JAIL_MCP_SERVERS"
  [ "${#names[@]}" -gt 0 ] || { JAIL_MCP_SERVERS=""; return 0; }
  for n in "${names[@]}"; do
    jail_mcp_name "$n" ||
      jail_die "$JAIL_FROM: '$n' is not an MCP server name." \
        "Names are those of the folders in $JAIL_MCP_DIR: $JAIL_MCP_NAME_RULE."
    case " $list " in *" $n "*) continue ;; esac
    list="${list:+$list }$n"
  done
  JAIL_MCP_SERVERS="$list"
}

# jail_mcp_flags: what claude-jailed adds for the servers in JAIL_MCP_SERVERS:
# JAIL_MCP_FLAGS (each server's network and address), JAIL_MCP_HOSTS (",name"
# for NO_PROXY: they are reached directly) and JAIL_MCP_CONFIG (the
# --mcp-config=<json> argument for claude, empty without servers). A server
# that is not running stops the launch: the project asked for it.
jail_mcp_flags() {
  local n server net ip url json=""
  JAIL_MCP_FLAGS=() JAIL_MCP_HOSTS="" JAIL_MCP_CONFIG=""
  [ -n "$JAIL_MCP_SERVERS" ] || return 0
  if [ "$JAIL_AGENT" != claude ]; then
    printf 'NOTE: MCP servers (%s) are for Claude; %s does not get them.\n' "$JAIL_MCP_SERVERS" "$JAIL_AGENT" >&2
    return 0
  fi
  for n in $JAIL_MCP_SERVERS; do
    server="$JAIL_MCP_PREFIX-$n" net="$JAIL_NET_INTERNAL-mcp-$n"
    [ "$(podman container inspect -f '{{.State.Running}}' "$server" 2>/dev/null)" = true ] ||
      jail_die "the MCP server '$n' is not running ($JAIL_MCP_FROM)." \
        "Start it with 'make mcp-up NAME=$n' (after a reboot too), then launch again."
    ip="$(jail_ip_on "$net" "$server")"
    [ -n "$ip" ] || jail_die "the MCP server $server is not on $net." \
      "Recreate it with 'make mcp-up NAME=$n'."
    # Written by mcp-servers.sh; checked again, since it goes into JSON.
    url="$(podman container inspect -f '{{index .Config.Labels "dev-infra.mcp.url"}}' "$server" 2>/dev/null || true)"
    [[ $url =~ ^http://$server:[0-9]{1,5}/[A-Za-z0-9._~/-]*$ ]] ||
      jail_die "the MCP server $server has no usable URL label (got '$url')." \
        "Recreate it with 'make mcp-up NAME=$n'."
    JAIL_MCP_FLAGS+=(--network "$net" --add-host "$server:$ip")
    JAIL_MCP_HOSTS="$JAIL_MCP_HOSTS,$server"
    json="$json${json:+,}\"$n\":{\"type\":\"http\",\"url\":\"$url\"}"
    printf 'MCP server: %s, %s\n' "$n" "$url" >&2
  done
  # '=': with a space, claude's variadic --mcp-config would also take the
  # next argument (a prompt, say) as a config. The quotes are JSON, for claude.
  # shellcheck disable=SC2034,SC2089  # used by launch_claude_jailed.sh
  JAIL_MCP_CONFIG="--mcp-config={\"mcpServers\":{$json}}"
}

# --- Secrets (dev containers and MCP servers, never the jail) ---
# Tokens and keys that a project's dev container or an MCP server needs live
# on the host, outside every project, in env files ('NAME=value' lines):
#   $JAIL_SECRETS_DIR/projects/<project>.env  the dev container of a project
#                                             (<project> as for its profile)
#   $JAIL_SECRETS_DIR/mcp/<name>.env          an MCP server (mcp-servers.sh)
#   $JAIL_SECRETS_DIR/claude-auth.env         the API key proxy, which holds
#                                             your Anthropic API key
#                                             (setup-auth.sh)
# 'make secrets PROJECT=<path>' or 'make secrets MCP=<name>' (secrets.sh)
# writes one, mode 600 in a folder only you can open. podman reads it on this
# machine when the container starts (--env-file; on macOS the podman client
# reads it, and the podman machine never sees the folder) and passes the
# values as environment variables. The Claude jail never gets them: neither
# launcher passes an env file (tests/static/policy.sh checks it), and the
# folder is never mounted. It may not be inside $DEV_PROJECTS.
JAIL_SECRETS_DIR="${JAIL_SECRETS_DIR:-$HOME/.config/dev-infra/secrets}"

# jail_private_file FILE: FILE is yours, and its mode gives nobody else any
# access (no group or other bits). 'ls -ln' because stat takes other flags
# on GNU and BSD.
jail_private_file() {
  local perms owner
  # shellcheck disable=SC2012
  read -r perms _ owner _ < <(ls -ln -- "$1" 2>/dev/null) || return 1
  [ "$owner" = "$(id -u)" ] && [ "${perms:4:6}" = "------" ]
}

# --- What runs when the launcher exits ---
# The launchers need more than one thing done at exit (the report of changed
# files, the removal of the session's services), and a second 'trap ... EXIT'
# would replace the first. jail_at_exit FN adds FN, once, to what runs at
# exit, in the order added; INT and TERM exit through it too, so Ctrl-C while
# the launcher is still getting ready leaves nothing behind. Each FN runs
# even when an earlier one fails, and none changes the exit status.
JAIL_EXIT_HOOKS=()
jail_at_exit() {
  local h
  for h in ${JAIL_EXIT_HOOKS[@]+"${JAIL_EXIT_HOOKS[@]}"}; do
    [ "$h" != "$1" ] || return 0
  done
  JAIL_EXIT_HOOKS+=("$1")
  trap jail_exit_run EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
}
jail_exit_run() {
  local status=$? h
  for h in ${JAIL_EXIT_HOOKS[@]+"${JAIL_EXIT_HOOKS[@]}"}; do "$h" || true; done
  return "$status"
}

# --- Services of a session: PostgreSQL ---
# 'postgres' in a project's profile (or JAIL_POSTGRES) gives each launch in
# that project a PostgreSQL of its own, so Claude can run the integration
# tests and start the app without reaching your development database:
#
#   postgres        the image tag, such as 18.6, or 18.6@sha256:<digest>
#                   (pinned: say which; a tag alone can move). off: none.
#   postgres_db     the database the server creates            (default app)
#   postgres_user   its owner, who connects                    (default: db)
#   postgres_alias  the host name the jail reaches it by       (postgres)
#   postgres_env    variables the jail gets, separated by spaces: NAME for
#                   a URL of postgres_db, NAME=<database> for another
#                   database, created empty on the same server
#                   (default DATABASE_URL)
#   postgres_init   a folder of the project mounted read-only on
#                   /docker-entrypoint-initdb.d (the image runs its .sql and
#                   .sh files once, when the database is created)
#   postgres_memory memory limit; the data is in memory too  (default 2g)
#
# The launcher starts it before the jail, and removes it and its networks
# when the jail exits, Ctrl-C included; one left behind by a launcher that
# died (kill -9, a reboot) is removed by the next claude-jail, or the next
# launch that has services.
# The server:
#   - runs on a network of its own for this launch, internal (no route out)
#     and without DNS; the jail joins it and finds the server through
#     /etc/hosts. Nothing else is on it, so no other jail or project can
#     reach it, and it publishes no port on the host;
#   - keeps its data in a tmpfs: each launch starts from an empty database
#     (plus postgres_init), and nothing is left on disk;
#   - runs as the image's postgres user, without capabilities, with
#     no-new-privileges and limits;
#   - gets a random password for this launch only. It reaches the jail as
#     postgres://<user>:<password>@<alias>:5432/<db>?sslmode=disable in the
#     variables of postgres_env, passed by name (-e NAME), so it is never on
#     a command line, in a file or in this launcher's output. podman inspect
#     shows it, as it does any container's environment: it is yours anyway,
#     and gone with the container.
# Both launchers join the server's network next to their own: claude-jail
# the internal network of its open proxy (see "The open proxy"),
# claude-jailed the one of its allowlist proxy. The server never shares a
# network with either proxy, so it has no way out at all.
# A project whose .env file sets one of these variables would replace it
# with its own value when its Makefile or app loads that file: the launcher
# says so. The fix belongs in the project: let a variable that is already
# set win over its .env.
JAIL_POSTGRES_REPO="${JAIL_POSTGRES_REPO:-docker.io/library/postgres}"
JAIL_POSTGRES_DEFAULT_MEMORY=2g
JAIL_POSTGRES_PIDS=512
JAIL_POSTGRES_WAIT="${JAIL_POSTGRES_WAIT:-90}"
JAIL_NET_SESSION_PREFIX="${JAIL_NET_SESSION_PREFIX:-jail-session}"
JAIL_POSTGRES_TAG_RE='^[0-9]+(\.[0-9]+)?(-[a-z0-9]+)*(@sha256:[0-9a-f]{64})?$'
JAIL_POSTGRES_NAME_RE='^[a-z_][a-z0-9_]{0,62}$'
JAIL_POSTGRES_ALIAS_RE='^[a-z]([a-z0-9-]{0,61}[a-z0-9])?$'
JAIL_ENV_NAME_RE='^[A-Z_][A-Z0-9_]{0,63}$'

# jail_postgres_settings: the postgres keys checked, from the environment
# (JAIL_POSTGRES only) or the profile. Sets JAIL_POSTGRES (empty: no server),
# JAIL_POSTGRES_IMAGE, _DB, _USER, _ALIAS, _INIT, _MEMORY, and
# JAIL_POSTGRES_VARS / JAIL_POSTGRES_DBS (the variable names, and the
# database each one points at). Run by jail_settings, in the project, so a bad
# value stops both launchers before anything starts.
jail_postgres_settings() {
  local item name db list=() seen=" " real here
  jail_pick JAIL_POSTGRES postgres ""
  case "$JAIL_POSTGRES" in
    ''|off|0)
      JAIL_POSTGRES=""
      case " $JAIL_PROFILE_SET " in
        *" postgres_"*) printf 'NOTE: %s sets postgres_* keys, but no PostgreSQL is started without postgres = <tag>.\n' "$JAIL_PROFILE" >&2 ;;
      esac
      return 0 ;;
  esac
  [[ $JAIL_POSTGRES =~ $JAIL_POSTGRES_TAG_RE ]] ||
    jail_die "$JAIL_FROM: '$JAIL_POSTGRES' is not a postgres image tag such as 18.6 or 18.6@sha256:<digest>, or off."
  JAIL_POSTGRES_IMAGE="$JAIL_POSTGRES_REPO:$JAIL_POSTGRES"
  case "$JAIL_POSTGRES" in
    *@sha256:*) ;;
    *) printf 'NOTE: postgres = %s is not pinned by digest; %s:%s can change under you.\n' \
         "$JAIL_POSTGRES" "$JAIL_POSTGRES_REPO" "$JAIL_POSTGRES" >&2 ;;
  esac

  JAIL_POSTGRES_DB="${JAIL_PROFILE_postgres_db:-app}"
  JAIL_POSTGRES_USER="${JAIL_PROFILE_postgres_user:-$JAIL_POSTGRES_DB}"
  JAIL_POSTGRES_ALIAS="${JAIL_PROFILE_postgres_alias:-postgres}"
  [[ $JAIL_POSTGRES_DB =~ $JAIL_POSTGRES_NAME_RE ]] ||
    jail_die "postgres_db in $JAIL_PROFILE: '$JAIL_POSTGRES_DB' is not a database name (lowercase letters, digits and _)."
  [[ $JAIL_POSTGRES_USER =~ $JAIL_POSTGRES_NAME_RE ]] ||
    jail_die "postgres_user in $JAIL_PROFILE: '$JAIL_POSTGRES_USER' is not a user name (lowercase letters, digits and _)."
  [ "$JAIL_POSTGRES_USER" != postgres ] ||
    jail_die "postgres_user in $JAIL_PROFILE: not postgres; it is the image's own superuser." \
      "Use the name your project connects with."
  [[ $JAIL_POSTGRES_ALIAS =~ $JAIL_POSTGRES_ALIAS_RE ]] ||
    jail_die "postgres_alias in $JAIL_PROFILE: '$JAIL_POSTGRES_ALIAS' is not a host name such as postgres or db."

  JAIL_POSTGRES_MEMORY="${JAIL_PROFILE_postgres_memory:-$JAIL_POSTGRES_DEFAULT_MEMORY}"
  [[ $JAIL_POSTGRES_MEMORY =~ ^[1-9][0-9]*[mgMG]$ ]] ||
    jail_die "postgres_memory in $JAIL_PROFILE: '$JAIL_POSTGRES_MEMORY' is not a size such as 2g or 512m."

  JAIL_POSTGRES_VARS=() JAIL_POSTGRES_DBS=()
  read -r -a list <<<"${JAIL_PROFILE_postgres_env:-DATABASE_URL}"
  [ "${#list[@]}" -gt 0 ] || list=(DATABASE_URL)
  for item in "${list[@]}"; do
    name="${item%%=*}" db="$JAIL_POSTGRES_DB"
    [ "$name" = "$item" ] || db="${item#*=}"
    [[ $name =~ $JAIL_ENV_NAME_RE ]] ||
      jail_die "postgres_env in $JAIL_PROFILE: '$name' is not a variable name (capital letters, digits and _)."
    case "$name" in
      PATH|HOME|USER|SHELL|TMPDIR|TERM|LANG|LD_*|JAIL_*|CLAUDE*|ANTHROPIC*|*PROXY*|*proxy*|GO*|NODE*|NPM*|COREPACK*)
        jail_die "postgres_env in $JAIL_PROFILE: '$name' is a variable the jail or its tools use; pick another name." ;;
    esac
    [[ $db =~ $JAIL_POSTGRES_NAME_RE ]] ||
      jail_die "postgres_env in $JAIL_PROFILE: '$db' in '$item' is not a database name (lowercase letters, digits and _)."
    case "$seen" in *" $name "*) jail_die "postgres_env in $JAIL_PROFILE: '$name' is there twice." ;; esac
    seen="$seen$name "
    JAIL_POSTGRES_VARS+=("$name") JAIL_POSTGRES_DBS+=("$db")
  done

  JAIL_POSTGRES_INIT=""
  if [ -n "${JAIL_PROFILE_postgres_init:-}" ]; then
    item="$JAIL_PROFILE_postgres_init"
    here="$(pwd -P)"
    case "/$item/" in
      //*|*/../*|*/./*) jail_die "postgres_init in $JAIL_PROFILE: '$item' has to be a folder of the project, as a relative path without . or .." ;;
    esac
    [ -d "$item" ] || jail_die "postgres_init in $JAIL_PROFILE: there is no folder '$item' in $here."
    real="$(readlink -f "$item")"
    case "$real/" in
      "$here"/*) ;;
      *) jail_die "postgres_init in $JAIL_PROFILE: '$item' leads out of the project ($real)." ;;
    esac
    JAIL_POSTGRES_INIT="$real"
  fi
  printf 'PostgreSQL: %s, database %s as %s, reached as %s (%s)\n' "$JAIL_POSTGRES" "$JAIL_POSTGRES_DB" \
    "$JAIL_POSTGRES_USER" "$JAIL_POSTGRES_ALIAS" "${JAIL_POSTGRES_VARS[*]}" >&2
}

# jail_services_prune: remove the services and session networks of launchers
# that are gone (their PID, in the dev-infra.session-pid label, no longer
# runs). Only the ones this user's podman sees, and only with that label.
jail_services_prune() {
  local name pid
  [ -z "${JAIL_PRUNED:-}" ] || return 0
  JAIL_PRUNED=1
  while read -r name pid; do
    if [ -z "$name" ] || ! [[ $pid =~ ^[0-9]+$ ]]; then continue; fi
    kill -0 "$pid" 2>/dev/null && continue
    podman rm -f "$name" >/dev/null 2>&1 || true
  done < <(podman ps -a --filter label=dev-infra.session-pid \
             --format '{{.Names}} {{index .Labels "dev-infra.session-pid"}}' 2>/dev/null || true)
  while read -r name pid; do
    if [ -z "$name" ] || ! [[ $pid =~ ^[0-9]+$ ]]; then continue; fi
    kill -0 "$pid" 2>/dev/null && continue
    podman network disconnect -f "$name" "$JAIL_OPEN_PROXY" >/dev/null 2>&1 || true
    podman network rm "$name" >/dev/null 2>&1 || true
  done < <(podman network ls --filter label=dev-infra.session-pid \
             --format '{{.Name}} {{index .Labels "dev-infra.session-pid"}}' 2>/dev/null || true)
}

# jail_session_network NAME [internal]: create the session network NAME,
# labelled for jail_services_prune and for removal at exit. internal: no
# route out. Never with DNS: names go in /etc/hosts.
jail_session_network() {
  local flags=(--disable-dns --label "dev-infra.session=$JAIL_SESSION" --label "dev-infra.session-pid=$$")
  [ "${2:-}" != internal ] || flags+=(--internal)
  JAIL_SESSION_NETS+=("$1")
  podman network create "${flags[@]}" "$1" >/dev/null ||
    jail_die "could not create the network $1 (see the podman error above)."
}

# jail_services_start: start the session's services (today, PostgreSQL) when
# the profile asks for them, and set JAIL_SERVICE_FLAGS (the network and
# address for the jail, and the variables by name, exported here with their
# values). Nothing, and no podman call, without services. Run by the
# launchers right before 'podman run', after the snapshot.
JAIL_SERVICE_FLAGS=() JAIL_SESSION_NETS=() JAIL_SESSION_CONTAINERS=() JAIL_SESSION_CONNECTED=()
jail_services_start() {
  local net c password ip i n db exists envfile var waited=0 run=()
  JAIL_SERVICE_FLAGS=()
  [ -n "$JAIL_POSTGRES" ] || return 0
  JAIL_SESSION="${JAIL_SESSION:-$(jail_name)}"
  jail_services_prune
  jail_at_exit jail_services_stop

  net="$JAIL_NET_SESSION_PREFIX-$JAIL_SESSION-svc"
  c="$JAIL_SESSION-postgres"

  jail_session_network "$net" internal

  password="$(od -An -tx1 -N24 /dev/urandom | tr -d ' \n')"
  [[ $password =~ ^[0-9a-f]{48}$ ]] || jail_die "could not read a random password from /dev/urandom."

  # The comma belongs to the tmpfs options.
  # shellcheck disable=SC2054
  run=(
    run -d --name "$c"
    --label "dev-infra.session=$JAIL_SESSION" --label "dev-infra.session-pid=$$"
    --label dev-infra.service=postgres
    --network "$net"
    --user postgres
    --cap-drop ALL
    --security-opt no-new-privileges
    --memory "$JAIL_POSTGRES_MEMORY" --memory-swap "$JAIL_POSTGRES_MEMORY"
    --pids-limit "$JAIL_POSTGRES_PIDS"
    --tmpfs "/var/lib/postgresql:rw,size=$JAIL_POSTGRES_MEMORY,mode=1777"
    -e POSTGRES_PASSWORD
    -e "POSTGRES_USER=$JAIL_POSTGRES_USER"
    -e "POSTGRES_DB=$JAIL_POSTGRES_DB"
  )
  [ -z "$JAIL_POSTGRES_INIT" ] || run+=(-v "$JAIL_POSTGRES_INIT:/docker-entrypoint-initdb.d:ro,z")
  JAIL_SESSION_CONTAINERS+=("$c")
  POSTGRES_PASSWORD="$password" podman "${run[@]}" "$JAIL_POSTGRES_IMAGE" >/dev/null ||
    jail_die "could not start PostgreSQL ($JAIL_POSTGRES_IMAGE), see the podman error above."

  # Ready when it answers on TCP: during initdb and postgres_init the image
  # runs a server on its socket only, so this waits for both.
  printf 'PostgreSQL: starting %s...\n' "$c" >&2
  until podman exec "$c" pg_isready -q -h 127.0.0.1 -U "$JAIL_POSTGRES_USER" -d "$JAIL_POSTGRES_DB" >/dev/null 2>&1; do
    if [ "$(podman container inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" != true ]; then
      podman logs --tail 30 "$c" >&2 2>&1 || true
      jail_die "PostgreSQL stopped while starting (its last lines are above)." \
        "A failing postgres_init script stops it too."
    fi
    waited=$((waited + 1))
    if [ "$waited" -ge "$JAIL_POSTGRES_WAIT" ]; then
      podman logs --tail 30 "$c" >&2 2>&1 || true
      jail_die "PostgreSQL did not answer within ${JAIL_POSTGRES_WAIT}s (its last lines are above)."
    fi
    sleep 1
  done

  # The other databases of postgres_env, unless postgres_init made them.
  # Over the socket, where the image trusts local connections.
  for i in "${!JAIL_POSTGRES_DBS[@]}"; do
    db="${JAIL_POSTGRES_DBS[$i]}"
    [ "$db" != "$JAIL_POSTGRES_DB" ] || continue
    exists="$(podman exec "$c" psql -h /var/run/postgresql -U "$JAIL_POSTGRES_USER" -d "$JAIL_POSTGRES_DB" \
      -tAc "SELECT 1 FROM pg_database WHERE datname = '$db'" 2>/dev/null)" ||
      jail_die "could not ask PostgreSQL for its databases."
    [ "$exists" = 1 ] && continue
    podman exec "$c" psql -h /var/run/postgresql -U "$JAIL_POSTGRES_USER" -d "$JAIL_POSTGRES_DB" \
      -v ON_ERROR_STOP=1 -qc "CREATE DATABASE \"$db\" OWNER \"$JAIL_POSTGRES_USER\"" >/dev/null ||
      jail_die "could not create the database $db."
  done

  ip="$(jail_ip_on "$net" "$c")"
  [ -n "$ip" ] || jail_die "PostgreSQL ($c) has no address on $net."
  JAIL_SERVICE_FLAGS=(--network "$net" --add-host "$JAIL_POSTGRES_ALIAS:$ip")
  for i in "${!JAIL_POSTGRES_VARS[@]}"; do
    n="${JAIL_POSTGRES_VARS[$i]}" db="${JAIL_POSTGRES_DBS[$i]}"
    export "$n=postgres://$JAIL_POSTGRES_USER:$password@$JAIL_POSTGRES_ALIAS:5432/$db?sslmode=disable"
    JAIL_SERVICE_FLAGS+=(-e "$n")
  done
  printf 'PostgreSQL: ready, %s for this launch only (%s); removed when the jail exits.\n' \
    "$JAIL_POSTGRES_ALIAS:5432" "${JAIL_POSTGRES_VARS[*]}" >&2

  # A .env of the project that sets the same variables would replace them.
  while IFS= read -r envfile; do
    for var in "${JAIL_POSTGRES_VARS[@]}"; do
      if grep -qE "^[[:space:]]*(export[[:space:]]+)?${var}[[:space:]]*=" "$envfile" 2>/dev/null; then
        printf 'NOTE: %s sets %s: if the project loads that file over the environment,\n' "${envfile#./}" "$var" >&2
        printf "      Claude's commands get your value instead of this launch's database.\n" >&2
      fi
    done
  done < <(find . -maxdepth 3 \( -name node_modules -o -name vendor -o -name .git \) -prune -o \
             -type f -name '.env*' ! -name '*.example' ! -name '*.sample' ! -name '*.dist' -print 2>/dev/null)
  return 0
}

# --- The open proxy (claude-jail) ---
# claude-jail has no route of its own, to the internet or to your LAN: like
# claude-jailed, it runs on an internal network, made for this launch alone
# ($JAIL_NET_SESSION_PREFIX-<jail>-net, no DNS), whose only other member is
# the open proxy, $JAIL_OPEN_PROXY ('make open-proxy', setup-open-proxy.sh).
# The proxy is Squid (squid.conf): any public host on ports 80 and 443, and
# never a private, local or reserved address (your LAN and router, this host
# and host.containers.internal, podman's networks, CGNAT and Tailscale,
# link-local, multicast, the IPv6 equivalents), checked on the address it
# connects to after its own DNS lookup, so a public name that resolves to
# 192.168.1.1 is refused too. There are no exceptions for the LAN.
#
# One network per launch, not one shared by every claude-jail: on a shared
# network one jail could reach the dev server or the database of another.
# The proxy is connected to it here and disconnected at exit; the proxy's
# own outbound network ($JAIL_NET_OPEN_EGRESS) has no other container, so
# no other container can use it to get out (the allowlist proxies of
# claude-jailed and the MCP servers' proxies are on $JAIL_NET_EGRESS).
#
# What this costs: only HTTP and HTTPS through a proxy get out. Go, git over
# https, npm, pnpm, yarn, pip, curl and Claude itself read HTTPS_PROXY.
# Node's own fetch and http, and so corepack fetching a project's pnpm or
# yarn, read it only with NODE_USE_ENV_PROXY=1 (the jail's Node 24 knows it),
# which the jail gets too: without it they try to connect straight out and
# fail on DNS. 'git' over ssh, a database on the internet or a tool that
# ignores the proxy do not work (they never had credentials in the jail
# anyway).

# jail_open_proxy: start the open proxy if it is stopped, give this launch
# its network with the proxy on it, and set JAIL_OPEN_FLAGS for the jail
# (network, address of the proxy, proxy variables). Stops when there is no
# proxy: claude-jail has no other way out. Run by launch_claude.sh right
# before 'podman run', after jail_services_start (whose host names go into
# NO_PROXY).
jail_open_proxy() {
  local net ip url no_proxy="localhost,127.0.0.1"
  JAIL_OPEN_FLAGS=()
  podman container exists "$JAIL_OPEN_PROXY" 2>/dev/null ||
    jail_die "there is no open proxy ($JAIL_OPEN_PROXY): claude-jail goes out only through it." \
      "Create it once with 'make open-proxy'."
  if [ "$(podman container inspect -f '{{.State.Running}}' "$JAIL_OPEN_PROXY" 2>/dev/null)" != true ]; then
    podman start "$JAIL_OPEN_PROXY" >/dev/null ||
      jail_die "could not start the open proxy $JAIL_OPEN_PROXY (see the podman error above)." \
        "Recreate it with 'make open-proxy'."
  fi
  JAIL_SESSION="${JAIL_SESSION:-$(jail_name)}"
  jail_services_prune
  jail_at_exit jail_services_stop
  net="$JAIL_NET_SESSION_PREFIX-$JAIL_SESSION-net"
  jail_session_network "$net" internal
  podman network connect "$net" "$JAIL_OPEN_PROXY" >/dev/null ||
    jail_die "could not connect the open proxy to $net (see the podman error above)."
  JAIL_SESSION_CONNECTED+=("$net")
  ip="$(jail_ip_on "$net" "$JAIL_OPEN_PROXY")"
  [ -n "$ip" ] || jail_die "the open proxy $JAIL_OPEN_PROXY has no address on $net."
  [ -z "${JAIL_POSTGRES:-}" ] || no_proxy="$no_proxy,$JAIL_POSTGRES_ALIAS"
  url="http://$JAIL_OPEN_PROXY:3128"
  # shellcheck disable=SC2034  # used by launch_claude.sh
  JAIL_OPEN_FLAGS=(
    --network "$net"
    --add-host "$JAIL_OPEN_PROXY:$ip"
    -e HTTPS_PROXY="$url" -e HTTP_PROXY="$url"
    -e https_proxy="$url" -e http_proxy="$url"
    -e NO_PROXY="$no_proxy" -e no_proxy="$no_proxy"
    -e NODE_USE_ENV_PROXY=1
    # The session network has no DNS, so podman would copy the host's
    # resolv.conf in, and with it the LAN's DNS servers (often the router's
    # address). None of them is reachable; this keeps them out of the jail,
    # and a lookup fails at once. The proxy does its own lookups.
    --dns 127.0.0.1
  )
}

# jail_services_stop: at exit, remove the session's containers, then its
# networks. Says so when one could not go; the next launch with services
# tries again.
jail_services_stop() {
  local c n left=""
  for c in ${JAIL_SESSION_CONTAINERS[@]+"${JAIL_SESSION_CONTAINERS[@]}"}; do
    podman rm -f "$c" >/dev/null 2>&1 || ! podman container exists "$c" 2>/dev/null || left="$left $c"
  done
  for n in ${JAIL_SESSION_CONNECTED[@]+"${JAIL_SESSION_CONNECTED[@]}"}; do
    podman network disconnect -f "$n" "$JAIL_OPEN_PROXY" >/dev/null 2>&1 || true
  done
  for n in ${JAIL_SESSION_NETS[@]+"${JAIL_SESSION_NETS[@]}"}; do
    podman network rm "$n" >/dev/null 2>&1 || ! podman network exists "$n" 2>/dev/null || left="$left $n"
  done
  [ -z "$left" ] || printf 'WARNING: could not remove%s; the next launch will.\n' "$left" >&2
  return 0
}

# Each launcher runs jail_guard, jail_settings, jail_check_volumes and
# jail_project_flags, then jail_watch_start and jail_services_start, then
# passes "${JAIL_FLAGS[@]}", "${JAIL_SERVICE_FLAGS[@]}" and
# "${JAIL_PROJECT_FLAGS[@]}" to podman run, followed by the image and the
# launcher's own arguments (handed to claude).

# =============================================================================
# OPTIONAL — read-only rootfs (maximum isolation).
# DISABLED by default so as not to break the write guarantee.
# To enable it, add to JAIL_FLAGS:
#
#   --read-only
#   --tmpfs /run:rw,size=64m
#   --tmpfs /home/claudeuser/.config:rw,size=256m
#
# Already writable: project, .claude, go, .cache, ~/tmp, /tmp.
# If a tool fails to write somewhere, add its path as --tmpfs or -v.
# =============================================================================
