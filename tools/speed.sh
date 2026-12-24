#!/bin/sh
# The speed test (tools/speed.zig) on a real Postgres and Valkey: loads the schema and the
# filled database (tools/speed_seed.sql), gives Valkey the app's user and a session for
# each character the load signs in as, writes a config for the built server in the work
# folder, and runs `zig build speed`.
#
# Usage: sh tools/speed.sh <work folder> <seconds> [run | long]
#   run (the default): every page flat out and at half rate, then 4,000 held connections,
#     each run <seconds> long, checked against $BASELINE (tools/speed_baseline.zon unless
#     set; `none` prints a new one instead).
#   long: the pages' mix at half rate for <seconds>; restart Postgres and Valkey meanwhile.
#
# psql connects as the PG* variables say, as a superuser, to an empty database named
# coalition; $PSQL replaces the plain `psql`. Valkey listens on 127.0.0.1:6379 and
# $VALKEY_CLI (plain `valkey-cli` unless set) reaches it as its default user. Postgres's
# port as the server sees it, on 127.0.0.1, is $POSTGRES_PORT (5432 unless set). The work
# folder must not exist yet. Run from the repository.
set -eu

work=$1
seconds=$2
mode=${3:-run}
psql=${PSQL:-psql}
valkey=${VALKEY_CLI:-valkey-cli}
port=${POSTGRES_PORT:-5432}
baseline=${BASELINE:-tools/speed_baseline.zon}
# Made up for the test, never used anywhere else: letters and digits, as the app requires.
postgres_password=madeUpSpeedPostgresPassword0123456789
owner_password=madeUpSpeedOwnerPassword0123456789abcd
valkey_password=madeUpSpeedValkeyPassword0123456789ab

case $mode in run | long) ;; *)
    echo "speed.sh: the mode is run or long, not $mode" >&2
    exit 2
    ;;
esac

umask 077
mkdir "$work"
work=$(cd "$work" && pwd)

# The roles, as deploy/postgres/app-role.sh makes them, with the database the owner's.
# shellcheck disable=SC2086 # $PSQL is a command line, split into its words.
$psql -X -q -v ON_ERROR_STOP=1 > /dev/null <<SQL
CREATE ROLE coalition_owner LOGIN PASSWORD '$owner_password';
CREATE ROLE coalition_app LOGIN PASSWORD '$postgres_password';
ALTER DATABASE coalition OWNER TO coalition_owner;
SQL

# Valkey: the app's user, as deploy/valkey/start.sh makes it, and the sessions.
# shellcheck disable=SC2086
$valkey ACL SETUSER coalition on ">$valkey_password" resetchannels -@all \
    +hello +auth +ping +get +set +del '~login:*' '~session:*' > /dev/null
zig build speed --release=safe -- sessions > "$work/sessions.resp"
# shellcheck disable=SC2086
$valkey --pipe < "$work/sessions.resp" > "$work/sessions.log"

# The CA bundle is a made-up authority, which no real host's certificate comes from: the
# server's own requests (names, static data) end at the TLS handshake, so the test never
# asks EVE's servers for made-up IDs.
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 \
    -subj "/CN=Speed test authority" -keyout "$work/ca-key.pem" -out "$work/ca-bundle.pem" 2> /dev/null

# The config: the example's, with the socket, the secrets and the CA bundle in the work
# folder, the proxy user this one, room for the held run's connections, and person 1's
# first character as the admin.
printf '%s\n' "madeUpEveClientSecret0123456789" > "$work/eve-client-secret"
printf '%s\n' "$valkey_password" > "$work/valkey-password"
printf '%s\n' "$postgres_password" > "$work/postgres-password"
printf '%s\n' "$owner_password" > "$work/owner-password"
printf '\001madeUpTokenKey0123456789abcdefgh' > "$work/token-key"
sed -e "s|\"/run/coalition-connection/app.sock\"|\"$work/app.sock\"|" \
    -e "s|\.connections_max = 1024,|.connections_max = 4096,|" \
    -e "s|\.proxy_user = 101,|.proxy_user = $(id -u),|" \
    -e "s|\"/run/secrets/eve-client-secret\"|\"$work/eve-client-secret\"|" \
    -e "s|\"/run/secrets/valkey-password\"|\"$work/valkey-password\"|" \
    -e "s|\"/etc/coalition-connection/app/ca-bundle.pem\"|\"$work/ca-bundle.pem\"|" \
    -e "s|\.postgres_port = 5432,|.postgres_port = $port,|" \
    -e "s|\"/run/secrets/postgres-app-password\"|\"$work/postgres-password\"|" \
    -e "s|\"/run/secrets/token-key\"|\"$work/token-key\"|" \
    -e "s|\.first_admins = \"\",|.first_admins = \"90000001\",|" \
    docs/config.example.zon > "$work/config.zon"

# The schema, by the server's own migrate command as the owner (which also grants the app
# its rights), then a first start, then the rows.
zig build --release=safe
zig-out/bin/coalition-connection migrate "$work/config.zon" "$work/owner-password"
# A first start on the empty schema, as a fresh install's, writes the token key's check
# value, which every later start checks the seeded token rows against.
zig-out/bin/coalition-connection "$work/config.zon" > "$work/first-start.out" 2> "$work/first-start.log" &
first=$!
tries=0
until grep -q '^coalition-connection ' "$work/first-start.out" || [ "$tries" -ge 300 ]; do
    sleep 0.1
    tries=$((tries + 1))
done
kill -TERM "$first"
wait "$first"
grep -q '^coalition-connection ' "$work/first-start.out"
# shellcheck disable=SC2086
$psql -X -q -v ON_ERROR_STOP=1 < tools/speed_seed.sql > /dev/null
# shellcheck disable=SC2086
$psql -X -q -v ON_ERROR_STOP=1 -c ANALYZE > /dev/null

if [ "$mode" = run ]; then
    zig build speed --release=safe -- run "$work/config.zon" "$work/app.sock" "$seconds" "$baseline" "$work"
else
    zig build speed --release=safe -- long "$work/config.zon" "$work/app.sock" "$seconds" "$work"
fi
