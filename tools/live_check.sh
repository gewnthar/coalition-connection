#!/bin/sh
# The live check: the server as `zig build --release=safe` makes it, unchanged, on a real
# Postgres and Valkey, against a stand-in for EVE's SSO, ESI and static data and for
# Discord (tools/live_check.zig). nginx ends TLS for the four names with a certificate
# from a made-up authority, which the server's config names as its CA bundle, and passes
# plain HTTP on to the stand-in; /etc/hosts points the names at 127.0.0.1. The check then
# signs in through /login like a browser and walks its steps (tools/live_check.zig says
# which, and how to add one).
#
# Usage: sh tools/live_check.sh <work folder>
#
# psql connects as the PG* variables say, as a superuser, to an empty database named
# coalition; $PSQL replaces the plain `psql`. Valkey listens on 127.0.0.1:6379 and
# $VALKEY_CLI (plain `valkey-cli` unless set) reaches it as its default user. $NGINX is
# the command that runs nginx in the foreground with the arguments given after it (plain
# `nginx` unless set); it must see the work folder at the same path. $POSTGRES_LOG is a
# command that prints Postgres's log (nothing is checked when it is unset). /etc/hosts
# must already point login.eveonline.com, esi.evetech.net, sde.evetech.net and
# discord.com at 127.0.0.1, and port 443 of 127.0.0.1 must be free. The work folder must
# not exist yet. Run from the repository.
set -eu

work=$1
psql=${PSQL:-psql}
valkey=${VALKEY_CLI:-valkey-cli}
nginx=${NGINX:-nginx}
# Made up for the check, never used anywhere else: letters and digits, as the app requires.
postgres_password=madeUpLivePostgresPassword0123456789
owner_password=madeUpLiveOwnerPassword0123456789abcd
valkey_password=madeUpLiveValkeyPassword0123456789ab
client_id=0123456789abcdef0123456789abcdef
stand_in_port=18443

for name in login.eveonline.com esi.evetech.net sde.evetech.net discord.com; do
    if ! grep -Eq "^127\.0\.0\.1([[:space:]]+[^[:space:]]+)*[[:space:]]+$name([[:space:]]|\$)" /etc/hosts; then
        echo "live_check.sh: /etc/hosts must point $name at 127.0.0.1" >&2
        exit 2
    fi
done

umask 077
mkdir "$work"
work=$(cd "$work" && pwd)
# nginx's workers, in a container or not, read the certificate and write their temporary
# files here.
chmod 0755 "$work"

# shellcheck disable=SC2086 # $PSQL is a command line, split into its words.
$psql -X -q -v ON_ERROR_STOP=1 > /dev/null <<SQL
CREATE ROLE coalition_owner LOGIN PASSWORD '$owner_password';
CREATE ROLE coalition_app LOGIN PASSWORD '$postgres_password';
ALTER DATABASE coalition OWNER TO coalition_owner;
SQL
# shellcheck disable=SC2086
$valkey ACL SETUSER coalition on ">$valkey_password" resetchannels -@all \
    +hello +auth +ping +get +set +del '~login:*' '~session:*' > /dev/null

# The made-up authority, and one certificate for the four names.
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 \
    -subj "/CN=Live check authority" -keyout "$work/ca-key.pem" -out "$work/ca-bundle.pem" 2> /dev/null
openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj "/CN=login.eveonline.com" \
    -keyout "$work/host-key.pem" -out "$work/host.csr" 2> /dev/null
printf '%s\n' "subjectAltName=DNS:login.eveonline.com,DNS:esi.evetech.net,DNS:sde.evetech.net,DNS:discord.com" \
    > "$work/host.ext"
openssl x509 -req -in "$work/host.csr" -CA "$work/ca-bundle.pem" -CAkey "$work/ca-key.pem" \
    -CAcreateserial -days 2 -extfile "$work/host.ext" -out "$work/host.pem" 2> /dev/null
chmod 0644 "$work/host.pem" "$work/host-key.pem"

