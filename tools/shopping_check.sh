#!/bin/sh
# Shopping lists on a real Postgres, through the app's own statements
# (src/users/shopping.zig): only the owner of a list sees or changes it; a person keeps at
# most 50 lists and a list at most 500 things, also when two forms land at once; the same
# thing added twice adds up; a pasted name is matched in any case to its published type,
# and a name that matches nothing comes back as its line's number; an add past a limit
# puts nothing. A list's rows count what the person's shown inventory reads hold, fitted
# items left out. The paste and the list are timed at their limits, with 50,000 types and
# 100,000 items held, on tables without statistics.
#
# Usage: zig build groups-sql 2> groups.sql && sh tools/shopping_check.sh groups.sql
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
# Runs prepared statement $1 with the arguments $2.
run() {
    # shellcheck disable=SC2086
    { grep "^PREPARE $1 " "$sql"; printf 'EXECUTE %s(%s);\n' "$1" "$2"; } | $psql -X -q -tA -F ' ' -v ON_ERROR_STOP=1
}
# Milliseconds since the Unix epoch.
now_ms() {
    echo $(($(date +%s%N) / 1000000))
}

# Users 1 to 3. 50,000 published types named "Type n", and a few real ones: Tritanium
# (34) and Pyerite (35), an unpublished "Tritanium" of a higher ID, a published
# "Tritanium" of a higher ID, and Hammerhead II (2185), packaged smaller than it is.
# User 1's character holds Tritanium in its shown read and more in an older one, and a
# fitted Hammerhead II; user 3's holds 100,000 items.
cat > "$work/fill.sql" <<'SQL'
SET client_min_messages = warning;
INSERT INTO users SELECT FROM generate_series(1, 3);
INSERT INTO characters (character_id, user_id, owner_hash, name)
SELECT 91000000 + n, n, 'h' || n, 'Pilot ' || n FROM generate_series(1, 3) n;
INSERT INTO sde_types (id, group_id, name, published, volume, capacity, release)
SELECT 100000 + n, 18, 'Type ' || n, true, 1, 0, 'r' FROM generate_series(1, 50000) n;
INSERT INTO sde_types (id, group_id, name, published, volume, capacity, packaged_volume, release) VALUES
    (34, 18, 'Tritanium', true, 0.01, 0, NULL, 'r'), (35, 18, 'Pyerite', true, 0.01, 0, NULL, 'r'),
    (900001, 18, 'Tritanium', false, 0.01, 0, NULL, 'r'), (900002, 18, 'Tritanium', true, 0.01, 0, NULL, 'r'),
    (2185, 100, 'Hammerhead II', true, 10, 0, 5, 'r');
INSERT INTO industry_reads (name, answer_id, row_count, read_at) VALUES ('prices', 7, 3, now());
INSERT INTO eve_prices (answer_id, type_id, average_price, adjusted_price) VALUES
    (7, 34, 3.456, 3), (7, 2185, 1500000, 1400000), (6, 35, 99, 99);
INSERT INTO character_inventory (character_id, shown, latest, shown_at) VALUES
    (91000001, 2, 2, now()), (91000003, 1, 1, now());
INSERT INTO character_items (character_id, read, item_id, type_id, quantity, location_id, flag, singleton) VALUES
    (91000001, 2, 1, 34, 600, 60003760, 'Hangar', false), (91000001, 2, 2, 34, 400, 60003760, 'Cargo', false),
    (91000001, 1, 3, 34, 5000, 60003760, 'Hangar', false), (91000001, 2, 4, 2185, 1, 60003760, 'MedSlot0', true),
    (91000001, 2, 5, 2185, 2, 60003760, 'DroneBay', false);
INSERT INTO character_items (character_id, read, item_id, type_id, quantity, location_id, flag, singleton)
SELECT 91000003, 1, n, 100001 + n % 50000, 3, 60003760, 'Hangar', false FROM generate_series(1, 100000) n;
SQL
# shellcheck disable=SC2086
$psql -X -q -v ON_ERROR_STOP=1 < "$work/fill.sql" > /dev/null

# Lists: made, renamed, copied and deleted by their owner alone.
one=$(run shop_make "1, 'Rifters'")
test "$one" -ge 1
test "$(run shop_rename "2, $one, 'Mine'")" -eq 0
test "$(run shop_rename "1, $one, 'Rifters for Sunday'")" -eq 1
test -z "$(run shop_head "2, $one")"
test "$(run shop_head "1, $one")" = "Rifters for Sunday"
test "$(run shop_copy "2, $one, 'Taken'")" -eq -2
if run shop_rename "1, $one, 'bad$(printf '\001')name'" > /dev/null 2>&1; then exit 1; fi

# A paste: matched in any case to the published type with the lowest ID; the same
# thing twice adds up; a name that matches nothing comes back by its line's number.
test "$(run shop_add_named "1, $one, E'tritanium\\nNo such thing\\nPyerite\\nTRITANIUM', '10,5,3,7'")" = "2 2 2"
test "$(q "SELECT type_id, quantity FROM shopping_things WHERE list_id = $one ORDER BY type_id" | tr '\n' ';')" = "34 17;35 3;"
test "$(run shop_add_types "1, $one, '34,999999999,2185', '3,1,4'")" = "3 2 2"
test "$(run shop_add_types "2, $one, '34', '1'")" = "-2 0 "
test "$(q "SELECT quantity FROM shopping_things WHERE list_id = $one AND type_id = 34")" -eq 20

