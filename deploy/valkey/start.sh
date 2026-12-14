#!/bin/sh
# Starts Valkey for valkey.container. It reads the password from the Podman secret and
# gives Valkey its config on standard input, so the password is never written to a file
# or shown on a command line. The default user is off: the app's ACL user, coalition, is
# the only one. It may run only what the app and health.sh send (HELLO, AUTH, PING, GET,
# SET and DEL), only on the app's keys (login: and session:), and on no pub/sub channel.
set -eu
secret=/run/secrets/valkey-password
# The shortest password accepted, as 32 hex digits are 128 bits.
password_length_min=32

[ -r "$secret" ] || {
    echo "valkey: can't read the password secret at $secret" >&2
    exit 1
}
password=$(cat "$secret")
# Letters and digits only, since the ACL line ends the password at a space, and a long
# one: `openssl rand -hex 32` makes one.
case "$password" in
    '' | *[!0-9A-Za-z]*)
        echo "valkey: the password secret must be letters and digits only" >&2
        exit 1
        ;;
esac
[ "${#password}" -ge "$password_length_min" ] || {
    echo "valkey: the password secret must be at least $password_length_min characters" >&2
    exit 1
}

exec valkey-server - <<CONFIG
include /etc/coalition-connection/valkey/valkey.conf
user default off
user coalition on >$password resetchannels -@all +hello +auth +ping +get +set +del ~login:* ~session:*
CONFIG
