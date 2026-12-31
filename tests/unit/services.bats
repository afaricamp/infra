#!/usr/bin/env bats
# Unit tests for the services of a session ('postgres' in the profile, see
# "Services of a session" in common.sh), through the real launchers and a
# fake podman.

load helpers

setup() {
  setup_projects
  use_stubs
  mkdir -p "$PROJ/.git/hooks" "$JAIL_PROFILES_DIR"
  PROFILE="$JAIL_PROFILES_DIR/svc.conf"
}

launch()        { run bash -c 'cd "$1" && shift && "$@"' _ "${DIR:-$PROJ}" "$REPO/claude-jail/launch_claude.sh" "$@"; }
launch_jailed() { run bash -c 'cd "$1" && shift && "$@"' _ "${DIR:-$PROJ}" "$REPO/claude-jail/egress-hardening/launch_claude_jailed.sh" "$@"; }

# pg_args: the arguments of the 'podman run -d' that started PostgreSQL.
pg_args() { grep -E '^run -d --name [^ ]+-postgres ' "$STUB_LOG"; }
# session_nets: the networks the launch created for its session.
session_nets() { sed -n 's/^network create .* \(jail-session-[^ ]*\)$/\1/p' "$STUB_LOG"; }
# podman_ran_jail: the jail itself was started (not only the server).
podman_ran_jail() { grep -q "^run .*localhost/claude-jail" "$STUB_LOG"; }

refused() {
  [ "$status" -eq 1 ] || { echo "status $status, expected 1" >&2; return 1; }
  contains "$output" "$1"
  not podman_ran
}

@test "services: without postgres in the profile, no server and no service network" {
  printf 'memory = 8g\n' > "$PROFILE"
  launch
  [ "$status" -eq 0 ]
  not grep -q -- '-svc$\|postgres\|^exec ' "$STUB_LOG"
  not grep -q 'PostgreSQL' <<<"$output"
}

