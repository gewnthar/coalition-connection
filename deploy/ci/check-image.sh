#!/bin/sh
# CI check for the app's image: starts it as the app's unit runs it (its user, a read-only
# root, no capabilities, no new privileges, no core dumps, the socket directory and the
# config mounted where the unit mounts them), beside the Postgres image postgres.container
# pins, in that container's network namespace as in the pod, with the owner's and the app's
# roles made by deploy/postgres/app-role.sh. It first runs the image's migrate command as
# the migrate unit does, as the owner's role, and checks it exits 0 having migrated the
# schema and granted the app's role, which may then change none of the audit log, nor
# create anything. Then it checks that the server says it is ready, answers a
# request on its local socket with the page, answers /login 503 with no Valkey to keep the
# login in (the SELinux smoke test checks the redirect with Valkey up), and stops in order
# on SIGTERM, exiting 0 with
# only the epoll fallback line on stderr. The request comes from nginx's user and group,
# 101, with the app's group, 10001, added, as nginx's unit runs; a user outside that group
# must be refused by the socket's mode. Run as root, for docker and to drop to those users.
# $1 is the image, $2 a new scratch directory that every user may search, such as one
# from mktemp -d under /tmp.
set -eu
image=$1
work=$2
name=coalition-connection-check
postgres_name=coalition-connection-check-postgres
here=$(dirname "$0")
postgres_image=$(sed -n 's/^Image=//p' "$here/../postgres.container")
schema_version=$(sh "$here/schema-version.sh" "$here/../../src/pg/migrate.zig")
config="$work/config"
run="$work/run"
secrets="$work/secrets"
owner_secrets="$work/owner-secrets"
mkdir -p "$config" "$run" "$secrets" "$owner_secrets"
# The config belongs to root, as the service user's files do inside a rootless container,
# and the socket directory to the app's user, as the unit's volume makes it.
cat > "$config/config.zon" <<'ZON'
.{
    .socket_path = "/run/coalition-connection/app.sock",
    .connections_max = 64,
    .proxy_user = 101,
    .eve_client_id = "0123456789abcdef0123456789abcdef",
    .eve_callback_url = "https://auth.example.org/sso/callback",
    .eve_client_secret_file = "/run/secrets/eve-client-secret",
    .valkey_password_file = "/run/secrets/valkey-password",
    .ca_bundle_file = "/etc/coalition-connection/app/ca-bundle.pem",
    .postgres_port = 5432,
    .postgres_password_file = "/run/secrets/postgres-app-password",
    .token_key_file = "/run/secrets/token-key",
}
ZON
chown 0:0 "$config" "$config/config.zon"
chmod 0755 "$config"
chmod 0644 "$config/config.zon"
chown 10001:10001 "$run"
chmod 0755 "$run"
# Made-up secrets, the app's alone, as the unit's Secret= lines mount them.
openssl rand -hex 32 > "$secrets/eve-client-secret"
openssl rand -hex 32 > "$secrets/valkey-password"
openssl rand -hex 32 > "$secrets/postgres-app-password"
# The owner role's password, the migrate unit's alone, as its Secret= line mounts it.
openssl rand -hex 32 > "$owner_secrets/postgres-owner-password"
chown 10001:10001 "$owner_secrets/postgres-owner-password"
chmod 0400 "$owner_secrets/postgres-owner-password"
# The token key file: key ID 1, then 32 random bytes.
{ printf '\001'; openssl rand 32; } > "$secrets/token-key"
chown 10001:10001 "$secrets/eve-client-secret" "$secrets/valkey-password" "$secrets/postgres-app-password" "$secrets/token-key"
chmod 0400 "$secrets/eve-client-secret" "$secrets/valkey-password" "$secrets/postgres-app-password" "$secrets/token-key"
# Postgres's own: the superuser's password, the app role's, the owner role's, and the
# script that makes the roles, as postgres.container mounts them for the image's user, 999.
postgres_secrets="$work/postgres-secrets"
postgres_init="$work/postgres-init"
mkdir -p "$postgres_secrets" "$postgres_init"
openssl rand -hex 32 > "$postgres_secrets/postgres-password"
cp "$secrets/postgres-app-password" "$postgres_secrets/postgres-app-password"
cp "$owner_secrets/postgres-owner-password" "$postgres_secrets/postgres-owner-password"
cp "$here/../postgres/app-role.sh" "$postgres_init/"
chown -R 999:999 "$postgres_secrets" "$postgres_init"
chmod 0400 "$postgres_secrets/postgres-password" "$postgres_secrets/postgres-app-password" \
    "$postgres_secrets/postgres-owner-password"