# The rows: held counts the shown read only and leaves out what is fitted; packaged m³ in
# millionths; a price in cents, only from the prices read last.
test "$(run shop_things "1, $one, true" | tr '\n' ';')" = \
    "2185 Hammerhead II 4 2 5000000 150000000;35 Pyerite 3 0 10000 ;34 Tritanium 20 1000 10000 346;"
test "$(run shop_things "1, $one, false" | tr '\n' ';')" = \
    "2185 Hammerhead II 4 0 5000000 150000000;35 Pyerite 3 0 10000 ;34 Tritanium 20 0 10000 346;"
test -z "$(run shop_things "2, $one, true")"

# Amounts and removal, by the owner alone; a copy takes every thing.
test "$(run shop_set "2, $one, 34, 99")" -eq 0
test "$(run shop_set "1, $one, 34, 99")" -eq 1
test "$(run shop_remove "2, $one, 35")" -eq 0
test "$(run shop_remove "1, $one, 35")" -eq 1
copy=$(run shop_copy "1, $one, 'Copy'")
test "$(q "SELECT count(*), sum(quantity) FROM shopping_things WHERE list_id = $copy")" = "2 103"
test "$(run shop_lists 1 | awk '{print $1, $NF}' | tr '\n' ';')" = "$one 2;$copy 2;"
test -z "$(run shop_lists 2)"

# An amount past a trillion puts nothing, not even the rest.
test "$(run shop_add_types "1, $one, '2185,34', '1,999999999902'")" = "-1 0 "
test "$(q "SELECT sum(quantity) FROM shopping_things WHERE list_id = $one")" -eq 103

# 500 things at most: a paste of 498 new and two known fills the list; one more new is
# refused whole; more of a known one still adds up.
names=$(q "SELECT string_agg('type ' || n, E'\\\\n') FROM generate_series(1, 498) n")
amounts=$(q "SELECT string_agg('1', ',') FROM generate_series(1, 500)")
started=$(now_ms)
test "$(run shop_add_named "1, $one, E'$names\\nTritanium\\nHammerhead II', '$amounts'")" = "500 500 "
paste_ms=$(($(now_ms) - started))
echo "a paste of 500 lines among 50,000 types on tables without statistics: ${paste_ms} ms"
test "$paste_ms" -lt 3000
test "$(run shop_add_types "1, $one, '34,150000', '1,1'")" = "501 0 "
test "$(run shop_add_types "1, $one, '34', '1'")" = "500 1 "

# Two adds at once, each of a new thing, to a list of 499: one is put, the other refused.
run shop_remove "1, $one, 100001" > /dev/null
{ grep "^PREPARE shop_add_types " "$sql"; echo "BEGIN; EXECUTE shop_add_types(1, $one, '149001', '1'); SELECT pg_sleep(2); COMMIT;"; } \
    | $psql -X -q -tA -F ' ' -v ON_ERROR_STOP=1 > "$work/first" &
sleep 0.7
second=$(run shop_add_types "1, $one, '149002', '1'")
wait
test "$(tr -d '\n' < "$work/first")" = "500 1 "
test "$second" = "501 0 "
test "$(q "SELECT count(*) FROM shopping_things WHERE list_id = $one")" -eq 500

# The list at its most, with 100,000 items held, on tables without statistics.
big=$(run shop_make "3, 'Big'")
run shop_add_types "3, $big, '$(q "SELECT string_agg((100000 + n)::text, ',') FROM generate_series(1, 500) n")', '$amounts'" > /dev/null
started=$(now_ms)
test "$(run shop_things "3, $big, true" | wc -l)" -eq 500
things_ms=$(($(now_ms) - started))
echo "a list of 500 things, 100,000 items held, on tables without statistics: ${things_ms} ms"
test "$things_ms" -lt 3000
test "$(run shop_things "3, $big, true" | awk '$2 == "Type" && $3 == "2" {print $4, $5}')" = "1 6"

# 50 lists at most, also when two makes land at once.
q "INSERT INTO shopping_lists (user_id, name) SELECT 2, 'L' || n FROM generate_series(1, 49) n"
{ grep "^PREPARE shop_make " "$sql"; echo "BEGIN; EXECUTE shop_make(2, 'First'); SELECT pg_sleep(2); COMMIT;"; } \
    | $psql -X -q -tA -F ' ' -v ON_ERROR_STOP=1 > "$work/first" &
sleep 0.7
test "$(run shop_make "2, 'Second'")" -eq -1
wait
test "$(head -n 1 "$work/first")" -ge 1
test "$(q 'SELECT count(*) FROM shopping_lists WHERE user_id = 2')" -eq 50
test "$(run shop_copy "2, $(q "SELECT min(id) FROM shopping_lists WHERE user_id = 2"), 'Third'")" -eq -1
test "$(run shop_lists 2 | wc -l)" -eq 50

# Deleting a list takes its things; another person's stays.
test "$(run shop_delete "2, $one")" -eq 0
test "$(run shop_delete "1, $one")" -eq 1
test "$(q "SELECT count(*) FROM shopping_things WHERE list_id = $one")" -eq 0
test "$(q "SELECT count(*) FROM shopping_things WHERE list_id = $big")" -eq 500
echo "shopping lists: every check passed"
