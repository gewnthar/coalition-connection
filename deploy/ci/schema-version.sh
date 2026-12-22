#!/bin/sh
# Prints the newest schema version: the last migration in the list $1, src/pg/migrate.zig,
# holds. The checks that start the app compare the database with it, so a new migration
# never means editing them.
set -eu
version=$(sed -n 's/^    \.{ \.version = \([0-9][0-9]*\), \.sql = @import(.*$/\1/p' "$1" | tail -n 1)
case $version in
'' | *[!0-9]*)
    echo "schema-version: found no migration in $1" >&2
    exit 1
    ;;
esac
printf '%s\n' "$version"