# The runner's CA bundle stands in for the host's, copied beside the config as the unit's
# start copies it.
bundle=/etc/ssl/certs/ca-certificates.crt
[ -s "$bundle" ] || {
    echo "image check: the runner has no CA bundle at $bundle" >&2
    exit 1
}
install -m 0644 -o 0 -g 0 "$bundle" "$config/ca-bundle.pem"

cleanup() { docker rm -f "$name" "$name-migrate" "$postgres_name" > /dev/null 2>&1 || true; }
trap cleanup EXIT
# Postgres as its unit runs it: the image's user, SCRAM for every connection, 127.0.0.1
# alone. Healthy once the server itself takes connections, after the first start's init.
docker run -d --name "$postgres_name" --user 999:999 \
    -e POSTGRES_USER=coalition -e POSTGRES_DB=coalition \
    -e POSTGRES_PASSWORD_FILE=/run/secrets/postgres-password \
    -e "POSTGRES_INITDB_ARGS=--auth-local=scram-sha-256 --auth-host=scram-sha-256" \
    -v "$postgres_secrets:/run/secrets:ro" -v "$postgres_init:/docker-entrypoint-initdb.d:ro" \
    "$postgres_image" postgres -c listen_addresses=127.0.0.1 > /dev/null
polls=0
until docker exec "$postgres_name" pg_isready -q -h 127.0.0.1 -p 5432 -U coalition -d coalition; do
    polls=$((polls + 1))
    if [ "$polls" -ge 240 ]; then
        echo "image check: Postgres didn't come up" >&2
        docker logs "$postgres_name" >&2 || true
        exit 1
    fi
    sleep 0.5
done
# The migrate step, as its unit runs it: the server's config, and the owner's password
# alone. It exits 0 once the schema is the image's and the app's role has its grants.
migrate_status=0
migrate_stderr=$(docker run --name "$name-migrate" --user 10001:10001 --read-only --cap-drop all \
    --network "container:$postgres_name" \
    --security-opt no-new-privileges --ulimit core=0 \
    -v "$config:/etc/coalition-connection/app:ro" -v "$owner_secrets:/run/secrets:ro" \
    "$image" migrate /etc/coalition-connection/app/config.zon /run/secrets/postgres-owner-password 2>&1 > /dev/null) ||
    migrate_status=$?
if [ "$migrate_status" -ne 0 ]; then
    echo "image check: migrate exited $migrate_status:" >&2
    echo "$migrate_stderr" >&2
    exit 1
fi
if [ "$migrate_stderr" != "info: Postgres: the schema is at version $schema_version, and coalition_app has its grants" ]; then
    echo "image check: migrate logged more, or other, than its one line:" >&2
    echo "$migrate_stderr" >&2
    exit 1
fi

# $1 the SQL, holding no single quote. Runs it as the app's role, with its password from
# its secret inside the container, and prints psql's output and errors.
app_query() {
    docker exec "$postgres_name" sh -c "export PGPASSWORD=\$(cat /run/secrets/postgres-app-password); exec psql -w -X -tA -v ON_ERROR_STOP=1 -h 127.0.0.1 -U coalition_app -d coalition -c '$1'" 2>&1
}
# The app's role signs in and reads and appends to the audit log, so each refusal below is
# Postgres refusing the statement, not the login.
reply=$(app_query 'select count(*) from audit_log') || true
[ "$reply" = 0 ] || {
    echo "image check: the app's role can't read the audit log: $reply" >&2
    exit 1
}
for statement in 'alter table audit_log disable trigger all' 'update audit_log set detail = detail' \
    'delete from audit_log' 'truncate audit_log' 'drop table audit_log' 'create table smoke (id int)' \
    'update schema_migrations set applied_at = now()'; do
    reply=$(app_query "$statement") && {
        echo "image check: the app's role may run: $statement" >&2
        exit 1
    }
    case "$reply" in
        *'permission denied'* | *'must be owner'*) ;;
        *) echo "image check: $statement failed, but not as refused: $reply" >&2; exit 1 ;;
    esac
done

docker run -d --name "$name" --user 10001:10001 --read-only --cap-drop all \
    --network "container:$postgres_name" \
    --security-opt no-new-privileges --ulimit core=0 --stop-timeout 250 \
    -v "$config:/etc/coalition-connection/app:ro" -v "$run:/run/coalition-connection" \
    -v "$secrets:/run/secrets:ro" \
    "$image" /etc/coalition-connection/app/config.zon > /dev/null

