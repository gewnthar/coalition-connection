#!/bin/sh
# Time in game on a real Postgres, through the app's own statements
# (src/esi/time_in_game.zig, src/esi/character_store.zig's StoreOnline): two characters of
# one person online at once count once, a gap of 5 minutes joins and a second more
# doesn't, a stretch of an hour and of two keeps its end, a short stretch later lowers
# nothing; an online read is due in half an hour, an offline one in an hour; another
# person is never touched. Removing one character of two keeps the dates, the last one
# deletes them, and so does taking the tick away. Then the store and the claim are timed
# with the most characters the app allows, on tables without statistics.
#
# Usage: zig build groups-sql 2> groups.sql && sh tools/time_in_game_check.sh groups.sql
# $1 is what `zig build groups-sql` prints. psql connects as the PG* variables say, to an
# empty database it may change; $PSQL replaces the plain `psql`.
set -eu

sql=$1
psql=${PSQL:-psql}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# shellcheck disable=SC2086 # $PSQL is a command line, split into its words.
grep -v '^PREPARE ' "$sql" | $psql -X -q -v ON_ERROR_STOP=1 > /dev/null

q() {
    # shellcheck disable=SC2086
    $psql -X -q -tA -F ' ' -v ON_ERROR_STOP=1 -c "$1"
}

# Ann has two characters, Bob one; all ticked, with the online scope (32).
cat > "$work/fill.sql" <<'SQL'
SET client_min_messages = warning;
INSERT INTO users DEFAULT VALUES; INSERT INTO users DEFAULT VALUES;
INSERT INTO characters (character_id, user_id, owner_hash, name)
SELECT 90000001, min(id), 'h1', 'Ann' FROM users UNION ALL SELECT 90000002, min(id), 'h2', 'Ann Alt' FROM users
UNION ALL SELECT 90000003, max(id), 'h3', 'Bob' FROM users;
INSERT INTO user_features (user_id, feature) SELECT id, 2 FROM users;
INSERT INTO esi_tokens (character_id, version, key_id, nonce, tag, ciphertext, scopes)
SELECT character_id, 1, 0, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), '\x01', 32 FROM characters;
SQL
# shellcheck disable=SC2086
$psql -X -q -v ON_ERROR_STOP=1 < "$work/fill.sql" > /dev/null
ann=$(q 'SELECT min(id) FROM users')
bob=$(q 'SELECT max(id) FROM users')
test "$(q 'SELECT count(*) FROM user_time_in_game WHERE stretch_start IS NULL')" -eq 2

