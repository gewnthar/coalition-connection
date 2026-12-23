#!/bin/sh
# Races an ask against a join, an add and an approval on a real Postgres, in both orders,
# and checks one row is left each time: a person is in a group or asking for it, never
# both (src/storage/groups.zig, migration 14).
#
# Usage: zig build groups-sql 2> groups.sql && sh tools/groups_race.sh groups.sql
# $1 is what `zig build groups-sql` prints: the schema, then the raced statements. psql
# connects as the PG* variables say, to an empty database it may change; $PSQL replaces
# the plain `psql` (for instance with a `docker exec -i ... psql`).
#
# Each race: the first session runs its statement in a transaction it holds open for a
# moment; the second starts while it is open and waits on the person's row, which the
# places trigger locks, or on the group's.
set -eu

sql=$1
psql=${PSQL:-psql}
hold=1.5
start=0.5

# Runs the SQL on stdin in one session, statements first, printing only query results.
session() {
    # shellcheck disable=SC2086 # $PSQL is a command line, split into its words.
    { grep '^PREPARE ' "$sql"; cat; } | $psql -X -q -tA -v ON_ERROR_STOP=1
}

# The schema, once.
# shellcheck disable=SC2086
grep -v '^PREPARE ' "$sql" | $psql -X -q -v ON_ERROR_STOP=1 > /dev/null

# A new person, and a group of kind $1; prints "person group admin".
fresh() {
    session <<EOF
WITH a AS (INSERT INTO users DEFAULT VALUES RETURNING id),
p AS (INSERT INTO users DEFAULT VALUES RETURNING id),
g AS (INSERT INTO groups (name, description, kind) VALUES ('race ' || gen_random_uuid(), '', '$1') RETURNING id)
SELECT (SELECT id FROM p) || ' ' || (SELECT id FROM g) || ' ' || (SELECT id FROM a);
EOF
}

# The person's rows for the group: members, then requests.
rows() {
    session <<EOF
SELECT (SELECT count(*) FROM group_members WHERE user_id = $1 AND group_id = $2) || ' ' ||
    (SELECT count(*) FROM group_requests WHERE user_id = $1 AND group_id = $2);
EOF
}

# $1 with :p, :g and :a replaced by the race's person, group and admin.
bind() {
    printf '%s\n' "$1" | sed "s/:p/$person/g; s/:g/$group/g; s/:a/$admin/g"
}

# $1 the race's name, $2 the group's kind, $3 SQL run before the race ("" for none), $4
# the first session's SQL, $5 the second's, $6 the rows expected ("members requests").
# In the SQL, :p is the person, :g the group and :a the admin.
race() {
    set -- "$1" "$2" "$3" "$4" "$5" "$6" "$(fresh "$2")"
    person=${7%% *}
    rest=${7#* }
    group=${rest%% *}
    admin=${rest#* }
    if [ -n "$3" ]; then bind "$3" | session > /dev/null; fi
    { bind "BEGIN; $4"; echo "SELECT pg_sleep($hold); COMMIT;"; } | session > /dev/null &
    first=$!
    sleep "$start"
    bind "$5" | session > /dev/null
    wait "$first"
    left=$(rows "$person" "$group")
    if [ "$left" != "$6" ]; then
        echo "groups race: $1 left members and requests $left, not $6" >&2
        exit 1
    fi
    echo "groups race: $1: $left"
}

ask="EXECUTE group_ask(:p, :g, 'let me in');"
join="EXECUTE group_join(:p, :g);"
add="EXECUTE group_add(:a, true, :g, :p);"
approve="EXECUTE group_approve(:a, true, :g, :p);"

# Join needs an open group and ask a request one, so the first session changes the kind
# in its own transaction; the second waits on the group's row, then sees the new kind.
race "ask, then join" request "" "$ask UPDATE groups SET kind = 'open' WHERE id = :g;" "$join" "1 0"
race "join, then ask" open "" "$join UPDATE groups SET kind = 'request' WHERE id = :g;" "$ask" "1 0"
race "ask, then add" request "" "$ask" "$add" "1 0"
race "add, then ask" request "" "$add" "$ask" "1 0"
race "approve, then ask" request "$ask" "$approve" "$ask" "1 0"
race "ask, then approve" request "" "$ask" "$approve" "0 1"

# Without a race: a membership made while a request waits deletes it in the same
# statement, which mustn't also delete it itself.
race "join over a waiting request" request "$ask UPDATE groups SET kind = 'open' WHERE id = :g;" "SELECT 1;" "$join" "1 0"
race "add over a waiting request" request "$ask" "SELECT 1;" "$add" "1 0"
race "approve of a waiting request" request "$ask" "SELECT 1;" "$approve" "1 0"
race "ask as a member" open "$join UPDATE groups SET kind = 'request' WHERE id = :g;" "SELECT 1;" "$ask" "1 0"