# Ready: the version line, within 20 s (40 polls).
polls=0
until docker logs "$name" 2> /dev/null | grep -q '^coalition-connection '; do
    polls=$((polls + 1))
    if [ "$polls" -ge 40 ] || [ "$(docker inspect -f '{{.State.Running}}' "$name")" != true ]; then
        echo "image check: the server didn't say it was ready" >&2
        docker logs "$name" >&2 || true
        exit 1
    fi
    sleep 0.5
done
# The socket: the app's, mode 0660, so only its group (nginx's) and root may connect.
socket_mode=$(stat -c '%u:%g %a' "$run/app.sock")
if [ "$socket_mode" != "10001:10001 660" ]; then
    echo "image check: the socket is $socket_mode, not 10001:10001 660" >&2
    exit 1
fi
# Anyone outside the app's group can't open the socket, though it can reach it: the user
# must see the socket, so a refusal can only come from the socket's own mode.
if ! setpriv --reuid=102 --regid=102 --clear-groups test -S "$run/app.sock"; then
    echo "image check: user 102 can't reach $run: give every directory above it o+x" >&2
    exit 1
fi
# curl exits 7 when the connect itself fails; any other status means it got through.
refused=0
setpriv --reuid=102 --regid=102 --clear-groups \
    curl -s --max-time 10 --unix-socket "$run/app.sock" http://localhost/ > /dev/null 2>&1 || refused=$?
if [ "$refused" -ne 7 ]; then
    echo "image check: a user outside the app's group wasn't refused the connect (curl $refused)" >&2
    exit 1
fi
page=$(setpriv --reuid=101 --regid=101 --groups=10001 \
    curl -sS --max-time 10 --unix-socket "$run/app.sock" -H 'X-Real-IP: 192.0.2.1' http://localhost/)
case "$page" in
    *'<title>Coalition Connection</title>'*) ;;
    *) echo "image check: the page didn't come back: $page" >&2; exit 1 ;;
esac

# The migrate step brought the schema to the image's version, as the owner's role.
# The superuser's password is read inside the container, never put on a command line here.
# The token check wrote the key file's one key, ID 1, a check value.
schema=$(docker exec "$postgres_name" sh -c 'export PGPASSWORD=$(cat /run/secrets/postgres-password); exec psql -w -X -tA -h 127.0.0.1 -U coalition -d coalition -c "select (select max(version) from schema_migrations), (select pg_get_userbyid(relowner) from pg_class where oid = \$\$schema_migrations\$\$::regclass), (select string_agg(key_id::text, \$\$,\$\$) from token_key_checks)"' 2>&1) ||
    true
if [ "$schema" != "$schema_version|coalition_owner|1" ]; then
    echo "image check: the schema isn't at version $schema_version, owned by the owner's role, with key 1's check value: $schema" >&2
    exit 1
fi

# The login route is served: with no Valkey in the container, a retry may work, so 503.
login=$(setpriv --reuid=101 --regid=101 --groups=10001 \
    curl -sS --max-time 10 -o /dev/null -w '%{http_code}' --unix-socket "$run/app.sock" \
    -H 'X-Real-IP: 192.0.2.1' http://localhost/login)
if [ "$login" != 503 ]; then
    echo "image check: /login answered $login with no Valkey, not 503" >&2
    exit 1
fi

docker stop -t 250 "$name" > /dev/null
code=$(docker inspect -f '{{.State.ExitCode}}' "$name")
if [ "$code" -ne 0 ]; then
    echo "image check: the server exited $code after SIGTERM" >&2
    docker logs "$name" >&2 || true
    exit 1
fi
# Docker's default seccomp profile refuses io_uring, as Podman's may, so the server's first
# line on stderr must say so and name epoll: the fallback, end to end. Any later line must
# be info too, never a warning or an error. (The stop's own connection to its listener,
# which ends the last accept, is refused as not the proxy's and logged at info.)
stderr=$(docker logs "$name" 2>&1 > /dev/null)
first=$(printf '%s\n' "$stderr" | sed -n 1p)
case "$first" in
    'info: io: io_uring refused (io_uring_setup errno '[0-9]*'), using epoll') ;;
    *)
        echo "image check: stderr doesn't start with the epoll fallback line:" >&2
        echo "$stderr" >&2
        exit 1
        ;;
esac
if printf '%s\n' "$stderr" | grep -qv '^info: '; then
    echo "image check: the server logged more than info on stderr:" >&2
    echo "$stderr" >&2
    exit 1
fi
echo "image check: migrated, ready on epoll, answered on its socket and /login, stopped with 0"
