#!/bin/sh
# Stockpiles on a real Postgres, through the app's own statements
# (src/users/stockpiles.zig): only the owner of a stockpile sees or changes it; a person
# keeps at most 30 stockpiles and a stockpile at most 200 things, also when two forms land
# at once; the same thing added twice adds up, by type, by pasted name or from a shopping
# list. Held counts the shown inventory reads of the characters that count, items in
# containers and ships included, in the stockpile's place by the place their outermost
# holder is in, a blueprint in a job left out; running and ready jobs add what their runs make.
# What is short goes on a shopping list. A stockpile at its limit and a person's 30 are
# timed with 100,000 items held, on tables without statistics.
#
# Usage: zig build groups-sql 2> groups.sql && sh tools/stockpile_check.sh groups.sql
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
# Runs pile_things for person $1 and stockpile $2, printing each row's type and the
# columns $3 (awk's fields of the row split at |).
things() {
    # shellcheck disable=SC2086
    { grep "^PREPARE pile_things " "$sql"; printf 'EXECUTE pile_things(%s, %s);\n' "$1" "$2"; } \
        | $psql -X -q -tA -F '|' -v ON_ERROR_STOP=1 | awk -F '|' "{print \$1, $3}" | tr '\n' ';'
}
# Milliseconds since the Unix epoch.
now_ms() {
    echo $(($(date +%s%N) / 1000000))
}

# Users 1 to 3. User 1 has Able (91000001) and Baker (91000004), user 2 has 91000002 and
# user 3 has 91000003, who holds 100,000 items. 50,000 published types named "Type n",
# and Tritanium (34), Pyerite (35), Hammerhead II (2185), the Rifter (587) and its
# blueprint (691), and Fullerides (16679) made by reaction formula 46209.
# Able's shown read, as the inventory page's rows: 600 Tritanium in station 60003760's
# hangar, 400 in a container there, the Rifter blueprint twice (once in a job), and a
# Rifter in station 60008494 holding three Hammerhead II; an older read holds 5,000 more. Able runs 5 Rifter runs and has 9 paused; Baker holds
# 100 Tritanium and has a reaction of 2 runs ready to deliver.
cat > "$work/fill.sql" <<'SQL'
SET client_min_messages = warning;
INSERT INTO users SELECT FROM generate_series(1, 3);
INSERT INTO characters (character_id, user_id, owner_hash, name) VALUES
    (91000001, 1, 'h1', 'Able'), (91000004, 1, 'h4', 'Baker'), (91000002, 2, 'h2', 'Pilot 2'), (91000003, 3, 'h3', 'Pilot 3');
INSERT INTO sde_types (id, group_id, name, published, volume, capacity, release)
SELECT 100000 + n, 18, 'Type ' || n, true, 1, 0, 'r' FROM generate_series(1, 50000) n;
INSERT INTO sde_types (id, group_id, name, published, volume, capacity, packaged_volume, release) VALUES
    (34, 18, 'Tritanium', true, 0.01, 0, NULL, 'r'), (35, 18, 'Pyerite', true, 0.01, 0, NULL, 'r'),
    (2185, 100, 'Hammerhead II', true, 10, 0, 5, 'r'), (587, 25, 'Rifter', true, 27289, 140, 2500, 'r'),
    (691, 105, 'Rifter Blueprint', true, 0.01, 0, NULL, 'r'), (16679, 964, 'Fullerides', true, 0.15, 0, NULL, 'r'),
    (46209, 1888, 'Fullerides Reaction Formula', true, 0.01, 0, NULL, 'r'), (3001, 1, 'Giant Secure Container', true, 3000, 3900, NULL, 'r');
INSERT INTO sde_blueprints (id, max_production_limit, activities, release) VALUES
    (691, 30, '{"manufacturing": {"products": [{"quantity": 1, "type_id": 587}], "time": 6000}}', 'r'),
    (46209, 1000, '{"reaction": {"products": [{"quantity": 3000, "type_id": 16679}], "time": 10800}}', 'r');
INSERT INTO character_inventory (character_id, shown, latest, shown_at) VALUES
    (91000001, 2, 2, now()), (91000004, 1, 1, now()), (91000003, 1, 1, now());
INSERT INTO character_item_rows (character_id, read, first_id, type_id, place, place_id, holder_type, deeper, runs, in_job, quantity, stacks, words) VALUES
    (91000001, 2, 1, 34, 1, 60003760, NULL, false, NULL, false, 600, 1, ''), (91000001, 2, 2, 34, 1, 60003760, 3001, false, NULL, false, 400, 1, ''),
    (91000001, 2, 20, 587, 1, 60008494, NULL, false, NULL, false, 1, 1, ''), (91000001, 2, 4, 2185, 1, 60008494, 587, false, NULL, false, 3, 2, ''),
    (91000001, 1, 3, 34, 1, 60003760, NULL, false, NULL, false, 5000, 1, ''), (91000001, 2, 30, 691, 1, 60003760, NULL, false, -1, false, 1, 1, ''),
    (91000001, 2, 31, 691, 1, 60003760, NULL, false, -1, true, 1, 1, ''), (91000004, 1, 1, 34, 1, 60003760, NULL, false, NULL, false, 100, 1, '');
