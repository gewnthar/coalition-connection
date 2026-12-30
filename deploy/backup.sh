#!/bin/sh
# backup.sh [directory [keep]]: dumps the database into a new file in <directory>
# (~/backups unless given), then removes the oldest of this script's dumps there beyond
# <keep> (14 unless given, 1 to 1000). Run as the service user, by hand or by
# coalition-connection-backup.timer; installed as
# ~/.local/libexec/coalition-connection/backup.sh (docs/install.md).
#
# The dump is pg_dump's custom format, made inside the Postgres container as the superuser,
# whose password the container reads from its own secret: it is never on the host, on a
# command line or in a log. It is written to a new file only its owner
# can read, flushed to disk, and read back whole twice (pg_restore --list, then every row
# to nowhere) before it gets its final name, coalition-<UTC time>.dump: a dump cut short
# never gets that name. Only regular files of the service user's with exactly that form
# of name are ever removed, and never a link.
#
# A dump on the server's own disk doesn't survive losing the server: copy it elsewhere
# (docs/install.md shows one way). The token key isn't in the dump; keep it apart.
#
# Exits 0 with the dump's path on standard output, 1 on a failure, naming it, and 2 on a
# usage error.
set -eu
umask 077

container=coalition-connection-postgres
name_pattern='coalition-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z.dump'
keep_max=1000

say() { echo "backup.sh: $*" >&2; }
fail() {
    say "$*"
    exit 1
}

[ "$#" -le 2 ] || { say "usage: backup.sh [directory [keep]]"; exit 2; }
directory=${1:-"$HOME/backups"}
keep=${2:-14}
case $keep in
    '' | *[!0-9]* | 0*) say "keep must be a whole number from 1 to $keep_max, not '$keep'"; exit 2 ;;
esac
[ "${#keep}" -le 4 ] && [ "$keep" -le "$keep_max" ] ||
    { say "keep must be a whole number from 1 to $keep_max, not '$keep'"; exit 2; }
case $directory in
    /*) ;;
    *) say "the directory must be an absolute path, not '$directory'"; exit 2 ;;
esac
[ "$(id -u)" -ne 0 ] || fail "run this as the service user, not root"
# Whether $1 belongs to this user. GNU coreutils (stat, head -c, mktemp, sync) is assumed,
# as on AlmaLinux.
owned() { [ "$(stat -c %u -- "$1")" = "$(id -u)" ]; }
# Whether $1 is one of this script's dumps: a regular file, not a link, of this user's.
ours() { [ -f "$1" ] && [ ! -L "$1" ] && owned "$1"; }

# The directory: the user's own, not a link, and open to no one else. Only a directory this
# run made gets its mode set; any other must be 0700 already.
[ -L "$directory" ] && fail "$directory is a link"
if [ ! -e "$directory" ]; then
    mkdir -p -- "$(dirname -- "$directory")" || fail "$directory's parent couldn't be made"
    mkdir -m 0700 -- "$directory" || fail "$directory couldn't be made"
fi
[ -d "$directory" ] && [ ! -L "$directory" ] || fail "$directory isn't a directory"
owned "$directory" || fail "$directory isn't owned by $(id -un)"
[ "$(stat -c %a -- "$directory")" = 700 ] || fail "$directory is open to others: make it 0700 first"

# A new file of this run's own: mktemp makes it, readable by its owner alone, and removes
# nothing it didn't make. Only this exact path is removed on a failure.
partial=$(mktemp "$directory/.partial-XXXXXXXX")
cleanup() { rm -f -- "$partial"; }
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# $1 the program and its options, run in the container as the superuser. Standard input
# and output pass through.
in_postgres() {
    podman exec -i "$container" sh -c \
        "PGPASSWORD=\$(cat /run/secrets/postgres-password) && export PGPASSWORD && exec $1"
}

say "dumping the database"
in_postgres 'pg_dump -w -Fc -h 127.0.0.1 -U coalition -d coalition' < /dev/null > "$partial" ||
    fail "pg_dump failed; nothing was kept"
# Custom format begins with PGDMP; anything else (an empty file, an error text) is refused.
[ "$(head -c 5 "$partial")" = PGDMP ] || fail "the dump isn't in pg_dump's custom format; nothing was kept"
sync -- "$partial" || fail "the dump couldn't be flushed to disk; nothing was kept"
in_postgres 'pg_restore --list' < "$partial" > /dev/null ||
    fail "pg_restore can't read the dump's table of contents; nothing was kept"
in_postgres 'pg_restore -f /dev/null' < "$partial" ||
    fail "pg_restore can't read the dump to its end; nothing was kept"

# ln refuses a name that exists, so a second run in the same second fails rather than
# replacing the first's dump.
final="$directory/coalition-$(date -u +%Y%m%dT%H%M%SZ).dump"
ln -- "$partial" "$final" || fail "$final exists already; nothing was kept"
rm -f -- "$partial"
trap - EXIT
sync -- "$directory" 2> /dev/null || true

# The oldest dumps beyond keep: the names sort by time. Only regular files of this user's,
# not links, whose names are exactly this script's.
count=0
for dump in "$directory"/$name_pattern; do
    ours "$dump" || continue
    count=$((count + 1))
done
excess=$((count - keep))
for dump in "$directory"/$name_pattern; do
    [ "$excess" -gt 0 ] || break
    ours "$dump" || continue
    [ "$dump" != "$final" ] || fail "the newest dump would be removed; the count is wrong"
    rm -f -- "$dump"
    say "removed the old dump $dump"
    excess=$((excess - 1))
done
say "kept $final"
echo "$final"
