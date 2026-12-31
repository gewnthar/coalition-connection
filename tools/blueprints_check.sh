#!/bin/sh
# Checks on a real Postgres what the blueprint library and the inventory's values read
# through the app's own statements (src/users/inventory.zig, src/users/inventory_value.zig
# and the inventory column of src/users/my_characters.zig): what each blueprint and
# formula makes, a product the static data gives badly read as none, originals with
# research left, prices from the last read only, none for a copy or past the cap, sums in
# whole cents by character and by place, nothing of another person's, and each statement
# within a second over 100,000 rows of one character on tables without statistics.
#
# Usage: zig build groups-sql 2> groups.sql && sh tools/blueprints_check.sh groups.sql
# $1 is what `zig build groups-sql` prints. psql connects as the PG* variables say, to an
# empty database it may change, of locale C.UTF-8; $PSQL replaces the plain `psql`.
set -eu

sql=$1
psql=${PSQL:-psql}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# shellcheck disable=SC2086 # $PSQL is a command line, split into its words.
grep -v '^PREPARE ' "$sql" | $psql -X -q -v ON_ERROR_STOP=1 > /dev/null

{
    grep '^PREPARE ' "$sql"
    cat <<'SQL'
INSERT INTO sde_types (id, group_id, name, published, volume, capacity, release) VALUES
    (34, 18, 'Tritanium', true, 0.01, 0, '1'), (587, 25, 'Rifter', true, 27289, 140, '1'),
    (691, 105, 'Rifter Blueprint', true, 0.01, 0, '1'), (692, 105, 'Odd Blueprint', true, 0.01, 0, '1'),
    (16679, 1, 'Fullerides', true, 0.15, 0, '1'), (46209, 1, 'Fullerides Reaction Formula', true, 0.01, 0, '1');
INSERT INTO sde_blueprints (id, max_production_limit, activities, release) VALUES
    (691, 30, '{"manufacturing":{"products":[{"type_id":587,"quantity":1}]}}', '1'),
    (692, 30, '{"manufacturing":{"products":[{"type_id":"abc","quantity":1}]}}', '1'),
    (46209, 30, '{"reaction":{"products":[{"type_id":16679,"quantity":3000}]}}', '1');
INSERT INTO industry_reads (name, answer_id, row_count, read_at) VALUES ('prices', 5, 5, now());
INSERT INTO eve_prices (answer_id, type_id, average_price, adjusted_price) VALUES
    (5, 34, 5.01, 5), (5, 587, 306554.15, 1), (5, 691, 10000000, 1), (5, 999, 20000000000000, 1), (5, 3465, NULL, 1),
    (4, 34, 999, 1), (4, 46209, 7, 1);
WITH a AS (INSERT INTO users DEFAULT VALUES RETURNING id), b AS (INSERT INTO users DEFAULT VALUES RETURNING id)
SELECT (SELECT id FROM a) AS ann, (SELECT id FROM b) AS bob \gset
INSERT INTO characters (character_id, user_id, owner_hash, name) VALUES
    (90000001, :ann, 'a', 'Ann Bee'), (90000003, :ann, 'c', 'Ann Sea'), (90000002, :bob, 'b', 'Bob Sea');
INSERT INTO character_inventory (character_id, shown, latest, shown_at) VALUES
    (90000001, 1, 1, now()), (90000003, 1, 1, now()), (90000002, 1, 1, now());
INSERT INTO character_item_rows (character_id, read, first_id, type_id, type_name, group_name, place, place_id, system_name,
    deeper, runs, material_efficiency, time_efficiency, in_job, quantity, stacks, words) VALUES
    (90000001, 1, 1, 34, 'Tritanium', 'Mineral', 1, 60003760, NULL, false, NULL, NULL, NULL, false, 1000, 1, 'tritanium'),
    (90000001, 1, 2, 587, 'Rifter', 'Frigate', 1, 60003760, NULL, false, NULL, NULL, NULL, false, 2, 2, 'rifter'),
    (90000001, 1, 3, 691, 'Rifter Blueprint', 'Frigate Blueprint', 1, 60003760, NULL, false, -1, 10, 20, false, 1, 1, 'rifter blueprint'),
    (90000001, 1, 4, 691, 'Rifter Blueprint', 'Frigate Blueprint', 1, 60003760, NULL, false, 5, 2, 4, true, 1, 1, 'rifter blueprint'),
    (90000001, 1, 5, 46209, 'Fullerides Reaction Formula', 'Formula', 2, 30000142, 'Jita', false, -1, 0, 0, false, 1, 1, 'fullerides reaction formula'),
    (90000001, 1, 6, 999, NULL, NULL, 2, 30000142, 'Jita', false, NULL, NULL, NULL, false, 1, 1, ''),
    (90000001, 1, 7, 692, 'Odd Blueprint', 'Frigate Blueprint', 2, 30000142, 'Jita', false, -1, 5, 20, false, 3, 3, 'odd blueprint'),
    (90000003, 1, 1, 34, 'Tritanium', 'Mineral', 2, 30000142, 'Jita', false, NULL, NULL, NULL, false, 10, 1, 'tritanium'),
    (90000002, 1, 1, 34, 'Tritanium', 'Mineral', 1, 60003760, NULL, false, NULL, NULL, NULL, false, 7, 1, 'tritanium');
SELECT '-- blueprints by what they make: type, runs, product, its name, unit cents, matched';
EXECUTE inventory_rows(:ann, 0, '', '', '', '', '', 1, 3, 0);
SELECT '-- originals with research left';
EXECUTE inventory_rows(:ann, 0, '', '', '', '', '', 4, 3, 0);
SELECT '-- the sums of everything of Ann';
EXECUTE inventory_sums(:ann, 0, '', '', '', '', '', 0);
SELECT '-- of a search, and of Ann Sea alone';
EXECUTE inventory_sums(:ann, 0, 'trit', '', '', '', '', 0);
EXECUTE inventory_sums(:ann, 90000003, '', '', '', '', '', 0);
SELECT '-- Bob, and a person with nothing shown';
EXECUTE inventory_sums(:bob, 0, '', '', '', '', '', 0);
EXECUTE inventory_sums(0, 0, '', '', '', '', '', 0);
SELECT '-- My characters: each character''s items, none without a read shown';
INSERT INTO characters (character_id, user_id, owner_hash, name) VALUES (90000004, :ann, 'd', 'Ann Tee');
EXECUTE my_characters_list(:ann, 0);
SELECT '-- 100,000 rows of one character: each statement within a second, without statistics';
WITH c AS (INSERT INTO users DEFAULT VALUES RETURNING id) SELECT id AS cid FROM c \gset
INSERT INTO characters (character_id, user_id, owner_hash, name) VALUES (90000005, :cid, 'e', 'Cid');
INSERT INTO character_inventory (character_id, shown, latest, shown_at) VALUES (90000005, 1, 1, now());
INSERT INTO eve_prices (answer_id, type_id, average_price, adjusted_price)
SELECT 5, n, n * 1.25, 1 FROM generate_series(100000, 150000) n;
INSERT INTO character_item_rows (character_id, read, first_id, type_id, type_name, group_name, place, place_id,
    deeper, runs, material_efficiency, time_efficiency, in_job, quantity, stacks, words)
SELECT 90000005, 1, n, 100000 + n % 50000, 'Type ' || n, 'Group', 1, 60000000 + n % 300, false,
    CASE WHEN n % 10 = 0 THEN -1 END, CASE WHEN n % 10 = 0 THEN 3 END, CASE WHEN n % 10 = 0 THEN 4 END, false,
    2147483647, 1, 'type ' || n FROM generate_series(1, 100000) n;
SET statement_timeout = '1s';
EXECUTE inventory_rows(:cid, 0, '', '', '', '', '', 0, 0, 0) \g /dev/null
EXECUTE inventory_rows(:cid, 0, '', '', '', '', '', 1, 3, 99500) \g /dev/null
EXECUTE inventory_sums(:cid, 0, 'type', '', '', '', '', 0) \g /dev/null
EXECUTE my_characters_list(:cid, 0) \g /dev/null
RESET statement_timeout;
SELECT '-- the most of an item at the highest price counted, three times, and one past it';
WITH d AS (INSERT INTO users DEFAULT VALUES RETURNING id) SELECT id AS dee FROM d \gset
INSERT INTO characters (character_id, user_id, owner_hash, name) VALUES (90000006, :dee, 'f', 'Dee');
INSERT INTO character_inventory (character_id, shown, latest, shown_at) VALUES (90000006, 1, 1, now());
INSERT INTO eve_prices (answer_id, type_id, average_price, adjusted_price) VALUES (5, 200001, 9999999999999.99, 1), (5, 200002, 10000000000000, 1);
INSERT INTO character_item_rows (character_id, read, first_id, type_id, place, place_id, deeper, in_job, quantity, stacks, words)
SELECT 90000006, 1, n, CASE WHEN n = 4 THEN 200002 ELSE 200001 END, 1, 60003760, false, false, 2147483647, 1, '' FROM generate_series(1, 4) n;
EXECUTE inventory_sums(:dee, 0, '', '', '', '', '', 0);
EXECUTE my_characters_list(:dee, 0);
SQL
} > "$work/check.sql"