INSERT INTO character_industry_jobs (character_id, job_id, activity, blueprint_type_id, product_type_id, runs, starts_at, ends_at, status) VALUES
    (91000001, 1, 1, 691, 587, 5, '2030-01-01 00:00Z', '2030-01-01 01:40Z', 0),
    (91000001, 2, 1, 691, 587, 9, '2030-01-01 00:00Z', '2030-01-01 00:10Z', 3),
    (91000004, 3, 11, 46209, 16679, 2, '2029-12-31 00:00Z', '2029-12-31 06:00Z', 4);
INSERT INTO character_item_rows (character_id, read, first_id, type_id, place, place_id, deeper, in_job, quantity, stacks, words)
SELECT 91000003, 1, n, 100001 + n % 50000, 1, 60003760, false, false, 3, 1, '' FROM generate_series(1, 100000) n;
SQL
# shellcheck disable=SC2086
$psql -X -q -v ON_ERROR_STOP=1 < "$work/fill.sql" > /dev/null

# Made, renamed and read by their owner alone.
one=$(run pile_make "1, 'Doctrine'")
test "$one" -ge 1
test "$(run pile_rename "2, $one, 'Mine'")" -eq 0
test "$(run pile_rename "1, $one, 'Doctrine fits'")" -eq 1
test -z "$(run pile_head "2, $one")"
test "$(run pile_head "1, $one")" = "Doctrine fits  t f"
if run pile_rename "1, $one, 'bad$(printf '\001')name'" > /dev/null 2>&1; then exit 1; fi

# Adds: by name in any case, the same thing twice adding up, a line matching nothing
# told by its number; by type; from the person's own shopping list only.
test "$(run pile_add_named "1, $one, E'tritanium\\nNo such thing\\nTRITANIUM', '1000,5,1000'")" = "1 1 2"
test "$(run pile_add_types "1, $one, '2185,999999999,587', '5,1,10'")" = "3 2 2"
test "$(run pile_add_types "2, $one, '34', '1'")" = "-2 0 "
list=$(run shop_make "1, 'Fuel'")
run shop_add_types "1, $list, '16679,691', '9000,1'" > /dev/null
test "$(run pile_add_list "1, $one, $list")" = "5 2 "
test "$(run pile_add_list "2, $one, $list")" = "-2 0 "
other=$(run shop_make "2, 'Theirs'")
run shop_add_types "2, $other, '35', '1'" > /dev/null
test "$(run pile_add_list "1, $one, $other")" = "5 0 "

# Anywhere, every character: 600 + 400 in a container + Baker's 100 Tritanium; the three
# Hammerheads in the Rifter; the Rifter hull held, 5 runs coming (not
# the paused 9); the blueprint wanted by name; Baker's ready reaction, 2 runs of 3,000.
test "$(run pile_things "1, $one" | tr '\n' ';')" = \
    "16679 Fullerides 9000  0 6000 1893391200 f;2185 Hammerhead II 5  3 0  f;587 Rifter 10  1 5 1893462000 f;691 Rifter Blueprint 1  1 0  f;34 Tritanium 2000  1100 0  f;" \
    || { run pile_things "1, $one"; exit 1; }
test -z "$(run pile_things "2, $one")"

# In one place: the container's Tritanium is at its station; the ship is in another.
test "$(run pile_place "2, $one, 60003760")" -eq 0
test "$(run pile_place "1, $one, 60003760")" -eq 1
test "$(things 1 "$one" '$5')" = "16679 0;2185 0;587 0;691 1;34 1100;"
test "$(run pile_place "1, $one, 60008494")" -eq 1
test "$(things 1 "$one" '$5')" = "16679 0;2185 3;587 1;691 0;34 0;"
test "$(run pile_place "1, $one, NULL")" -eq 1

# Only Able counts: Baker's Tritanium and reaction drop out. Another person's character
# is never ticked. Back to every character, the rows go.
test "$(run pile_chars "2, $one, false, '91000001'")" -eq 0
test "$(run pile_chars "1, $one, false, '91000001,91000002'")" -eq 1
test "$(q "SELECT string_agg(character_id::text, ',') FROM stockpile_characters WHERE stockpile_id = $one")" = "91000001"
test "$(things 1 "$one" '$5, $6')" = "16679 0 0;2185 3 0;587 1 5;691 1 0;34 1000 0;"
test "$(run pile_characters "1, $one" | tr '\n' ';')" = "91000001 Able t;91000004 Baker f;"
test -z "$(run pile_characters "2, $one")"
test "$(run pile_chars "1, $one, false, '91000001,91000004'")" -eq 1
test "$(q "SELECT count(*) FROM stockpile_characters WHERE stockpile_id = $one")" -eq 2
test "$(run pile_chars "1, $one, true, ''")" -eq 1
test "$(q "SELECT count(*) FROM stockpile_characters WHERE stockpile_id = $one")" -eq 0
test "$(run pile_characters "1, $one" | tr '\n' ';')" = "91000001 Able t;91000004 Baker t;"

