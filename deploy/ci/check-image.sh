#!/bin/sh
# CI check for the app's image: starts it as the app's unit runs it (its user, a read-only
# root, no capabilities, no new privileges, no core dumps, the socket directory and the
# config mounted where the unit mounts them) and checks that it says it is ready, answers a
# request on its local socket with the page, and stops in order on SIGTERM, exiting 0 with
# only the epoll fallback line on stderr. The request comes from nginx's user and group,
# 101, with the app's group, 10001, added, as nginx's unit runs; a user outside that group
# must be refused by the socket's mode. Run as root, for docker and to drop to those users.
# $1 is the image, $2 a new scratch directory that every user may search, such as one
# from mktemp -d under /tmp.
set -eu
image=$1
work=$2
name=coalition-connection-check
config="$work/config"
run="$work/run"
mkdir -p "$config" "$run"
# The config belongs to root, as the service user's files do inside a rootless container,
# and the socket directory to the app's user, as the unit's volume makes it.
cat > "$config/config.zon" <<'ZON'
.{
    .socket_path = "/run/coalition-connection/app.sock",
    .connections_max = 64,
    .proxy_user = 101,
}
ZON
chown 0:0 "$config" "$config/config.zon"
chmod 0755 "$config"
chmod 0644 "$config/config.zon"
chown 10001:10001 "$run"
chmod 0755 "$run"

cleanup() { docker rm -f "$name" > /dev/null 2>&1 || true; }
trap cleanup EXIT
docker run -d --name "$name" --user 10001:10001 --read-only --cap-drop all \
    --security-opt no-new-privileges --ulimit core=0 --stop-timeout 200 \
    -v "$config:/etc/coalition-connection/app:ro" -v "$run:/run/coalition-connection" \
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

docker stop -t 200 "$name" > /dev/null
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
echo "image check: ready on epoll, answered on its socket, stopped with 0"
