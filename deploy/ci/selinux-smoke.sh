#!/bin/sh
# The SELinux smoke test. CI boots a throwaway AlmaLinux 10 VM and runs this inside it as
# root, over SSH through sudo (.github/workflows/ci.yml, job selinux-smoke); it is never run
# anywhere else. It
# starts the pod's units as an unprivileged service user with SELinux enforcing, with
# firewalld forwarding port 443 to the pod's 8443 from the Cloudflare IPv4 ipset as
# deploy/README.md sets it up, then:
#
#   1. sends a request to port 443 from a source inside the Cloudflare ranges, which must
#      come back with the app's page, logged by nginx under the CF-Connecting-IP address it
#      carried (so the forward kept the real, in-range peer);
#      Then asks for /login the same way, which must redirect to EVE's authorize URL
#      with the made-up client's ID, the callback, a state, an S256 challenge and the
#      login cookie for that state, the state's verifier kept in Valkey: the app read its
#      secrets and the host's CA bundle and logged in to Valkey;
#   2. sends one to port 443 from a source outside the ranges, and one straight to 8443
#      from inside them, which firewalld must both refuse: the pod is reachable only through
#      the forward, and only from the ranges;
#   3. opens 8443 to the outside source alone and sends it again, carrying the same header,
#      which nginx must close unanswered, logged under that real source address;
#   4. checks Postgres and Valkey: healthy before the app started, reachable on 127.0.0.1
#      inside the pod with the password and refused without it, and not reachable from
#      the host at all; that the app's own Postgres role can make a table in its
#      database but can't make a role or connect to another database; and that the app
#      brought the schema up to its version, as its role, before it served;
#   5. runs the Cloudflare ranges refresh as its timer would, six times, through
#      deploy/ci/ranges-smoke.sh: installed, unchanged, and refused twice with every old
#      file kept;
#   6. backs up the seeded database with the nightly backup unit (deploy/backup.sh), which
#      must leave one dump only its owner can read; deploy/restore.sh must refuse half of
#      that dump, and the whole one over the existing data; then the data volume is
#      dropped, the dump restored into a fresh one and the app started on it: every table's
#      rows must be the same, the app's role must keep only its rights (the audit log
#      append-only), the page must answer, and no password may be in the user's journal;
#   7. fails on any SELinux denial in the audit log since the test began, the refresh's,
#      the backup's and the databases' included;
#   8. proves the denial check can fail: a container reads a file in the user's home
#      without a :Z label, which SELinux must refuse, and the check must then report it.
#
# Before the units start it runs deploy/check-host.sh several times: for a user made short of
# subordinate ids and without linger, which must fail on those; for the service user before
# its secrets and the forward exist, which must fail on each of them and nothing else; with
# the forward in the running config alone, which must still fail on it; and once they all
# exist, which must pass. Between those, with the pod's port opened to anyone by port and
# then by a service, it must report each, naming the zone.
#
# $1 is a directory holding: check-host.sh (from deploy/), ranges-smoke.sh (from deploy/ci/),
# app-image.tar (the app's image, `docker save`d), units/ (the Quadlet units from deploy/,
# the pod's among them), valkey/ (valkey.conf, start.sh and health.sh from deploy/valkey/),
# postgres/ (app-role.sh from deploy/postgres/), backup/ (backup.sh, restore.sh and the
# backup's two units from deploy/),
# nginx/ (nginx.conf, site-hosts.map, real-ip.conf and ranges.geo
# from deploy/ and deploy/ci/), firewalld/ (cloudflare-ipv4.xml and cloudflare-ipv6.xml
# from deploy/ci/), ranges/ (what ranges-smoke.sh says) and schema-version (what
# schema-version.sh printed).
# Documentation addresses stand in for Cloudflare's and the client's: 192.0.2.10 is inside
# deploy/ci/ips-v4's ranges, 198.18.0.10 and 198.18.1.1 are outside them.
set -eu
files=$1
schema_version=$(cat "$files/schema-version")
user=coalition
host=auth.example.org
inside=192.0.2.10
outside=198.18.0.10
client=198.18.1.1
gateway=10.231.0.1
web_port=443
pod_port=8443
forward_rule="rule family=\"ipv4\" source ipset=\"cloudflare-ipv4\" forward-port port=\"$web_port\" protocol=\"tcp\" to-port=\"$pod_port\""
forward_missing="firewalld's public zone doesn't forward port $web_port from the cloudflare-ipv4 ipset to port $pod_port"
audit_log=/var/log/audit/audit.log

say() { echo "selinux-smoke: $*"; }
fail() {
    echo "selinux-smoke: FAIL: $*" >&2
    exit 1
}

