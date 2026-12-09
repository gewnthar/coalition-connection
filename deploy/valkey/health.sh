#!/bin/sh
# valkey.container's health check: the app's user signs in on 127.0.0.1 and must get PONG
# back. The password goes in on standard input, never on a command line.
set -eu
password=$(cat /run/secrets/valkey-password)
reply=$(printf 'AUTH coalition %s\nPING\n' "$password" | valkey-cli -h 127.0.0.1 -p 6379)
case "$reply" in
    *PONG) exit 0 ;;
    *) exit 1 ;;
esac