# Wanted and the lower level, by the owner alone; a level at or past wanted is refused.
test "$(run pile_set "2, $one, 34, 3000, 500")" -eq 0
test "$(run pile_set "1, $one, 34, 3000, 500")" -eq 1
if run pile_set "1, $one, 34, 3000, 3000" > /dev/null 2>&1; then exit 1; fi
test "$(q "SELECT wanted, low FROM stockpile_things WHERE stockpile_id = $one AND type_id = 34")" = "3000 500"
test "$(run pile_set "1, $one, 34, 2000, NULL")" -eq 1
test "$(run pile_remove "2, $one, 691")" -eq 0
test "$(run pile_remove "1, $one, 691")" -eq 1
test "$(run pile_list 1 | tr '\n' ';')" = "$one Doctrine fits  f 4 4;"
test -z "$(run pile_list 2)"
test "$(run pile_alerts "2, $one, true")" -eq 0
test "$(run pile_alerts "1, $one, true")" -eq 1

# What is short goes on a shopping list: wanted less held, for each thing below it.
test "$(run pile_to_list "2, $list, $one")" = "-2 0 "
test "$(run pile_to_list "1, $list, $one")" = "5 4 "
test "$(q "SELECT type_id, quantity FROM shopping_things WHERE list_id = $list ORDER BY type_id" | tr '\n' ';')" = \
    "34 900;587 9;691 1;2185 2;16679 18000;"
empty=$(run shop_make "2, 'Empty'")
test "$(run pile_to_list "2, $empty, $one")" = "0 0 "

# An amount past a trillion puts nothing, not even the rest.
test "$(run pile_add_types "1, $one, '35,34', '1,999999999000'")" = "-1 0 "
test "$(q "SELECT count(*) FROM stockpile_things WHERE stockpile_id = $one")" -eq 4

# 200 things at most, also when two adds land at once to a stockpile of 199.
types=$(q "SELECT string_agg((100000 + n)::text, ',') FROM generate_series(1, 195) n")
amounts=$(q "SELECT string_agg('1', ',') FROM generate_series(1, 195)")
test "$(run pile_add_types "1, $one, '$types', '$amounts'")" = "199 195 "
{ grep "^PREPARE pile_add_types " "$sql"; echo "BEGIN; EXECUTE pile_add_types(1, $one, '149001', '1'); SELECT pg_sleep(2); COMMIT;"; } \
    | $psql -X -q -tA -F ' ' -v ON_ERROR_STOP=1 > "$work/first" &
sleep 0.7
second=$(run pile_add_types "1, $one, '149002', '1'")
wait
test "$(tr -d '\n' < "$work/first")" = "200 1 "
test "$second" = "-1 0 "
test "$(run pile_add_types "1, $one, '34', '1'")" = "200 1 "

# 30 stockpiles at most, also when two makes land at once.
q "INSERT INTO stockpiles (user_id, name) SELECT 3, 'S' || n FROM generate_series(1, 29) n"
{ grep "^PREPARE pile_make " "$sql"; echo "BEGIN; EXECUTE pile_make(3, 'First'); SELECT pg_sleep(2); COMMIT;"; } \
    | $psql -X -q -tA -F ' ' -v ON_ERROR_STOP=1 > "$work/first" &
sleep 0.7
test "$(run pile_make "3, 'Second'")" -eq -1
wait
test "$(head -n 1 "$work/first")" -ge 1
test "$(q 'SELECT count(*) FROM stockpiles WHERE user_id = 3')" -eq 30

# Each of the 30 at its most, with 100,000 items held, on tables without statistics.
q "INSERT INTO stockpile_things (stockpile_id, type_id, wanted) SELECT s.id, 100000 + n, 10 FROM stockpiles s, generate_series(1, 200) n WHERE s.user_id = 3"
big=$(q "SELECT min(id) FROM stockpiles WHERE user_id = 3")
started=$(now_ms)
test "$(run pile_things "3, $big" | wc -l)" -eq 200
things_ms=$(($(now_ms) - started))
echo "a stockpile of 200 things, 100,000 items held, on tables without statistics: ${things_ms} ms"
test "$things_ms" -lt 3000
test "$(run pile_things "3, $big" | awk '$2 == "Type" && $3 == "2" {print $4, $5}')" = "10 6"
started=$(now_ms)
test "$(run pile_list 3 | awk '$(NF-1) == 200 && $NF == 200' | wc -l)" -eq 30
list_ms=$(($(now_ms) - started))
echo "30 stockpiles of 200 things, 100,000 items held, on tables without statistics: ${list_ms} ms"
test "$list_ms" -lt 3000

# Deleting a stockpile takes its things and ticks; another's stay.
test "$(run pile_delete "2, $one")" -eq 0
test "$(run pile_delete "1, $one")" -eq 1
test "$(q "SELECT count(*) FROM stockpile_things WHERE stockpile_id = $one")" -eq 0
test "$(q "SELECT count(*) FROM stockpile_things WHERE stockpile_id = $big")" -eq 200
echo "stockpiles: every check passed"