# A command as the service user, in its home, reaching its systemd user instance as its own
# login would. CI runs this script from an admin's SSH login through sudo, so the command
# keeps that login's SELinux context, the one the user's own login has too. A failure names
# the command, since `set -e` would otherwise end the test without a word.
as_user() {
    if ! (cd "$home" && runuser -u "$user" -- env XDG_RUNTIME_DIR="/run/user/$uid" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" "$@"); then
        echo "selinux-smoke: FAIL: as $user: $*" >&2
        return 1
    fi
}

# The audit log's denials written after line $1: AVC and USER_AVC lines that deny (not the
# notices or granted lines those types also carry) and every SELINUX_ERR.
denials_after() {
    tail -n "+$(($1 + 1))" "$audit_log" |
        grep -E '^type=(AVC|USER_AVC) .*avc: +denied|^type=SELINUX_ERR ' || true
}

# Fails unless the audit log holds no denial after line $1.
check_no_denials() {
    found=$(denials_after "$1")
    if [ -n "$found" ]; then
        echo "$found" >&2
        return 1
    fi
    return 0
}

# $1 the unit's name. Prints when systemd counted it active, in microseconds since boot.
active_since() {
    as_user systemctl --user show -P ActiveEnterTimestampMonotonic "$1.service"
}

# $1 a shell assignment run in the container first (the password's source); $2 psql's
# host options. Runs `select 1` inside the pod, never prompting, and prints psql's output
# and errors. The real password is read from the secret inside the container, so it is
# never on a command line here.
postgres_query() {
    as_user podman exec coalition-connection-postgres sh -c \
        "$1; exec psql -w -X -tA $2 -U coalition -d coalition -c 'select 1'" 2>&1
}

# $1 the database; $2 the SQL, holding no single quote. Runs it on 127.0.0.1
# inside the pod as the app's role, with its password from its secret, and prints psql's
# output and errors.
app_role_query() {
    as_user podman exec coalition-connection-postgres sh -c \
        "export PGPASSWORD=\$(cat /run/secrets/postgres-app-password); exec psql -w -X -tA -v ON_ERROR_STOP=1 -h 127.0.0.1 -U coalition_app -d $1 -c '$2'" 2>&1
}

# The app's own role, made on the fresh volume, signs in with its password, reads the
# schema the migrate unit left, owned by the owner's role, and can make nothing, change
# none of the audit log, make no role and connect to no other database.
check_app_role() {
    reply=$(app_role_query coalition 'select current_user') || true
    [ "$reply" = coalition_app ] || fail "the app's role couldn't sign in: $reply"
    reply=$(app_role_query coalition 'select rolsuper, rolcreatedb, rolcreaterole, rolreplication, rolbypassrls from pg_roles where rolname = current_user') ||
        true
    [ "$reply" = 'f|f|f|f|f' ] || fail "the app's role holds a right it shouldn't: $reply"
    # app_role_query takes no single quote, so the last column names no table: it lists who
    # owns anything in the schema, which must be the owner's role alone, audit_log included.
    reply=$(app_role_query coalition 'select (select max(version) from schema_migrations), (select pg_get_userbyid(relowner) from pg_class where oid = (select tableoid from schema_migrations limit 1)), (select string_agg(distinct pg_get_userbyid(relowner)::text, chr(44)) from pg_class where relnamespace = (select oid from pg_namespace where nspname = current_schema))') ||
        true
    [ "$reply" = "$schema_version|coalition_owner|coalition_owner" ] ||
        fail "the migrate unit didn't bring the schema to version $schema_version as the owner's role: $reply"
    for statement in 'alter table audit_log disable trigger all' 'update audit_log set detail = detail' \
        'delete from audit_log' 'truncate audit_log' 'drop table audit_log' 'create table smoke (id int)' \
        'update schema_migrations set applied_at = now()'; do
        reply=$(app_role_query coalition "$statement") && fail "the app's role may run: $statement"
        echo "$reply" | grep -Eq 'permission denied|must be owner' ||
            fail "$statement failed, but not as refused: $reply"
    done
    # The token check wrote the key file's key a check value before it served.
    reply=$(app_role_query coalition 'select key_id from token_key_checks') || true
    [ "$reply" = 1 ] || fail "the app didn't write the token key's check value: $reply"
    reply=$(app_role_query coalition 'create role smoke') || true
    echo "$reply" | grep -q 'permission denied to create role' ||
        fail "the app's role made a role: $reply"
    for database in postgres template1; do
        reply=$(app_role_query "$database" 'select 1') || true
        echo "$reply" | grep -q "permission denied for database \"$database\"" ||
            fail "the app's role connected to the $database database: $reply"
    done
    reply=$(as_user podman exec coalition-connection-postgres sh -c \
        "export PGPASSWORD=wrong-password; exec psql -w -X -tA -h 127.0.0.1 -U coalition_app -d coalition -c 'select 1'" 2>&1) ||
        true
    echo "$reply" | grep -q 'password authentication failed' ||
        fail "Postgres didn't refuse the app's role a wrong password: $reply"
}

# $1 the commands, one per line, the last with no newline. Prints valkey-cli's replies from 127.0.0.1 inside the pod.
valkey_send() {
    printf '%s\n' "$1" | as_user podman exec -i coalition-connection-valkey valkey-cli -h 127.0.0.1 -p 6379
}

# $1 the port. Fails unless nothing on the host answers on it, so it is the pod's alone.
closed_on_host() {
    [ -z "$(ss -Hltn "sport = :$1")" ] || fail "something on the host listens on port $1"
    # bash's /dev/tcp: 1 is a refused connect, 0 an accepted one and 124 a timeout.
    status=0
    timeout 5 bash -c "exec 3<> /dev/tcp/127.0.0.1/$1" 2> /dev/null || status=$?
    [ "$status" -eq 1 ] || fail "port $1 on the host's 127.0.0.1 didn't refuse the connection (status $status)"
}

# Postgres and Valkey were healthy before the app started, take the password on 127.0.0.1
# inside the pod, refuse anyone without it, and can't be reached from the host.
check_stores() {
    # The host's address on its default route, which pasta gives the pod too.
    pod_address=$(ip -4 -o route get 192.0.2.1 | sed -n 's/.* src \([^ ]*\).*/\1/p')
    [ -n "$pod_address" ] || fail "can't read the host's address on its default route"
    app_started=$(active_since coalition-connection)
    for unit in postgres valkey; do
        health=$(as_user podman inspect --format '{{.State.Health.Status}}' "coalition-connection-$unit")
        [ "$health" = healthy ] || fail "coalition-connection-$unit is $health, not healthy"
        # A notify unit is active only once Podman saw it healthy.
        ready=$(active_since "$unit")
        [ "$ready" -gt 0 ] && [ "$ready" -le "$app_started" ] ||
            fail "$unit.service became active at $ready, not before the app at $app_started"
    done

    # shellcheck disable=SC2016 # expanded inside the container, not here
    reply=$(postgres_query 'export PGPASSWORD=$(cat /run/secrets/postgres-password)' '-h 127.0.0.1') ||
        true
    [ "$reply" = 1 ] || fail "Postgres didn't answer the superuser with its password: $reply"
    reply=$(postgres_query 'export PGPASSWORD=wrong-password' '-h 127.0.0.1') || true
    echo "$reply" | grep -q 'password authentication failed' ||
        fail "Postgres didn't refuse a wrong password: $reply"
    # Its local socket asks for the password too.
    reply=$(postgres_query 'unset PGPASSWORD' '') || true
    echo "$reply" | grep -q 'no password supplied' ||
        fail "Postgres didn't ask for a password on its socket: $reply"
    # Only 127.0.0.1: the pod's own address, which pasta gives the host's, is refused.
    reply=$(postgres_query 'unset PGPASSWORD' "-h $pod_address") || true
    echo "$reply" | grep -q 'Connection refused' ||
        fail "Postgres didn't refuse a connection to $pod_address: $reply"

    password=$(cat "$work/valkey-password")
    reply=$(valkey_send "$(printf 'AUTH coalition %s\nSET session:smoke 1\nGET session:smoke\nDEL session:smoke' "$password")")
    [ "$(echo "$reply" | tail -n 2 | head -n 1)" = 1 ] || fail "Valkey didn't serve the app's user: $reply"
    reply=$(valkey_send "$(printf 'AUTH coalition %s\nSET smoke 1' "$password")")
    echo "$reply" | grep -q NOPERM || fail "Valkey let the app's user write a key outside its prefixes: $reply"
    reply=$(valkey_send "$(printf 'AUTH coalition %s\nEXISTS session:smoke' "$password")")
    echo "$reply" | grep -q NOPERM || fail "Valkey let the app's user run a command it never sends: $reply"
    valkey_send PING | grep -q NOAUTH || fail "Valkey answered a client that never signed in"
    reply=$(valkey_send "$(printf 'AUTH coalition %s\nFLUSHALL' "$password")")
    echo "$reply" | grep -q NOPERM || fail "Valkey let the app's user run FLUSHALL: $reply"
    reply=$(printf 'PING\n' | as_user podman exec -i coalition-connection-valkey \
        valkey-cli -h "$pod_address" -p 6379 2>&1) || true
    echo "$reply" | grep -q 'Connection refused' ||
        fail "Valkey didn't refuse a connection to $pod_address: $reply"

    closed_on_host 5432
    closed_on_host 6379
}

[ "$(id -u)" -eq 0 ] || fail "run as root"
[ "$(getenforce)" = Enforcing ] || fail "SELinux is $(getenforce), not Enforcing"

say "installing podman"
if ! installed=$(dnf -y install podman passt firewalld grubby openssl audit iproute 2>&1); then
    printf '%s\n' "$installed" | tail -n 40
    fail "dnf couldn't install podman and its tools"
fi
# $1 the SQL, read on standard input. Runs it as the superuser on 127.0.0.1 inside the pod,
# with the password from its secret, and prints psql's unaligned rows.
superuser_psql() {
    as_user podman exec -i coalition-connection-postgres sh -c \
        "export PGPASSWORD=\$(cat /run/secrets/postgres-password); exec psql -w -X -qtA -v ON_ERROR_STOP=1 -h 127.0.0.1 -U coalition -d coalition"
}

# One line per table of the schema: its name, its row count and a hash of its rows in order.
fingerprint() {
    superuser_psql <<'SQL'
SELECT format('SELECT %L, count(*), md5(coalesce(string_agg(t::text, %L ORDER BY t::text), %L)) FROM %I t', tablename, '|', '', tablename)
FROM pg_tables WHERE schemaname = 'public' ORDER BY tablename
\gexec
SQL
}

# $@ files in $work, each holding a secret. Succeeds, naming it, if the service user's
# journal holds any of them.
password_logged() {
    journalctl -q --no-pager _UID="$uid" > "$work/user-journal" 2>&1 || true
    for secret in "$@"; do
        if grep -qF "$(cat "$work/$secret")" "$work/user-journal"; then
            echo "$secret"
            return 0
        fi
    done
    return 1
}

# Fails if the service user's journal holds a database password, after proving the check
# finds a stand-in the user logs.
check_no_password_logged() {
    openssl rand -hex 32 > "$work/stand-in-secret"
    as_user logger -t selinux-smoke "stand-in $(cat "$work/stand-in-secret")"
    polls=0
    until password_logged stand-in-secret > /dev/null; do
        polls=$((polls + 1))
        [ "$polls" -lt 20 ] || fail "the journal check didn't find the stand-in the user logged"
        sleep 0.5
    done
    if found=$(password_logged postgres-password postgres-owner-password postgres-app-password); then
        fail "the service user's journal holds the $found"
    fi
}

# Backs up by hand with a keep of 2, beside a link, another user's file and a partial file
# whose names fit: only the oldest of the user's own dumps may go.
check_backup_pruning() {
    backups="$home/backups"
    ln -s "$work/cut.dump" "$backups/coalition-20000101T000000Z.dump"
    echo other > "$backups/coalition-20000101T000001Z.dump"
    as_user sh -c "echo partial > '$backups/.partial-smoke'"
    for run in 1 2; do
        sleep 1.1
        as_user "$home/.local/libexec/coalition-connection/backup.sh" "$backups" 2 > /dev/null ||
            fail "backup.sh failed on run $run"
    done
    [ ! -e "$dump" ] || fail "backup.sh kept the oldest dump beyond its keep: $dump"
    [ -L "$backups/coalition-20000101T000000Z.dump" ] && [ -f "$backups/coalition-20000101T000001Z.dump" ] &&
        [ -f "$backups/.partial-smoke" ] || fail "backup.sh removed a file it didn't make: $(ls -la "$backups")"
    [ "$(find "$backups" -maxdepth 1 -type f -user "$user" -name 'coalition-*.dump' | wc -l)" -eq 2 ] ||
        fail "backup.sh didn't keep exactly 2 of its dumps: $(ls -la "$backups")"
}

# Backs up the seeded database with the nightly unit, refuses a cut-off dump and a restore
# over existing data, then drops the data volume, restores into the fresh one and starts the
# app on it: every row must come back, and the app's role keeps only the rights it had.
check_backup_restore() {
    as_user mkdir -p "$home/.local/libexec/coalition-connection" "$home/.config/systemd/user"
    install -o "$user" -g "$user" -m 0755 "$files/backup/backup.sh" \
        "$home/.local/libexec/coalition-connection/backup.sh"
    install -o "$user" -g "$user" -m 0755 "$files/backup/restore.sh" "$work/restore.sh"
    install -o "$user" -g "$user" -m 0644 "$files/backup/coalition-connection-backup.service" \
        "$files/backup/coalition-connection-backup.timer" "$home/.config/systemd/user/"
    restorecon -R "$home"
    as_user systemctl --user daemon-reload
    # Enabled, not started here: a run by the timer would add a dump while the test counts.
    as_user systemctl --user enable -q coalition-connection-backup.timer ||
        fail "the backup timer couldn't be enabled"
    [ "$(as_user systemctl --user is-enabled coalition-connection-backup.timer)" = enabled ] ||
        fail "the backup timer isn't enabled"

    # Rows the app's role may add, under the rights it has.
    app_role_query coalition 'insert into audit_log (actor_user_id, action, detail) select g, chr(115) || md5(g::text), md5(g::text) from generate_series(1, 500) g' > /dev/null ||
        fail "the app's role couldn't add the seed rows"
    as_user systemctl --user stop nginx.service coalition-connection.service coalition-connection-migrate.service
    before=$(fingerprint) || fail "the rows before the backup couldn't be read"
    echo "$before" | grep -Eq '^audit_log\|5[0-9][0-9]\|' || fail "the seed rows aren't in audit_log: $before"

    as_user systemctl --user start coalition-connection-backup.service || fail "the backup unit failed"
    set -- "$home"/backups/coalition-*.dump
    [ "$#" -eq 1 ] && [ -f "$1" ] || fail "the backup unit didn't leave exactly one dump: $*"
    dump=$1
    [ "$(stat -c '%a %U' "$dump") $(stat -c '%a' "$home/backups")" = "600 $user 700" ] ||
        fail "the dump or its directory is open to others: $(ls -ld "$dump" "$home/backups")"

    size=$(stat -c %s "$dump")
    head -c $((size / 2)) "$dump" > "$work/cut.dump"
    chown "$user:$user" "$work/cut.dump"
    reply=$(as_user sh "$work/restore.sh" "$work/cut.dump" 2>&1) && fail "restore.sh restored a cut-off dump"
    echo "$reply" | grep -q "can't be read to its end" || fail "restore.sh refused the cut-off dump, but not as cut off: $reply"
    reply=$(as_user sh "$work/restore.sh" "$dump" 2>&1) && fail "restore.sh restored over existing data"
    echo "$reply" | grep -q 'restores into an empty database only' ||
        fail "restore.sh refused to restore over existing data, but not for that: $reply"
    [ "$(fingerprint)" = "$before" ] || fail "a refused restore changed the rows"

    say "dropping the data volume and restoring"
    as_user systemctl --user stop postgres.service
    as_user podman volume rm -f coalition-connection-postgres > /dev/null || fail "the data volume couldn't be removed"
    as_user systemctl --user restart coalition-connection-postgres-volume.service
    as_user systemctl --user start postgres.service || fail "Postgres didn't start on a fresh volume"
    reply=$(as_user sh "$work/restore.sh" "$dump" 2>&1) || fail "restore.sh failed: $reply"
    echo "$reply"
    after=$(fingerprint) || fail "the rows after the restore couldn't be read"
    [ "$after" = "$before" ] || fail "the restored rows differ: before $before after $after"

    as_user systemctl --user start coalition-connection.service nginx.service || fail "the app didn't start on the restored data"
    # The ranges refresh's test moved the client's interface to the trusted zone; back in the
    # public zone, the page comes through the forward again, as a visitor's request would.
    firewall-cmd -q --zone=public --change-interface=smoke0 || fail "firewalld didn't move the client's interface back"
    polls=0
    until page=$(request "$inside" "$web_port" 2>&1) && case "$page" in *'<title>Coalition Connection</title>'*) true ;; *) false ;; esac; do
        polls=$((polls + 1))
        if [ "$polls" -ge 60 ]; then
            as_user systemctl --user status coalition-connection.service nginx.service >&2 || true
            fail "the restored app didn't answer with its page: $page"
        fi
        sleep 1
    done
    check_app_role
    check_backup_pruning
    check_no_password_logged
}