@test "services: claude-jail gets PostgreSQL on a network of its own, next to the open proxy's" {
  printf 'postgres = 18.6\npostgres_db = portal\n' > "$PROFILE"
  export STUB_RUN_EFFECT='printf "%s\n" "$DATABASE_URL" > "$STUB_LOG.url"'
  launch
  [ "$status" -eq 0 ]
  local args nets jnet svc
  args="$(run_args)"
  nets="$(session_nets)"
  jnet="$(grep -- '-net$' <<<"$nets")"
  svc="$(grep -- '-svc$' <<<"$nets")"
  [ -n "$jnet" ] && [ -n "$svc" ]
  # Both internal, neither with DNS.
  grep -qxE "network create --disable-dns .* --internal $svc" "$STUB_LOG"
  grep -qxE "network create --disable-dns .* --internal $jnet" "$STUB_LOG"
  # The proxy joins the jail's network only, never the server's.
  grep -qx "network connect $jnet claude-open-proxy" "$STUB_LOG"
  not grep -q "^network connect $svc " "$STUB_LOG"
  [ "$(grep -A1 -x -- --network <<<"$args" | grep -v -- '^--')" = "$jnet
$svc" ]
  has_pair "$args" --add-host postgres:10.89.3.2
  has_pair "$args" -e DATABASE_URL
  has_line "$args" NO_PROXY=localhost,127.0.0.1,postgres
  # Passed by name: the URL is in the jail's environment, never on a line.
  grep -qE '^postgres://portal:[0-9a-f]{48}@postgres:5432/portal\?sslmode=disable$' "$STUB_LOG.url"
  not grep -qF "$(cat "$STUB_LOG.url")" "$STUB_LOG"
  not grep -q 'postgres://' <<<"$output"
  contains "$output" "PostgreSQL: 18.6, database portal as portal, reached as postgres (DATABASE_URL)"
  contains "$output" "is not pinned by digest"
}

@test "services: the server is locked down: own network only, no port, no capabilities, data in memory" {
  printf 'postgres = 18.6@sha256:%064d\npostgres_memory = 1g\n' 0 > "$PROFILE"
  launch
  [ "$status" -eq 0 ]
  local pg; pg="$(pg_args)"
  contains "$pg" "--network jail-session-"
  [ "$(grep -o -- '--network' <<<"$pg" | wc -l)" -eq 1 ]
  contains "$pg" "--user postgres"
  contains "$pg" "--cap-drop ALL"
  contains "$pg" "--security-opt no-new-privileges"
  contains "$pg" "--memory 1g --memory-swap 1g"
  contains "$pg" "--tmpfs /var/lib/postgresql:rw,size=1g,mode=1777"
  contains "$pg" "-e POSTGRES_PASSWORD -e POSTGRES_USER=app -e POSTGRES_DB=app"
  contains "$pg" "docker.io/library/postgres:18.6@sha256:"
  not grep -qE -- ' (-p|--publish|-v) ' <<<"$pg"
  not grep -q 'POSTGRES_PASSWORD=' <<<"$pg"
  not grep -q 'not pinned' <<<"$output"
}

@test "services: removed at exit, container first, then both networks; also when the jail fails" {
  printf 'postgres = 18.6\n' > "$PROFILE"
  export STUB_RUN_EXIT=3
  launch
  [ "$status" -eq 3 ]
  local c
  c="$(pg_args | sed -E 's/^run -d --name ([^ ]+) .*/\1/')"
  grep -qx "rm -f $c" "$STUB_LOG"
  for n in $(session_nets); do grep -qx "network rm $n" "$STUB_LOG"; done
  [ "$(session_nets | wc -l)" -eq 2 ]
  [ "$(grep -n "^network rm .*-svc\$" "$STUB_LOG" | cut -d: -f1)" -gt "$(grep -n "^rm -f $c\$" "$STUB_LOG" | cut -d: -f1)" ]
  # The jail ran before the removal.
  [ "$(grep -n "^rm -f $c\$" "$STUB_LOG" | cut -d: -f1)" -gt "$(grep -n '^run .*localhost/claude-jail' "$STUB_LOG" | cut -d: -f1)" ]
}

@test "services: a network that cannot be removed is reported, not fatal" {
  printf 'postgres = 18.6\n' > "$PROFILE"
  export STUB_NET_RM_FAIL=1
  launch
  [ "$status" -eq 0 ]
  contains "$output" "WARNING: could not remove"
}

@test "services: claude-jailed keeps its proxy network, joins the server's, and reaches it directly" {
  export STUB_PROXY_RUNNING=true
  printf 'postgres = 18.6\npostgres_alias = db\n' > "$PROFILE"
  launch_jailed
  [ "$status" -eq 0 ]
  local args; args="$(run_args)"
  has_pair "$args" --network jail-internal
  grep -A1 -x -- --network <<<"$args" | grep -q -- '-svc$'
  not grep -q -- '-out$' <<<"$(session_nets)"
  has_pair "$args" --add-host db:10.89.3.2
  grep -qE '^NO_PROXY=.*,db$' <<<"$args"
}

@test "services: postgres_env gives more variables, and creates the databases that are missing" {
  printf 'postgres = 18.6\npostgres_db = portal\npostgres_env = DATABASE_URL TEST_DATABASE_URL=portal_test OTHER_URL=other\n' > "$PROFILE"
  export STUB_PG_DBS="other"
  export STUB_RUN_EFFECT='printf "%s\n" "$TEST_DATABASE_URL" > "$STUB_LOG.url"'
  launch
  [ "$status" -eq 0 ]
  has_pair "$(run_args)" -e TEST_DATABASE_URL
  has_pair "$(run_args)" -e OTHER_URL
  grep -q '/portal_test?sslmode=disable$' "$STUB_LOG.url"
  grep -q 'CREATE DATABASE "portal_test" OWNER "portal"' "$STUB_LOG.exec"
  not grep -q 'CREATE DATABASE "other"' "$STUB_LOG.exec"
}

@test "services: postgres_init is mounted read-only from the project" {
  mkdir -p "$PROJ/deploy/postgres/init"
  printf 'postgres = 18.6\npostgres_init = deploy/postgres/init\n' > "$PROFILE"
  launch
  [ "$status" -eq 0 ]
  contains "$(pg_args)" "-v $PROJ/deploy/postgres/init:/docker-entrypoint-initdb.d:ro,z"
}

@test "services: postgres_init outside the project, missing or with .. is refused" {
  mkdir -p "$PROJ/init" "$BATS_TEST_TMPDIR/outside"
  ln -s "$BATS_TEST_TMPDIR/outside" "$PROJ/link"
  for bad in ../outside /etc init/../init missing link; do
    rm -f "$STUB_LOG.run"
    printf 'postgres = 18.6\npostgres_init = %s\n' "$bad" > "$PROFILE"
    launch
    refused "postgres_init"
  done
}

@test "services: bad values stop the launch before anything starts" {
  local line
  while IFS='|' read -r line want; do
    rm -f "$STUB_LOG" "$STUB_LOG.run"
    printf 'postgres = 18.6\n%s\n' "$line" > "$PROFILE"
    [ -n "$line" ] || printf 'postgres = latest\n' > "$PROFILE"
    launch
    refused "$want"
    not grep -q 'network create\|^run -d' "$STUB_LOG"
  done <<'EOF'
|is not a postgres image tag
postgres_db = Portal|is not a database name
postgres_user = postgres|it is the image's own superuser
postgres_alias = db.local|is not a host name
postgres_env = PATH|a variable the jail or its tools use
postgres_env = HTTPS_PROXY|a variable the jail or its tools use
postgres_env = lower_url|is not a variable name
postgres_env = A_URL=bad-db|is not a database name
postgres_env = A_URL A_URL=x|is there twice
postgres_memory = lots|is not a size
EOF
}

@test "services: JAIL_POSTGRES wins over the profile, and off turns it off" {
  printf 'postgres = 18.6\n' > "$PROFILE"
  JAIL_POSTGRES=off launch
  [ "$status" -eq 0 ]
  not grep -q '^run -d' "$STUB_LOG"
  JAIL_POSTGRES=17.2 launch
  [ "$status" -eq 0 ]
  contains "$(pg_args)" "docker.io/library/postgres:17.2"
}

@test "services: postgres_* keys without postgres only get a note" {
  printf 'postgres_db = portal\n' > "$PROFILE"
  launch
  [ "$status" -eq 0 ]
  contains "$output" "no PostgreSQL is started without postgres = <tag>"
  not grep -q '^run -d' "$STUB_LOG"
}

@test "services: a server that stops while starting stops the launch, and is removed" {
  printf 'postgres = 18.6\n' > "$PROFILE"
  export STUB_PG_READY=1 STUB_PG_DIES=1
  launch
  [ "$status" -eq 1 ]
  contains "$output" "PostgreSQL stopped while starting"
  not podman_ran_jail
  grep -qE '^rm -f claude-svc-[0-9]+-postgres$' "$STUB_LOG"
}

@test "services: a server that never answers stops the launch after JAIL_POSTGRES_WAIT" {
  printf 'postgres = 18.6\n' > "$PROFILE"
  export STUB_PG_READY=1 JAIL_POSTGRES_WAIT=1
  launch
  [ "$status" -eq 1 ]
  contains "$output" "did not answer within 1s"
  not podman_ran_jail
}

@test "services: a database that cannot be created stops the launch" {
  printf 'postgres = 18.6\npostgres_env = A_URL=extra\n' > "$PROFILE"
  export STUB_PG_CREATE_FAIL=1
  launch
  [ "$status" -eq 1 ]
  contains "$output" "could not create the database extra"
  not podman_ran_jail
}

@test "services: leftovers of a launcher that is gone are removed, a running one's are kept" {
  printf 'postgres = 18.6\n' > "$PROFILE"
  sleep 60 & local alive=$!
  export STUB_SESSIONS_LEFT="claude-old-999999-postgres 999999
claude-live-$alive-postgres $alive"
  export STUB_SESSION_NETS_LEFT="jail-session-claude-old-999999-svc 999999
jail-session-claude-live-$alive-svc $alive"
  launch
  kill "$alive"
  [ "$status" -eq 0 ]
  grep -qx 'rm -f claude-old-999999-postgres' "$STUB_LOG"
  grep -qx 'network rm jail-session-claude-old-999999-svc' "$STUB_LOG"
  not grep -q "claude-live-$alive-postgres\$" <(grep '^rm -f' "$STUB_LOG")
  not grep -q "jail-session-claude-live-$alive-svc\$" <(grep '^network rm' "$STUB_LOG")
}

@test "services: a .env of the project that sets the same variable gets a note" {
  mkdir -p "$PROJ/backend" "$PROJ/node_modules/x"
  printf 'LOG_LEVEL=debug\nexport DATABASE_URL=postgres://dev\n' > "$PROJ/backend/.env"
  printf 'DATABASE_URL=x\n' > "$PROJ/backend/.env.example"
  printf 'DATABASE_URL=x\n' > "$PROJ/node_modules/x/.env"
  printf 'postgres = 18.6\n' > "$PROFILE"
  launch
  [ "$status" -eq 0 ]
  contains "$output" "NOTE: backend/.env sets DATABASE_URL"
  not grep -q '.env.example sets\|node_modules' <<<"$output"
}

@test "services: the report of changed files still runs at exit next to the removal" {
  printf 'postgres = 18.6\n' > "$PROFILE"
  : > "$PROJ/Makefile"
  export STUB_RUN_EFFECT='echo x >> Makefile'
  launch
  [ "$status" -eq 0 ]
  contains "$output" "Claude changed files that your host runs"
  grep -qE '^rm -f claude-svc-[0-9]+-postgres$' "$STUB_LOG"
}
