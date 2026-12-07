#!/bin/sh
# The SELinux smoke test. CI boots a throwaway AlmaLinux 10 VM and runs this inside it as
# root, over SSH through sudo (.github/workflows/ci.yml, job selinux-smoke); it is never run
# anywhere else. It
# starts the pod's units as an unprivileged service user with SELinux enforcing, then:
#
#   1. sends a request from a source inside the Cloudflare ranges, which must come back
#      with the app's page, logged by nginx under the CF-Connecting-IP address it carried
#      (so nginx saw the real, in-range peer);
#   2. sends one from a source outside the ranges, carrying the same header, which nginx
#      must close unanswered, logged under that real source address;
#   3. runs the Cloudflare ranges refresh as its timer would, six times, through
#      deploy/ci/ranges-smoke.sh: installed, unchanged, and refused twice with every old
#      file kept;
#   4. fails on any SELinux denial in the audit log since the test began, the refresh's
#      included;
#   5. proves the denial check can fail: a container reads a file in the user's home
#      without a :Z label, which SELinux must refuse, and the check must then report it.
#
# Before the units start it runs deploy/check-host.sh three times: for a user made short of
# subordinate ids and without linger, which must fail on those; for the service user before
# its secrets exist, which must fail on each of them and nothing else; and once they exist,
# which must pass.
#
# $1 is a directory holding: check-host.sh (from deploy/), ranges-smoke.sh (from deploy/ci/),
# app-image.tar (the app's image, `docker save`d), units/ (the Quadlet units and
# deploy/ci/smoke/coalition-connection.pod), nginx/ (nginx.conf, site-hosts.map, real-ip.conf
# and ranges.geo from deploy/ and deploy/ci/) and ranges/ (what ranges-smoke.sh says).
# Documentation addresses stand in for Cloudflare's and the client's: 192.0.2.10 is inside
# deploy/ci/ips-v4's ranges, 198.18.0.10 and 198.18.1.1 are outside them.
set -eu
files=$1
user=coalition
host=auth.example.org
inside=192.0.2.10
outside=198.18.0.10
client=198.18.1.1
gateway=10.231.0.1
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

[ "$(id -u)" -eq 0 ] || fail "run as root"
[ "$(getenforce)" = Enforcing ] || fail "SELinux is $(getenforce), not Enforcing"

say "installing podman"
if ! installed=$(dnf -y install podman passt firewalld grubby openssl audit iproute 2>&1); then
    printf '%s\n' "$installed" | tail -n 40
    fail "dnf couldn't install podman and its tools"