# EVE's signing key, made up: the stand-in serves its public half as the key set, and the
# access tokens are signed with it here, one a character, good for an hour.
openssl genrsa -out "$work/sso-key.pem" 2048 2> /dev/null
openssl rsa -in "$work/sso-key.pem" -noout -modulus | sed 's/^Modulus=//' > "$work/sso-modulus.hex"
b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
scopes='"publicData","esi-skills.read_skills.v1","esi-skills.read_skillqueue.v1","esi-location.read_location.v1","esi-location.read_ship_type.v1","esi-wallet.read_character_wallet.v1","esi-location.read_online.v1","esi-assets.read_assets.v1","esi-characters.read_blueprints.v1","esi-universe.read_structures.v1","esi-planets.manage_planets.v1","esi-contracts.read_character_contracts.v1","esi-contracts.read_corporation_contracts.v1","esi-corporations.read_projects.v1","esi-industry.read_character_jobs.v1","esi-structures.read_character.v1","esi-activities.read_character.v1","esi-fleets.read_fleet.v1"'
now=$(date +%s)
mkdir "$work/tokens"
# The characters, as tools/live_check.zig names them: ID and name.
for character in "2112000001 Live Pilot One" "2112000002 Live Pilot Two" "2112000000 Live Pilot Alt"; do
    id=${character%% *}
    name=${character#* }
    header=$(printf '%s' '{"alg":"RS256","kid":"live-check","typ":"JWT"}' | b64url)
    body=$(printf '{"scp":[%s],"jti":"live-%s","kid":"live-check","sub":"CHARACTER:EVE:%s","azp":"%s","tenant":"tranquility","tier":"live","region":"world","aud":["%s","EVE Online"],"name":"%s","owner":"owner-%s","exp":%d,"iat":%d,"iss":"https://login.eveonline.com"}' \
        "$scopes" "$id" "$id" "$client_id" "$client_id" "$name" "$id" $((now + 3600)) "$now" | b64url)
    signature=$(printf '%s.%s' "$header" "$body" | openssl dgst -sha256 -sign "$work/sso-key.pem" | b64url)
    printf '%s.%s.%s' "$header" "$body" "$signature" > "$work/tokens/$id"
done

sed -e "s|@WORK@|$work|g" -e "s|@PORT@|$stand_in_port|g" tools/live_check_nginx.conf > "$work/nginx.conf"

printf '%s\n' "madeUpEveClientSecret0123456789" > "$work/eve-client-secret"
printf '%s\n' "$valkey_password" > "$work/valkey-password"
printf '%s\n' "$postgres_password" > "$work/postgres-password"
printf '%s\n' "$owner_password" > "$work/owner-password"
printf '\001madeUpTokenKey0123456789abcdefgh' > "$work/token-key"
sed -e "s|\"/run/coalition-connection/app.sock\"|\"$work/app.sock\"|" \
    -e "s|\.proxy_user = 101,|.proxy_user = $(id -u),|" \
    -e "s|\"/run/secrets/eve-client-secret\"|\"$work/eve-client-secret\"|" \
    -e "s|\"/run/secrets/valkey-password\"|\"$work/valkey-password\"|" \
    -e "s|\"/etc/coalition-connection/app/ca-bundle.pem\"|\"$work/ca-bundle.pem\"|" \
    -e "s|\"/run/secrets/postgres-app-password\"|\"$work/postgres-password\"|" \
    -e "s|\"/run/secrets/token-key\"|\"$work/token-key\"|" \
    docs/config.example.zon > "$work/config.zon"

zig build --release=safe
zig build live-check --release=safe
zig-out/bin/coalition-connection migrate "$work/config.zon" "$work/owner-password"

pids=""
# shellcheck disable=SC2329 # Called by the EXIT trap.
stop() {
    for pid in $pids; do kill -TERM "$pid" 2> /dev/null || true; done
}
trap stop EXIT

zig-out/bin/live-check stand-in "$work" "$stand_in_port" > "$work/stand-in.log" 2>&1 &
pids="$pids $!"
# shellcheck disable=SC2086 # $NGINX is a command line, split into its words.
$nginx -c "$work/nginx.conf" -e "$work/nginx-error.log" > "$work/nginx.out" 2>&1 &
pids="$pids $!"
zig-out/bin/coalition-connection "$work/config.zon" > "$work/server.out" 2> "$work/server.log" &
server=$!

status=0
# shellcheck disable=SC2086
zig-out/bin/live-check check "$work" "$stand_in_port" "$server" $psql || status=$?

# The server is still alive, and stops with exit 0.
if ! kill -0 "$server" 2> /dev/null; then
    echo "live_check.sh: the server stopped during the check" >&2
    status=1
fi
kill -TERM "$server" 2> /dev/null || true
server_status=0
wait "$server" || server_status=$?
if [ "$server_status" -ne 0 ]; then
    echo "live_check.sh: the server exited with $server_status" >&2
    status=1
fi
# Its log holds only the warnings the check expects.
if grep -v -E -f tools/live_check_warnings.txt "$work/server.log" | grep -E '^(warning|error)' > "$work/unexpected.log"; then
    echo "live_check.sh: the server logged what the check doesn't expect:" >&2
    cat "$work/unexpected.log" >&2
    status=1
fi
# Postgres logged no error.
if [ -n "${POSTGRES_LOG:-}" ]; then
    # shellcheck disable=SC2086
    $POSTGRES_LOG > "$work/postgres.log" 2>&1 || true
    if grep -E 'ERROR|FATAL|PANIC' "$work/postgres.log" | grep -v 'the database system is' > "$work/postgres-errors.log"; then
        echo "live_check.sh: Postgres logged errors:" >&2
        cat "$work/postgres-errors.log" >&2
        status=1
    fi
fi
if [ "$status" -ne 0 ]; then
    echo "--- server log (last 60 lines) ---" >&2
    tail -n 60 "$work/server.log" >&2
    echo "--- stand-in log (last 40 lines) ---" >&2
    tail -n 40 "$work/stand-in.log" >&2
fi
exit "$status"