# Stores one read: character $1 of person $2, session $3 to $4 (or NULL NULL), due $5.
store() {
    # shellcheck disable=SC2086
    { grep '^PREPARE time_store_online ' "$sql"; printf 'EXECUTE time_store_online(%s, NULL, 0, %s, %s, %s, %s, %s);\n' "$1" "$4" "$2" "$3" "$4" "$5"; } |
        $psql -X -q -tA -v ON_ERROR_STOP=1
}
# Person $1's state as Unix seconds: start end hour two.
state() {
    q "SELECT coalesce(extract(epoch FROM stretch_start)::int8, -1), coalesce(extract(epoch FROM stretch_end)::int8, -1),
        coalesce(extract(epoch FROM hour_end)::int8, -1), coalesce(extract(epoch FROM two_hours_end)::int8, -1)
        FROM user_time_in_game WHERE user_id = $1"
}
t=1800000000
# Two characters online at once for 40 minutes are 40 minutes.
test "$(store 90000001 "$ann" $t $((t + 2400)) 1800)" = 90000001
store 90000002 "$ann" $t $((t + 2400)) 1800 > /dev/null
test "$(state "$ann")" = "$t $((t + 2400)) -1 -1"
test "$(q "SELECT due_at > now() + interval '29 minutes' AND due_at < now() + interval '31 minutes' FROM character_online WHERE character_id = 90000001")" = t
# A gap of 5 minutes and a second more starts a new stretch; 5 minutes joins it.
store 90000002 "$ann" $((t + 2701)) $((t + 3000)) 3600 > /dev/null
test "$(state "$ann")" = "$((t + 2701)) $((t + 3000)) -1 -1"
test "$(q "SELECT due_at > now() + interval '59 minutes' FROM character_online WHERE character_id = 90000002")" = t
store 90000001 "$ann" $((t + 3300)) $((t + 6400)) 3600 > /dev/null
test "$(state "$ann")" = "$((t + 2701)) $((t + 6400)) $((t + 6400)) -1"
# An older session of two hours is judged alone; a later minute lowers nothing.
store 90000001 "$ann" $((t - 9000)) $((t - 1800)) 3600 > /dev/null
test "$(state "$ann")" = "$((t + 2701)) $((t + 6400)) $((t + 6400)) $((t - 1800))"
store 90000001 "$ann" $((t + 9000)) $((t + 9060)) 3600 > /dev/null
test "$(state "$ann")" = "$((t + 9000)) $((t + 9060)) $((t + 6400)) $((t - 1800))"
# A read with no session keeps the state.
store 90000002 "$ann" NULL NULL 3600 > /dev/null
test "$(state "$ann")" = "$((t + 9000)) $((t + 9060)) $((t + 6400)) $((t - 1800))"
# The inactivity list by an hour in game, 40 days on with 30 days unseen: Ann's stretch
# of an hour counts, and her login doesn't; by two hours, her older one. Bob, with no
# stretch, counts from when recording began (today), so he is listed first, with none.
q "UPDATE users SET main_character_id = 90000001, last_login_at = to_timestamp($((t + 30 * 86400))) WHERE id = $ann" > /dev/null
q "UPDATE users SET main_character_id = 90000003, last_login_at = to_timestamp($t) WHERE id = $bob" > /dev/null
list() {
    # shellcheck disable=SC2086
    { grep '^PREPARE time_inactive \|^PREPARE time_checkin_candidates ' "$sql"; printf '%s\n' "$1"; } | $psql -X -q -tA -F ' ' -v ON_ERROR_STOP=1
}
later=$((t + 40 * 86400))
test "$(list "EXECUTE time_inactive($later, 2592000, 0, 1);" | cut -d ' ' -f 1,13,14 | tr '\n' ';')" = "Bob  ;Ann $((t + 6400)) $((t - 1800));"
test "$(list "EXECUTE time_inactive($later, 2592000, 0, 2);" | cut -d ' ' -f 1 | tr '\n' ';')" = "Bob;Ann;"
# Ann's account page reads the same dates: shared, both stretches' ends.
test "$(list "$(grep '^PREPARE time_read_account ' "$sql")
EXECUTE time_read_account($ann);" | cut -d ' ' -f 5,8,9)" = "t $((t + 6400)) $((t - 1800))"
# An hour after her hour's stretch ended, by an hour Ann was seen within the hour; by two
# hours, not since her older stretch.
test "$(list "EXECUTE time_inactive($((t + 7200)), 3600, 0, 1);" | cut -d ' ' -f 1 | tr '\n' ';')" = "Bob;"
test "$(list "EXECUTE time_inactive($((t + 7200)), 3600, 0, 2);" | cut -d ' ' -f 1 | tr '\n' ';')" = "Bob;Ann;"
# By any login, Ann's login is within the days and Bob's isn't.
test "$(list "EXECUTE time_inactive($later, 2592000, 0, 0);" | cut -d ' ' -f 1)" = "Bob"
test -z "$(list "EXECUTE time_checkin_candidates($later, 2592000, 0, 0, 1);")"

# Bob is untouched, and Ann's character stores nothing for him.
test "$(state "$bob")" = "-1 -1 -1 -1"
test -z "$(store 90000001 "$bob" $t $((t + 9000)) 3600)"
test "$(state "$bob")" = "-1 -1 -1 -1"

