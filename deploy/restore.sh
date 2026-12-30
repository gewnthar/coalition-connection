#!/bin/sh
# restore.sh <dump>: restores a dump backup.sh made into an empty database, then runs the
# migrate unit, which brings the schema up to the image's version and grants the app's role
# what it uses. Run as the service user with postgres.service running and the app and its
# migrate unit stopped (docs/install.md, Getting the data back).
#
# It refuses, changing nothing, when:
#   - the dump can't be read to its end (cut short, damaged, or not pg_dump's custom
#     format): it is read whole before anything is restored;
#   - the database holds any table, view, sequence or other relation of its own: it
#     restores into an empty database only, so it never mixes two installs' rows;
#   - the app or the migrate unit is running.
# It makes the owner's and the app's roles when the volume has none (app-role.sh makes them
# on a fresh volume), from the passwords in their secrets, which the Postgres container
# mounts. The restore is one transaction and stops at the first error, so a failed one
# leaves the database empty. No password is on a command line or in a log.
#
# Exits 0 once the migrate unit has run, 1 on a refusal or failure, naming it, and 2 on a
# usage error.
set -eu
umask 077

container=coalition-connection-postgres

say() { echo "restore.sh: $*" >&2; }
fail() {
    say "$*"
    exit 1
}

[ "$#" -eq 1 ] || { say "usage: restore.sh <dump>"; exit 2; }
dump=$1
[ -f "$dump" ] && [ -r "$dump" ] || { say "$dump isn't a file this user can read"; exit 2; }
[ "$(id -u)" -ne 0 ] || fail "run this as the service user, not root"

for unit in coalition-connection.service coalition-connection-migrate.service; do
    if systemctl --user is-active -q "$unit"; then
        fail "$unit is running: stop it first (systemctl --user stop coalition-connection.service)"
    fi
done
systemctl --user is-active -q postgres.service ||
    fail "postgres.service isn't running: start it first (systemctl --user start postgres.service)"

# $1 the program and its options, run in the container as the superuser on the coalition
# database. Standard input and output pass through.
in_postgres() {
    podman exec -i "$container" sh -c \
        "PGPASSWORD=\$(cat /run/secrets/postgres-password) && export PGPASSWORD && exec $1"
}
polls=0
until in_postgres 'pg_isready -q -h 127.0.0.1 -U coalition -d coalition' < /dev/null; do
    polls=$((polls + 1))
    [ "$polls" -lt 60 ] || fail "Postgres didn't answer within a minute"
    sleep 1
done

say "reading $dump to its end"
[ "$(head -c 5 "$dump")" = PGDMP ] || fail "$dump isn't in pg_dump's custom format; nothing was restored"
in_postgres 'pg_restore -f /dev/null' < "$dump" ||
    fail "$dump can't be read to its end (cut short or damaged); nothing was restored"

relations=$(in_postgres 'psql -w -X -tA -v ON_ERROR_STOP=1 -h 127.0.0.1 -U coalition -d coalition' <<'SQL'
SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg\_%';
SQL
) || fail "Postgres didn't say what the database holds; nothing was restored"
[ "$relations" = 0 ] ||
    fail "the database holds $relations relations already: restore.sh restores into an empty database only; nothing was restored"

# The passwords the roles would be made with: letters and digits, 32 to 256 of them, as
# app-role.sh requires.
podman exec -i "$container" sh -s <<'CHECK' ||
for password_file in /run/secrets/postgres-owner-password /run/secrets/postgres-app-password; do
    password_check=$(cat "$password_file") || exit 1
    case $password_check in
        '' | *[!A-Za-z0-9]*) echo "restore.sh: $password_file must hold letters and digits only" >&2; exit 1 ;;
    esac
    if [ "${#password_check}" -lt 32 ] || [ "${#password_check}" -gt 256 ]; then
        echo "restore.sh: $password_file must hold 32 to 256 characters" >&2
        exit 1
    fi
done
CHECK
    fail "a role's password secret is malformed; nothing was restored"

# The roles the units sign in as. app-role.sh made them on a fresh volume; a volume made any
# other way gets them here, with the passwords their secrets hold.
in_postgres 'psql -q -w -X -v ON_ERROR_STOP=1 -h 127.0.0.1 -U coalition -d coalition --set=owner_password_file=/run/secrets/postgres-owner-password --set=app_password_file=/run/secrets/postgres-app-password' <<'SQL' ||
SET log_min_error_statement = panic;
SET log_statement = 'none';
SELECT NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'coalition_owner') AS make_owner \gset
\if :make_owner
\set owner_password `cat :'owner_password_file'`
CREATE ROLE coalition_owner LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
    PASSWORD :'owner_password';
\unset owner_password
\echo made the role coalition_owner
\endif
SELECT NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'coalition_app') AS make_app \gset
\if :make_app
\set app_password `cat :'app_password_file'`
CREATE ROLE coalition_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
    PASSWORD :'app_password';
\unset app_password
\echo made the role coalition_app
\endif
ALTER DATABASE coalition OWNER TO coalition_owner;
REVOKE CREATE, TEMPORARY ON DATABASE coalition FROM PUBLIC;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
REVOKE CONNECT, TEMPORARY ON DATABASE postgres FROM PUBLIC;
REVOKE CONNECT, TEMPORARY ON DATABASE template1 FROM PUBLIC;
SQL
    fail "the roles couldn't be made; nothing was restored"

say "restoring $dump"
in_postgres 'pg_restore -w --exit-on-error --single-transaction -h 127.0.0.1 -U coalition -d coalition' < "$dump" ||
    fail "pg_restore failed; the database is left empty"

say "bringing the schema up to the image's version"
systemctl --user start coalition-connection-migrate.service ||
    fail "the migrate unit failed after the restore: journalctl --user -u coalition-connection-migrate.service says why"
say "restored; start coalition-connection.service and nginx.service. The app needs the old token key in its secret, or every pilot must grant access again"
