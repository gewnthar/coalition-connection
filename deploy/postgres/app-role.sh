#!/bin/sh
# Makes the database's two Postgres roles, once, on a fresh data volume. The official
# image's entrypoint runs every file in /docker-entrypoint-initdb.d/ after it makes the
# database and before the server takes connections, as the image's postgres user;
# postgres.container mounts this folder there. On a volume that already holds a database
# the entrypoint runs nothing here, so an existing deployment makes the roles by hand
# (deploy/README.md says how).
#
# coalition_owner signs in with the Podman secret coalition-connection-postgres-owner-password
# and owns the app's database, so it owns every table the migrations make. Only the
# migrate unit (coalition-connection-migrate.container) mounts its password, and runs
# `coalition-connection migrate` as it, which grants the app's role what it uses after
# every migration.
#
# coalition_app signs in with coalition-connection-postgres-app-password. It owns nothing
# and can create nothing, so it can never switch off the triggers that keep the audit log
# append-only.
#
# Neither is a superuser, and neither can create databases or roles, replicate or bypass
# row security. The image's superuser, POSTGRES_USER, keeps the other password and stays
# with the admin for backups and upgrades. No role but a superuser may connect to the
# postgres and template1 databases, so each role reaches the app's database alone.
#
# The entrypoint sources this file when it isn't executable, so it never exits on its own:
# a failing command stops the first start under the entrypoint's set -e, and under this
# file's own when it runs as a program. Each password goes from its secret into psql's
# variable inside psql itself, never onto a command line or into the environment, and the
# session logs no failed statement, so the CREATE ROLE that carries it never reaches the
# server's log.
set -e

app_password_file=/run/secrets/postgres-app-password
owner_password_file=/run/secrets/postgres-owner-password

# The README makes every password from 32 or more letters and digits, and the app takes
# one of at most 256 bytes, so anything else stops the first start rather than making a
# role that can't sign in. An empty one would give the role no password at all.
for password_file in "$app_password_file" "$owner_password_file"; do
    password_check=$(cat "$password_file")
    case $password_check in
        '' | *[!A-Za-z0-9]*)
            echo "app-role.sh: $password_file must hold letters and digits only" >&2
            false
            ;;
    esac
    if [ "${#password_check}" -lt 32 ] || [ "${#password_check}" -gt 256 ]; then
        echo "app-role.sh: $password_file must hold 32 to 256 characters" >&2
        false
    fi
done
unset password_check password_file

psql -v ON_ERROR_STOP=1 --no-psqlrc --no-password --username "$POSTGRES_USER" \
    --dbname "$POSTGRES_DB" --set=database="$POSTGRES_DB" \
    --set=app_password_file="$app_password_file" \
    --set=owner_password_file="$owner_password_file" <<'SQL'
SET log_min_error_statement = panic;
SET log_statement = 'none';
\set owner_password `cat :'owner_password_file'`
CREATE ROLE coalition_owner LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
    PASSWORD :'owner_password';
\unset owner_password
\set app_password `cat :'app_password_file'`
CREATE ROLE coalition_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
    PASSWORD :'app_password';
\unset app_password
ALTER DATABASE :"database" OWNER TO coalition_owner;
REVOKE CREATE, TEMPORARY ON DATABASE :"database" FROM PUBLIC;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
REVOKE CONNECT, TEMPORARY ON DATABASE postgres FROM PUBLIC;
REVOKE CONNECT, TEMPORARY ON DATABASE template1 FROM PUBLIC;
SQL