# Removing one of two characters keeps the dates; the last deletes them.
q 'DELETE FROM characters WHERE character_id = 90000002' > /dev/null
test "$(q "SELECT count(*) FROM user_time_in_game WHERE user_id = $ann")" -eq 1
q 'DELETE FROM characters WHERE character_id = 90000001' > /dev/null
test "$(q "SELECT count(*) FROM user_time_in_game WHERE user_id = $ann")" -eq 0
# A character added again starts recording afresh, as the tick does.
q "INSERT INTO characters (character_id, user_id, owner_hash, name) VALUES (90000004, $ann, 'h4', 'Ann Again')" > /dev/null
test "$(state "$ann")" = "-1 -1 -1 -1"
# Taking the tick away deletes them; ticking again starts recording afresh.
q "DELETE FROM user_features WHERE user_id = $bob" > /dev/null
test "$(q "SELECT count(*) FROM user_time_in_game WHERE user_id = $bob")" -eq 0
# Not sharing hides nobody: Bob is still listed by an hour in game, marked, with no time.
test "$(list "EXECUTE time_inactive($later, 60, 0, 1);" | grep '^Bob' | cut -d ' ' -f 1,4,12,13,14)" = "Bob f   "
test -z "$(list "EXECUTE time_checkin_candidates($later, 60, 0, 0, 1);" | grep Bob || true)"
q "INSERT INTO user_features (user_id, feature) VALUES ($bob, 2)" > /dev/null
test "$(state "$bob")" = "-1 -1 -1 -1"

# Before the stretch, a gap of 5 minutes and a second more stays apart; 5 minutes joins.
store 90000003 "$bob" $((t + 3600)) $((t + 5400)) 3600 > /dev/null
store 90000003 "$bob" $t $((t + 3299)) 3600 > /dev/null
test "$(state "$bob")" = "$((t + 3600)) $((t + 5400)) -1 -1"
store 90000003 "$bob" $t $((t + 3300)) 3600 > /dev/null
test "$(state "$bob")" = "$t $((t + 5400)) $((t + 5400)) -1"

# Timing at the limit: 262,144 characters of 1,024 people each with 256, all due, on
# tables without statistics. A claim of 4 and a store each stay well under a second.
cat > "$work/many.sql" <<'SQL'
SET client_min_messages = warning;
INSERT INTO users SELECT FROM generate_series(1, 1024);
INSERT INTO characters (character_id, user_id, owner_hash, name)
SELECT 91000000 + n, (SELECT min(id) FROM users) + 2 + n / 256, 'm' || n, 'Many ' || n FROM generate_series(0, 262143) n;
INSERT INTO user_features (user_id, feature) SELECT id, 2 FROM users ON CONFLICT DO NOTHING;
INSERT INTO esi_tokens (character_id, version, key_id, nonce, tag, ciphertext, scopes)
SELECT character_id, 1, 0, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), '\x01', 32 FROM characters
WHERE character_id >= 91000000;
UPDATE character_online SET due_at = now() - interval '1 hour';
SQL
# shellcheck disable=SC2086
$psql -X -q -v ON_ERROR_STOP=1 < "$work/many.sql" > /dev/null
test "$(q 'SELECT count(*) FROM character_online')" -ge 262144
many=$(q 'SELECT user_id FROM characters WHERE character_id = 91000300')
# shellcheck disable=SC2086
{
    grep '^PREPARE time_' "$sql"
    printf '\\timing on\nEXECUTE time_online_claim(4);\n'
    printf 'EXECUTE time_store_online(91000300, NULL, 0, %s, %s, %s, %s, 1800);\n' $((t + 3600)) "$many" $t $((t + 3600))
} | $psql -X -q -tA -v ON_ERROR_STOP=1 > "$work/timing.txt"
grep '^Time' "$work/timing.txt"
test "$(grep -c '^Time' "$work/timing.txt")" -eq 2
awk '/^Time/ { if ($2 + 0 > 1000) bad = 1 } END { exit bad }' "$work/timing.txt"
test "$(q "SELECT extract(epoch FROM hour_end)::int8 FROM user_time_in_game WHERE user_id = $many")" -eq $((t + 3600))
echo "time in game check: passed"