fi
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
mkdir -p "$config/app" "$config/nginx/cloudflare" "$home/.config/containers/systemd"
cat > "$config/app/config.zon" <<'ZON'
.{
    .socket_path = "/run/coalition-connection/app.sock",
    .connections_max = 64,
    .proxy_user = 101,
}
ZON
cp "$files/nginx/nginx.conf" "$files/nginx/site-hosts.map" "$config/nginx/"
cp "$files/nginx/real-ip.conf" "$files/nginx/ranges.geo" "$config/nginx/cloudflare/"
cp "$files"/units/* "$home/.config/containers/systemd/"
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
openssl rand -hex 32 > "$work/eve-client-secret"
cp "$files/app-image.tar" "$work/"
chown -R "$user:$user" "$home/.config" "$work"
# Readable through the pod's user namespace, where nginx's user is "other"; the app's
# config writable by its owner alone, as the app requires.
chmod -R u=rwX,go=rX "$config"
restorecon -R "$home"

as_user podman load -q -i "$work/app-image.tar" > /dev/null
as_user podman pull -q "$(sed -n 's/^Image=//p' "$home/.config/containers/systemd/nginx.container")" > /dev/null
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

# The host check, before the secrets exist: it must fail, naming each secret the units
# name, and nothing else.
status=0
checked=$(sh "$files/check-host.sh" "$user" "$units") || status=$?
echo "$checked"
[ "$status" -eq 1 ] || fail "the host check exited $status with the secrets missing, not 1"
missing=$(echo "$checked" | grep '^check-host: FAIL: ' | sort)
expected=$(for name in coalition-connection-eve-client-secret coalition-connection-origin-cert \
    coalition-connection-origin-key coalition-connection-valkey-password; do
    echo "check-host: FAIL: $user has no Podman secret named $name"
done | sort)
[ "$missing" = "$expected" ] || fail "the host check didn't fail on exactly the four missing secrets"

as_user podman secret create coalition-connection-origin-cert "$work/origin.crt" > /dev/null
as_user podman secret create coalition-connection-origin-key "$work/origin.key" > /dev/null
as_user podman secret create coalition-connection-valkey-password "$work/valkey-password" > /dev/null
as_user podman secret create coalition-connection-eve-client-secret "$work/eve-client-secret" > /dev/null
sh "$files/check-host.sh" "$user" "$units" || fail "the host check failed with every secret made"

say "starting the units"
as_user systemctl --user daemon-reload
if ! as_user systemctl --user start coalition-connection.service nginx.service; then
    as_user systemctl --user status coalition-connection.service nginx.service >&2 || true
    journalctl -q --no-pager -n 100 _UID="$uid" >&2 || true
    fail "the units didn't start"
fi
socket="$home/.local/share/containers/storage/volumes/coalition-connection-run/_data/app.sock"
polls=0
until [ -S "$socket" ]; do
    polls=$((polls + 1))
    [ "$polls" -lt 60 ] || fail "the app made no socket at $socket"
    sleep 1
done

# A client namespace behind a veth pair, holding one address inside the ranges and one
# outside them, so each request reaches the published port from a real, routed source.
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
# firewalld's ranges are the ranges refresh's to load; here the test interface is trusted,
# so nginx's own check is the one that must refuse the outside source.
firewall-cmd -q --zone=trusted --add-interface=smoke0

# $1 the source address; prints the body, and returns curl's exit status.
request() {
    ip netns exec smoke curl -sS --max-time 20 --interface "$1" \
        --resolve "$host:8443:$gateway" --cacert "$work/origin.crt" \
        --cert "$work/client.crt" --key "$work/client.key" \
        -H "CF-Connecting-IP: $client" "https://$host:8443/"
}

say "a request from inside the ranges"
page=$(request "$inside") || fail "the request from inside the ranges failed"
case "$page" in
    *'<title>Coalition Connection</title>'*) ;;
    *) fail "the request from inside the ranges didn't get the page: $page" ;;
esac

say "a request from outside the ranges"
refused=0
code=$(ip netns exec smoke curl -sS -o /dev/null -w '%{http_code}' --max-time 20 \
    --interface "$outside" --resolve "$host:8443:$gateway" --cacert "$work/origin.crt" \
    --cert "$work/client.crt" --key "$work/client.key" \
    -H "CF-Connecting-IP: $client" "https://$host:8443/" 2> /dev/null) || refused=$?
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

say "the Cloudflare ranges refresh"
sh "$files/ranges-smoke.sh" "$files" "$user" "$work" "$host" "$gateway" "$inside" ||
    fail "the ranges refresh's checks failed"

# TEMPORARY: mutation run for the ranges checks, reverted in the next commit.
missed=0
n=0
# shellcheck disable=SC2016
for expr in \
    's/as_user restore "${handoff}" ||/true ||/' \
    's/for name in ${ipsets_kept}; do mv -f/for name in ; do mv -f/' \
    's/as_user same "${handoff}" || changed=yes/changed=yes/' \
    's/^firewall-cmd --check-config .*$/true/' \
    's/chcon --reference="${target}" -- "${dir}\/.${name}.new"/true/' \
    's/^firewall-cmd --reload >\/dev\/null || fail.*$/true/'; do
    n=$((n + 1))
    rm -rf "$files/mut"
    mkdir -p "$files/mut"
    cp -r "$files/ranges" "$files/mut/ranges"
    sed "$expr" "$files/ranges/ranges-install.sh" > "$files/mut/ranges/ranges-install.sh"
    if cmp -s "$files/ranges/ranges-install.sh" "$files/mut/ranges/ranges-install.sh"; then
        echo "MUTATION $n: sed changed nothing: $expr"
        missed=1
        continue
    fi
    rm -f "$home/.config/coalition-connection/nginx/cloudflare"/.*.new "$home/.config/coalition-connection/nginx/cloudflare"/.*.old \
        /etc/firewalld/ipsets/.*.new /etc/firewalld/ipsets/.*.old
    if sh "$files/ranges-smoke.sh" "$files/mut" "$user" "$work" "$host" "$gateway" "$inside" > "$work/mut-$n.log" 2>&1; then
        echo "MUTATION $n: MISSED: $expr"
        missed=1
    else
        echo "MUTATION $n: caught: $expr: $(grep 'FAIL' "$work/mut-$n.log" | head -n 1)"
    fi
done
rm -f "$home/.config/coalition-connection/nginx/cloudflare"/.*.new "$home/.config/coalition-connection/nginx/cloudflare"/.*.old \
    /etc/firewalld/ipsets/.*.new /etc/firewalld/ipsets/.*.old
sh "$files/ranges-smoke.sh" "$files" "$user" "$work" "$host" "$gateway" "$inside" > "$work/control.log" 2>&1 ||
    { cat "$work/control.log"; fail "the control run after the mutations failed"; }
echo "MUTATION control run passed"
[ "$missed" -eq 0 ] || fail "a mutation was missed"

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