# shellcheck disable=SC2086 # $PSQL is a command line, split into its words.
$psql -X -q -A -t -v ON_ERROR_STOP=1 < "$work/check.sql" > "$work/out.txt"
# Only the columns these checks are about: of a page row, the type, runs, product, its
# name, unit cents and the count; of My characters, the character and its items' worth.
awk -F'|' 'NF == 22 { print $1 "|" $13 "|" $19 "|" $20 "|" $21 "|" $22; next }
    NF > 40 { print $1 "|" $NF; next } { print }' "$work/out.txt" > "$work/got.txt"

cat > "$work/want.txt" <<'WANT'
-- blueprints by what they make: type, runs, product, its name, unit cents, matched
46209|-1|16679|Fullerides||4
691|-1|587|Rifter|1000000000|4
691|5|587|Rifter||4
692|-1|0|||4
-- originals with research left
692|-1|0|||1
-- the sums of everything of Ann
0|0||1061816840|3|1|5|1|3
1|90000001||1061811830|3|1|5|1|3
1|90000003||5010|0|0|0|0|0
2|0|Station 60003760|1061811830|0|1|1|1|0
2|0|Jita|5010|3|0|4|0|3
-- of a search, and of Ann Sea alone
0|0||506010|0|0|0|0|0
1|90000001||501000|0|0|0|0|0
1|90000003||5010|0|0|0|0|0
2|0|Station 60003760|501000|0|0|0|0|0
2|0|Jita|5010|0|0|0|0|0
0|0||5010|0|0|0|0|0
1|90000003||5010|0|0|0|0|0
2|0|Jita|5010|0|0|0|0|0
-- Bob, and a person with nothing shown
0|0||3507|0|0|0|0|0
1|90000002||3507|0|0|0|0|0
2|0|Station 60003760|3507|0|0|0|0|0
0|0||0|0|0|0|0|0
-- My characters: each character's items, none without a read shown
90000001|1061811830
90000003|5010
90000004|
-- 100,000 rows of one character: each statement within a second, without statistics
-- the most of an item at the highest price counted, three times, and one past it
0|0||6442450940999993557549059|1|0|0|0|0
1|90000006||6442450940999993557549059|1|0|0|0|0
2|0|Station 60003760|6442450940999993557549059|1|0|0|0|0
90000006|6442450940999993557549059
WANT

if ! diff -u "$work/want.txt" "$work/got.txt"; then
    echo "The blueprint and value statements read back something else than they should." >&2
    exit 1
fi
echo "The blueprint and value statements read back as they should."
