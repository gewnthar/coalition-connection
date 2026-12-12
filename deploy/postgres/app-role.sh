#!/bin/sh
# Makes the app's own Postgres role, once, on a fresh data volume. The official image's
# entrypoint runs every file in /docker-entrypoint-initdb.d/ after it makes the database and
# before the server takes connections, as the image's postgres user; postgres.container
# mounts this folder there. On a volume that already holds a database the entrypoint runs
# nothing here, so an existing deployment makes the role by hand (deploy/README.md says how).
#
# The role, coalition_app, signs in with its own password, the Podman secret
# coalition-connection-postgres-app-password, and owns the app's database, so it can make
# and change the app's tables there. It is no superuser and can't create databases or
# roles, replicate or bypass row security. The image's superuser, POSTGRES_USER, keeps the
# other password and stays with the admin for backups and upgrades. No role but a superuser
# may connect to the postgres and template1 databases, so the app's role reaches its own
# database alone.
#
# The entrypoint sources this file when it isn't executable, so it never exits on its own:
# a failing command stops the first start under the entrypoint's set -e, and under this
# file's own when it runs as a program. The app's password goes from its secret into
# psql's variable inside psql itself, never onto a command line or into the environment,
# and the session logs no failed statement, so the CREATE ROLE that carries it never
# reaches the server's log.
set -e

app_password_file=/run/secrets/postgres-app-password

# The README makes both passwords from 32 or more letters and digits, and the app takes
# one of at most 256 bytes, so anything else stops the first start rather than making a
# role the app can't sign in as. An empty one would give the role no password at all.
app_password_check=$(cat "$app_password_file")
case $app_password_check in
    '' | *[!A-Za-z0-9]*)
        echo "app-role.sh: $app_password_file must hold letters and digits only" >&2
        false
        ;;
esac
if [ "${#app_password_check}" -lt 32 ] || [ "${#app_password_check}" -gt 256 ]; then
    echo "app-role.sh: $app_password_file must hold 32 to 256 characters" >&2
    false
fi
unset app_password_check

psql -v ON_ERROR_STOP=1 --no-psqlrc --no-password --username "$POSTGRES_USER" \
    --dbname "$POSTGRES_DB" --set=database="$POSTGRES_DB" \
    --set=password_file="$app_password_file" <<'SQL'
SET log_min_error_statement = panic;
SET log_statement = 'none';
\set app_password `cat :'password_file'`
CREATE ROLE coalition_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
    PASSWORD :'app_password';
\unset app_password
ALTER DATABASE :"database" OWNER TO coalition_app;
REVOKE CONNECT, TEMPORARY ON DATABASE postgres FROM PUBLIC;
REVOKE CONNECT, TEMPORARY ON DATABASE template1 FROM PUBLIC;
SQL