# dnf takes the newest from AlmaLinux's live repositories, so a failure can come from a package
# alone: name the ones that start the containers.
say "$(rpm -q podman crun conmon passt container-selinux | tr '\n' ' ')"
systemctl is-active -q auditd || fail "auditd isn't running, so denials can't be seen"
# The host check wants firewalld running, as on a server; the cloud image doesn't start it.
systemctl enable -q --now firewalld || fail "firewalld didn't start"
[ -f "$audit_log" ] || fail "no audit log at $audit_log"
mark=$(wc -l < "$audit_log")

say "making the service user"
useradd --create-home "$user"
uid=$(id -u "$user")
home=$(getent passwd "$user" | cut -d: -f6)
loginctl enable-linger "$user"
polls=0
until [ -S "/run/user/$uid/bus" ]; do
    polls=$((polls + 1))
    [ "$polls" -lt 60 ] || fail "the user's systemd instance didn't start"
    sleep 1
done

say "setting up the config, secrets and units"
units="$home/.config/containers/systemd"
work=$(mktemp -d)
chmod 0755 "$work"
config="$home/.config/coalition-connection"
mkdir -p "$config/app" "$config/nginx/cloudflare" "$config/valkey" "$config/postgres" \
    "$home/.config/containers/systemd"
# A made-up EVE client: /login needs only its ID and callback, and never reaches EVE.
eve_client_id=0123456789abcdef0123456789abcdef
cat > "$config/app/config.zon" <<ZON
.{
    .socket_path = "/run/coalition-connection/app.sock",
    .connections_max = 64,
    .proxy_user = 101,
    .eve_client_id = "$eve_client_id",
    .eve_callback_url = "https://$host/sso/callback",
    .eve_client_secret_file = "/run/secrets/eve-client-secret",
    .valkey_password_file = "/run/secrets/valkey-password",
    .ca_bundle_file = "/etc/coalition-connection/app/ca-bundle.pem",
    .postgres_port = 5432,
    .postgres_password_file = "/run/secrets/postgres-app-password",
    .token_key_file = "/run/secrets/token-key",
}
ZON
cp "$files/nginx/nginx.conf" "$files/nginx/site-hosts.map" "$config/nginx/"
cp "$files/nginx/real-ip.conf" "$files/nginx/ranges.geo" "$config/nginx/cloudflare/"
cp "$files"/units/* "$home/.config/containers/systemd/"
cp "$files"/valkey/* "$config/valkey/"
cp "$files"/postgres/* "$config/postgres/"
# Throwaway certificates: the origin certificate for the site's name, and a CA standing in
# for the zone's origin-pull CA with a client certificate it signed.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$host" \
    -addext "subjectAltName=DNS:$host" -keyout "$work/origin.key" -out "$work/origin.crt" 2> /dev/null
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=origin-pull-ca \
    -keyout "$work/ca.key" -out "$config/nginx/cloudflare/origin-pull-ca.pem" 2> /dev/null
openssl req -newkey rsa:2048 -nodes -subj /CN=cloudflare-stand-in \
    -keyout "$work/client.key" -out "$work/client.csr" 2> /dev/null
openssl x509 -req -days 1 -in "$work/client.csr" -CA "$config/nginx/cloudflare/origin-pull-ca.pem" \
    -CAkey "$work/ca.key" -CAcreateserial -out "$work/client.crt" 2> /dev/null
openssl rand -hex 32 > "$work/valkey-password"
openssl rand -hex 32 > "$work/postgres-password"
openssl rand -hex 32 > "$work/postgres-app-password"
openssl rand -hex 32 > "$work/postgres-owner-password"
openssl rand -hex 32 > "$work/eve-client-secret"
{ printf '\001'; openssl rand 32; } > "$work/token-key"
cp "$files/app-image.tar" "$work/"
chown -R "$user:$user" "$home/.config" "$work"
# Readable through the pod's user namespace, where nginx's user is "other"; the app's
# config writable by its owner alone, as the app requires.
chmod -R u=rwX,go=rX "$config"
restorecon -R "$home"

# On a server the ranges refresh loads the ipsets; here the ones coalition-connection-ranges
# writes from deploy/ci's documentation ranges stand in for them. Both are loaded, as the
# refresh loads both, though the origin forwards IPv4 alone.
cp "$files/firewalld/cloudflare-ipv4.xml" "$files/firewalld/cloudflare-ipv6.xml" /etc/firewalld/ipsets/
restorecon /etc/firewalld/ipsets/cloudflare-ipv4.xml /etc/firewalld/ipsets/cloudflare-ipv6.xml
firewall-cmd -q --reload || fail "firewalld didn't load the ipsets"

as_user podman load -q -i "$work/app-image.tar" > /dev/null
for unit in nginx postgres valkey; do
    as_user podman pull -q "$(sed -n 's/^Image=//p' "$home/.config/containers/systemd/$unit.container")" > /dev/null
done
# The host check for a user with too few subordinate user ids, none for groups, and no
# linger: it must fail on each.
useradd --no-create-home -K SUB_UID_COUNT=0 -K SUB_GID_COUNT=0 short
usermod --add-subuids 900000-900099 short
status=0
checked=$(sh "$files/check-host.sh" short "$units") || status=$?
echo "$checked"
[ "$status" -eq 1 ] || fail "the host check exited $status for a user short of ids, not 1"
for line in "short doesn't linger" "short has 100 ids in /etc/subuid" "short has 0 ids in /etc/subgid"; do
    echo "$checked" | grep -q "^check-host: FAIL: $line" || fail "the host check didn't report: $line"
done
userdel short

# The host check without Postgres's init script: it must report it missing.
mv "$config/postgres/app-role.sh" "$work/app-role.sh"
status=0
checked=$(sh "$files/check-host.sh" "$user" "$units") || status=$?
mv "$work/app-role.sh" "$config/postgres/app-role.sh"
[ "$status" -eq 1 ] || fail "the host check exited $status without Postgres's init script, not 1"
echo "$checked" | grep -qxF "check-host: FAIL: no Postgres init script at $config/postgres/app-role.sh, which makes the app's role on the first start" ||
    fail "the host check didn't report Postgres's init script missing"

# The host check, before the secrets and the forward exist: it must fail, naming each
# secret the units name and the forward, and nothing else.
status=0
checked=$(sh "$files/check-host.sh" "$user" "$units") || status=$?
echo "$checked"
[ "$status" -eq 1 ] || fail "the host check exited $status with the secrets and forward missing, not 1"
missing=$(echo "$checked" | grep '^check-host: FAIL: ' | sort)
expected=$({
    for name in coalition-connection-eve-client-secret coalition-connection-origin-cert \
        coalition-connection-origin-key coalition-connection-postgres-app-password \
        coalition-connection-postgres-owner-password \
        coalition-connection-postgres-password coalition-connection-token-key \
        coalition-connection-valkey-password; do
        echo "check-host: FAIL: $user has no Podman secret named $name"
    done
    echo "check-host: FAIL: $forward_missing (now: no, permanent: no)"
} | sort)
[ "$missing" = "$expected" ] ||
    fail "the host check didn't fail on exactly the eight missing secrets and the missing forward"

# The forward in the running config alone, which a reload or reboot would drop: the host
# check must still fail on it.
firewall-cmd -q --zone=public --add-rich-rule="$forward_rule" || fail "firewalld refused the forward"
status=0
checked=$(sh "$files/check-host.sh" "$user" "$units") || status=$?
echo "$checked"
[ "$status" -eq 1 ] || fail "the host check exited $status with the forward in the running config alone, not 1"
echo "$checked" | grep -qxF "check-host: FAIL: $forward_missing (now: yes, permanent: no)" ||
    fail "the host check didn't report the forward missing from the permanent config"

# The pod's port opened to anyone, by port and then by a service: the host check must fail,
# naming the zone and how, both now and in the permanent config.
for opener in port service; do
    if [ "$opener" = port ]; then
        firewall-cmd -q --permanent --zone=public --add-port="$pod_port/tcp" || fail "firewalld refused the port"
    else
        firewall-cmd -q --permanent --new-service=smoke-web || fail "firewalld refused the service"
        firewall-cmd -q --permanent --service=smoke-web --add-port="$pod_port/tcp" || fail "firewalld refused the service's port"
        firewall-cmd -q --permanent --zone=public --add-service=smoke-web || fail "firewalld refused the service in the zone"
    fi
    firewall-cmd -q --reload || fail "firewalld didn't load the open port"
    how=$([ "$opener" = port ] && echo port || echo "service smoke-web")
    # Other checks still fail here too, so only the reported lines prove this one.
    checked=$(sh "$files/check-host.sh" "$user" "$units") || true
    for where in "the running config" "the permanent config"; do
        echo "$checked" | grep -q "^check-host: FAIL: firewalld's public zone opens port $pod_port by $how in $where," ||
            fail "the host check didn't report port $pod_port open by $how in $where"
    done
    if [ "$opener" = port ]; then
        firewall-cmd -q --permanent --zone=public --remove-port="$pod_port/tcp" || fail "firewalld kept the port"
    else
        firewall-cmd -q --permanent --zone=public --remove-service=smoke-web || fail "firewalld kept the service"
        firewall-cmd -q --permanent --delete-service=smoke-web || fail "firewalld kept the service's definition"
    fi
    firewall-cmd -q --reload || fail "firewalld didn't close the port"
done

# The forward as deploy/README.md sets it up, in the public zone, where the VM's default
# route leaves and the test's client arrives.
firewall-cmd -q --permanent --zone=public --add-rich-rule="$forward_rule" || fail "firewalld refused the forward"
firewall-cmd -q --reload || fail "firewalld didn't load the forward"

as_user podman secret create coalition-connection-origin-cert "$work/origin.crt" > /dev/null
as_user podman secret create coalition-connection-origin-key "$work/origin.key" > /dev/null
as_user podman secret create coalition-connection-valkey-password "$work/valkey-password" > /dev/null
as_user podman secret create coalition-connection-postgres-password "$work/postgres-password" > /dev/null
as_user podman secret create coalition-connection-postgres-app-password "$work/postgres-app-password" > /dev/null
as_user podman secret create coalition-connection-postgres-owner-password "$work/postgres-owner-password" > /dev/null
as_user podman secret create coalition-connection-eve-client-secret "$work/eve-client-secret" > /dev/null
as_user podman secret create coalition-connection-token-key "$work/token-key" > /dev/null
sh "$files/check-host.sh" "$user" "$units" || fail "the host check failed with every secret and the forward made"

say "starting the units"
as_user systemctl --user daemon-reload
if ! as_user systemctl --user start coalition-connection.service nginx.service; then
    as_user systemctl --user status coalition-connection.service nginx.service \
        postgres.service valkey.service >&2 || true
    journalctl -q --no-pager -n 100 _UID="$uid" >&2 || true
    fail "the units didn't start"
fi
socket="$home/.local/share/containers/storage/volumes/coalition-connection-run/_data/app.sock"
polls=0
until [ -S "$socket" ]; do
    polls=$((polls + 1))
    if [ "$polls" -ge 60 ]; then
        # Why: the app's own log names the file or step that stopped it, and a denial
        # names what SELinux refused.
        as_user podman logs coalition-connection-app >&2 || true
        as_user systemctl --user status coalition-connection.service >&2 || true
        denials_after "$mark" >&2 || true
        fail "the app made no socket at $socket"
    fi
    sleep 1
done

# A client namespace behind a veth pair, holding one address inside the ranges and one
# outside them, so each request reaches the host from a real, routed source.
ip netns add smoke
ip link add smoke0 type veth peer name smoke1
ip link set smoke1 netns smoke
ip addr add "$gateway/30" dev smoke0
ip link set smoke0 up
ip -n smoke addr add 10.231.0.2/30 dev smoke1
ip -n smoke addr add "$inside/32" dev smoke1
ip -n smoke addr add "$outside/32" dev smoke1
ip -n smoke link set smoke1 up
ip -n smoke link set lo up
ip -n smoke route add default via "$gateway"
ip route add "$inside/32" dev smoke0
ip route add "$outside/32" dev smoke0
# The public zone, as a server's internet-facing interface is: only the forward lets
# anything reach the pod.
firewall-cmd -q --zone=public --add-interface=smoke0

# $1 the source address, $2 the port; prints the body, and returns curl's exit status.
request() {
    ip netns exec smoke curl -sS --max-time 20 --interface "$1" \
        --resolve "$host:$2:$gateway" --cacert "$work/origin.crt" \
        --cert "$work/client.crt" --key "$work/client.key" \
        -H "CF-Connecting-IP: $client" "https://$host:$2/"
}

say "a request to port $web_port from inside the ranges"
page=$(request "$inside" "$web_port") || fail "the request from inside the ranges failed"
case "$page" in
    *'<title>Coalition Connection</title>'*) ;;
    *) fail "the request from inside the ranges didn't get the page: $page" ;;
esac

# The login: a 302 to EVE's authorize URL with every parameter the app must send, and the
# login cookie naming the same state, whose verifier the app kept in Valkey.
say "a request for /login from inside the ranges"
headers=$(ip netns exec smoke curl -sS -o /dev/null -D - --max-time 20 --interface "$inside" \
    --resolve "$host:$web_port:$gateway" --cacert "$work/origin.crt" \
    --cert "$work/client.crt" --key "$work/client.key" \
    -H "CF-Connecting-IP: $client" "https://$host:$web_port/login" | tr -d '\r') ||
    fail "the request for /login failed"
echo "$headers"
echo "$headers" | grep -q '^HTTP/[0-9.]* 302' || fail "/login didn't answer 302"
location=$(echo "$headers" | sed -n 's/^[Ll]ocation: //p')
state=$(echo "$location" | sed -n 's/.*[?&]state=\([A-Za-z0-9_-]\{43\}\)\(&.*\)\{0,1\}$/\1/p')
[ -n "$state" ] || fail "the redirect carries no state: $location"
expected="https://login.eveonline.com/v2/oauth/authorize?response_type=code"
expected="$expected&redirect_uri=https%3A%2F%2F$host%2Fsso%2Fcallback&client_id=$eve_client_id&state=$state"
case "$location" in
    "$expected&code_challenge="*"&code_challenge_method=S256") ;;
    *) fail "the redirect isn't EVE's authorize URL with the expected parameters: $location" ;;
esac
echo "$headers" | grep -q "^[Ss]et-[Cc]ookie: __Host-login=$state;" ||
    fail "/login didn't set the login cookie for its state"
# GET, one of the app's own commands: its reply is the verifier, never empty.
kept=$(valkey_send "$(printf 'AUTH coalition %s\nGET login:%s' "$(cat "$work/valkey-password")" "$state")")
printf '%s\n' "$kept" | sed -n 2p | grep -qxE '[A-Za-z0-9_-]{43}' ||
    fail "Valkey holds no login for the redirect's state: $kept"

# $1 the source address, $2 the port. firewalld must reject the request, so curl can't
# connect (7). A closed port's reset is 7 too, so nothing may listen on the host's port 443
# (the pod's 8443 does listen): then 7 there means firewalld refused it.
refused_by_firewalld() {
    status=0
    request "$1" "$2" > /dev/null 2>&1 || status=$?
    [ "$status" -eq 7 ] || fail "firewalld didn't refuse the request from $1 to port $2 (curl $status)"
}

# No forward for a source outside the ranges, and no open port for anyone at the pod's own.
say "a request to port $web_port from outside the ranges, and one to port $pod_port from inside"
[ -z "$(ss -Hltn "sport = :$web_port")" ] || fail "something listens on port $web_port, so a refused connection proves nothing"
refused_by_firewalld "$outside" "$web_port"
refused_by_firewalld "$inside" "$pod_port"

# As if firewalld and nginx ever disagreed on the ranges: with the pod's port opened to the
# outside source alone, nginx's own check is the one that must refuse it.
say "a request to port $pod_port from outside the ranges, past firewalld"
firewall-cmd -q --zone=public --add-rich-rule="rule family=\"ipv4\" source address=\"$outside\" port port=\"$pod_port\" protocol=\"tcp\" accept" ||
    fail "firewalld refused to open port $pod_port to $outside"
refused=0
code=$(ip netns exec smoke curl -sS -o /dev/null -w '%{http_code}' --max-time 20 \
    --interface "$outside" --resolve "$host:$pod_port:$gateway" --cacert "$work/origin.crt" \
    --cert "$work/client.crt" --key "$work/client.key" \
    -H "CF-Connecting-IP: $client" "https://$host:$pod_port/" 2> /dev/null) || refused=$?
# nginx's 444 closes the connection unanswered, with or without TLS's close_notify: curl
# sees an empty reply (52) or an unexpected end of the stream (56), and no status.
case "$refused:$code" in
    52:000 | 56:000) ;;
    *) fail "the request from outside the ranges wasn't closed unanswered (curl $refused, status $code)" ;;
esac

# nginx's access log: the in-range request under the client's address, since the real-IP
# module took it from CF-Connecting-IP only because the peer was inside the ranges; the
# other under its own source, the header ignored.
# The lines may land a moment after the requests, so wait up to 10 s for both. They're in
# the service user's own journal, which podman logs reads as that user.
logged() {
    access=$(as_user podman logs coalition-connection-nginx 2> /dev/null)
    echo "$access" | grep -q "^$client \[.*\" 200 " &&
        echo "$access" | grep -q "^$outside \[.*\" 444 "
}
polls=0
until logged; do
    polls=$((polls + 1))
    if [ "$polls" -ge 20 ]; then
        echo "nginx's log:"
        as_user podman logs coalition-connection-nginx 2>&1 || true
        fail "nginx didn't log the in-range request under the client's address ($client, 200) and the outside one under its source ($outside, 444)"
    fi
    sleep 0.5
done
echo "$access"

say "Postgres and Valkey"
check_stores
check_app_role

say "the Cloudflare ranges refresh"
sh "$files/ranges-smoke.sh" "$files" "$user" "$work" "$host" "$gateway" "$inside" ||
    fail "the ranges refresh's checks failed"

say "backups and a restore"
check_backup_restore

say "checking the labels and the audit log"
[ "$(getenforce)" = Enforcing ] || fail "SELinux left enforcing mode during the test"
# The kernel keeps 15 characters of a process's name.
app_pid=$(pgrep -o -x coalition-conne) || fail "the app isn't running"
case "$(tr -d '\0' < "/proc/$app_pid/attr/current")" in
    *:container_t:*) ;;
    *) fail "the app runs as $(tr -d '\0' < "/proc/$app_pid/attr/current"), not container_t" ;;
esac
if ! check_no_denials "$mark"; then
    fail "SELinux denied the lines above"
fi

# The check above must be able to fail: a container reads a file in the user's home that
# carries no :Z label, which SELinux refuses and logs.
say "proving the denial check can fail"
probe_mark=$(wc -l < "$audit_log")
as_user mkdir -p "$home/avc-probe"
as_user sh -c "echo probe > '$home/avc-probe/file'"
restorecon -R "$home/avc-probe"
ls -Z "$home/avc-probe/file"
nginx_image=$(sed -n 's/^Image=//p' "$home/.config/containers/systemd/nginx.container")
if as_user podman run --rm --network none -v "$home/avc-probe:/probe:ro" \
    --entrypoint /bin/cat "$nginx_image" /probe/file > /dev/null 2>&1; then
    fail "the probe read an unlabeled file, so SELinux didn't refuse it"
fi
# auditd writes asynchronously; give the denial up to 10 s to land. It must be cat's own
# read of the home file, not some other denial that happened to land meanwhile.
polls=0
while check_no_denials "$probe_mark" 2> /dev/null; do
    polls=$((polls + 1))
    [ "$polls" -lt 20 ] || fail "the probe was refused but the denial check found nothing"
    sleep 0.5
done
denials_after "$probe_mark"
denials_after "$probe_mark" | grep -q 'denied .* comm="cat" .*tcontext=[^ ]*:user_home_t:' ||
    fail "the denial check found a denial, but not the probe's"
say "the denial check reported the probe's denial"

say "PASS"
