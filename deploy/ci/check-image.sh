#!/bin/sh
# CI check for the app's image: starts it as the app's unit runs it (its user, a read-only
# root, no capabilities, no new privileges, no core dumps, the socket directory and the
# config mounted where the unit mounts them) and checks that it says it is ready, answers a
# request on its local socket with the page, and stops in order on SIGTERM, exiting 0 with
# nothing on stderr. Run as root (the request comes from root, which the test config names
# as the proxy's user). $1 is the image, $2 a scratch directory of the caller's.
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
    .proxy_user = 0,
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
page=$(curl -sS --max-time 10 --unix-socket "$run/app.sock" -H 'X-Real-IP: 192.0.2.1' http://localhost/)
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
stderr=$(docker logs "$name" 2>&1 > /dev/null)
if [ -n "$stderr" ]; then
    echo "image check: the server wrote to stderr:" >&2
    echo "$stderr" >&2
    exit 1
fi
echo "image check: ready, answered on its socket, stopped with 0"
