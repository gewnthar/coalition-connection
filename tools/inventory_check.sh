#!/bin/sh
# Stores two people's inventory reads on a real Postgres through the app's own statements,
# switches to them, and checks what the inventory page reads back: containers four deep,
# a loop, asset safety, a ship in space, a structure, a blueprint in a job, stacks alike
# summed, and names in other alphabets; no query shows another person's item, a new read
# replaces the old one only once it is whole, and one of 20,000 stacks is switched to
# within the app's 5 seconds (src/esi/inventory_store.zig, migration
# 23, and src/users/inventory.zig); and the names of player structures, kept for each
# character and shown only to its own person (src/esi/structures_store.zig, migration 26).
#
# Usage: zig build groups-sql 2> groups.sql && sh tools/inventory_check.sh groups.sql
# $1 is what `zig build groups-sql` prints. psql connects as the PG* variables say, to an
# empty database it may change, of locale C.UTF-8, whose order the rows below are in; $PSQL
# replaces the plain `psql`.
set -eu

sql=$1
psql=${PSQL:-psql}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# shellcheck disable=SC2086 # $PSQL is a command line, split into its words.
grep -v '^PREPARE ' "$sql" | $psql -X -q -v ON_ERROR_STOP=1 > /dev/null

# The reads, then every query the page sends, in one session; only results are printed.
{
    grep '^PREPARE ' "$sql"
    cat <<'SQL'
INSERT INTO sde_categories (id, name, release) VALUES (6, 'Ship', '1'), (2, 'Celestial', '1'), (4, 'Material', '1'), (9, 'Blueprint', '1');
INSERT INTO sde_groups (id, category_id, name, release) VALUES (340, 2, 'Secure Cargo Container', '1'), (18, 4, 'Mineral', '1'),
    (25, 6, 'Frigate', '1'), (105, 9, 'Frigate Blueprint', '1');
INSERT INTO sde_types (id, group_id, name, published, volume, capacity, release) VALUES
    (3465, 340, 'Large Secure Container', true, 65, 300, '1'), (34, 18, 'Tritanium', true, 0.01, 0, '1'),
    (587, 25, 'Rifter', true, 27289, 140, '1'), (691, 105, 'Rifter Blueprint', true, 0.01, 0, '1');
INSERT INTO sde_systems (id, name, security, release) VALUES (30000142, 'Jita', 0.9, '1');
INSERT INTO eve_names (id, category, name, read_at, due_at) VALUES
    (60003760, 'station', 'Jita IV - Moon 4 - Caldari Navy Assembly Plant', now(), now() + interval '30 days');
WITH a AS (INSERT INTO users DEFAULT VALUES RETURNING id), b AS (INSERT INTO users DEFAULT VALUES RETURNING id)
SELECT (SELECT id FROM a) AS ann, (SELECT id FROM b) AS bob \gset
INSERT INTO characters (character_id, user_id, owner_hash, name) VALUES (90000001, :ann, 'a', 'Ann Bee'), (90000002, :bob, 'b', 'Bob Sea');
INSERT INTO esi_tokens (character_id, version, key_id, nonce, tag, ciphertext, scopes)
SELECT c, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode('00', 'hex'), 448 FROM (VALUES (90000001), (90000002)) AS v(c);
INSERT INTO user_features (user_id, feature) VALUES (:ann, 3), (:bob, 3);
EXECUTE inventory_begin(90000001, :ann) \gset
EXECUTE inventory_items(90000001, :ann, :latest,
    '1001,1002,1003,1004,1005,2001,2002,2003,3001,4001,4002,4003,5001,7001,7002,8001,1006,9100',
    '3465,3465,3465,3465,34,3465,3465,34,34,34,34,34,34,34,34,34,691,587',
    '1,1,1,1,100,1,1,7,3,1,2,1,4,5,6,1,-1,1',
    '60003760,1001,1002,1003,1004,2002,2001,2001,2004,9000000000001,9000000000001,9000000000001,1035466617946,60003760,60003760,30000142,1001,60003760',
    'Hangar,Unlocked,Unlocked,Unlocked,Unlocked,Hangar,Unlocked,Unlocked,AssetSafety,HiSlot0,Cargo,FleetHangar,Hangar,Hangar,Hangar,Hangar,Unlocked,Hangar',
    't,t,t,t,f,t,t,f,f,f,f,f,f,f,f,f,t,t');
EXECUTE inventory_blueprints(90000001, :ann, :latest, '1006,6001', '691,691', '1001,60003760', 'Unlocked,Hangar', '-1,10', '10,4', '20,8');
EXECUTE inventory_names(90000001, :ann, :latest, '1001,1002,9100', E'Ящик «один»\x1f箱\x1fRifter <b>');
-- Before the switch, nothing of this read is shown.
EXECUTE inventory_rows(:ann, 0, '', '', '', '', '', 0, 0, 0);
EXECUTE inventory_switch(90000001, :ann, :latest, 2000000000);
EXECUTE inventory_begin(90000002, :bob) \gset
EXECUTE inventory_items(90000002, :bob, :latest, '9001', '34', '50', '60003760', 'Hangar', 'f');
EXECUTE inventory_switch(90000002, :bob, :latest, 2000000000);
SELECT '-- every row of Ann';
EXECUTE inventory_rows(:ann, 0, '', '', '', '', '', 0, 0, 0);
SELECT '-- Bob''s character, asked for by Ann';
EXECUTE inventory_rows(:ann, 90000002, '', '', '', '', '', 0, 0, 0);
SELECT '-- a search in other alphabets and any case, by place, and copies';
EXECUTE inventory_rows(:ann, 0, 'ЯЩИК', 'blueprint', '', '', '', 0, 2, 0);
EXECUTE inventory_rows(:ann, 0, 'ящик', 'trit', '', '', '', 0, 2, 0);
EXECUTE inventory_rows(:ann, 0, 'caldari', 'ann', '', '', '', 1, 0, 0);
EXECUTE inventory_rows(:ann, 0, '', '', '', '', '', 3, 0, 0);
SELECT '-- the second page';
EXECUTE inventory_rows(:ann, 0, '', '', '', '', '', 0, 1, 10);
SELECT '-- characters';
EXECUTE inventory_who(:ann) \gset who_
SELECT :'who_character_id', :'who_name', :'who_scopes', :'who_exists';
SELECT '-- structures: Ann is given the name, Bob in the same one is refused and never sees it';
SELECT shown AS ann_read FROM character_inventory WHERE character_id = 90000001 \gset
EXECUTE inventory_begin(90000002, :bob) \gset
EXECUTE inventory_items(90000002, :bob, :latest, '9001,9002', '34,34', '50,7', '60003760,1035466617946', 'Hangar,Hangar', 'f,f');
EXECUTE inventory_switch(90000002, :bob, :latest, 2000000000);
SELECT :latest AS bob_read \gset
EXECUTE structures_wanted(90000001, :ann_read);
EXECUTE structures_wanted(90000002, :bob_read);
EXECUTE structures_keep(90000001, :ann, 1035466617946, 'Fort «Ann»', 30000142);
EXECUTE structures_keep(90000002, :bob, 1035466617946, '', 0);
SELECT '-- Ann''s second character there is asked nothing, and her page names it in both';
INSERT INTO characters (character_id, user_id, owner_hash, name) VALUES (90000003, :ann, 'c', 'Ann Too');
INSERT INTO esi_tokens (character_id, version, key_id, nonce, tag, ciphertext, scopes)
SELECT 90000003, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode('00', 'hex'), 448;
EXECUTE inventory_begin(90000003, :ann) \gset
EXECUTE inventory_items(90000003, :ann, :latest, '9301', '34', '9', '1035466617946', 'Deliveries', 'f');
EXECUTE inventory_switch(90000003, :ann, :latest, 2000000000);
EXECUTE structures_wanted(90000003, :latest);
EXECUTE structures_wanted(90000001, :ann_read);
EXECUTE structures_wanted(90000002, :bob_read);
EXECUTE inventory_rows(:ann, 0, 'FORT', '', '', '', '', 0, 2, 0);
EXECUTE inventory_rows(:bob, 0, '', '', '', '', '', 0, 2, 0);
EXECUTE inventory_rows(:bob, 0, 'fort', '', '', '', '', 0, 0, 0);
SELECT '-- a refusal is asked again after a week, a name after 30 days';
UPDATE character_structures SET asked_at = now() - interval '8 days';
EXECUTE structures_wanted(90000002, :bob_read);
EXECUTE structures_wanted(90000001, :ann_read);
UPDATE character_structures SET asked_at = now() - interval '31 days' WHERE character_id = 90000001;
EXECUTE structures_wanted(90000001, :ann_read);
SELECT '-- a token without the third scope keeps nothing';
UPDATE esi_tokens SET scopes = 192 WHERE character_id = 90000002;
EXECUTE structures_keep(90000002, :bob, 1035466617946, 'Fort', 30000142);
SELECT count(*) FROM character_structures WHERE character_id = 90000002 AND name IS NOT NULL;
UPDATE esi_tokens SET scopes = 448 WHERE character_id = 90000002;
SELECT '-- a new read that never switches leaves the old one shown';
EXECUTE inventory_begin(90000001, :ann) \gset
EXECUTE inventory_items(90000001, :ann, :latest, '1', '34', '1', '60003760', 'Hangar', 'f');
SELECT count(*) FROM character_item_rows WHERE character_id = 90000001 AND read = :latest;
EXECUTE inventory_rows(:ann, 0, '', '', '', '', '', 0, 0, 0) \g /dev/null
SELECT count(*) FROM (SELECT 1 FROM character_item_rows r JOIN character_inventory i ON i.character_id = r.character_id AND r.read = i.shown WHERE r.character_id = 90000001) x;
SELECT '-- 20,000 stacks in 200 containers in 40 structures, within the app''s 5 seconds';
EXECUTE inventory_begin(90000002, :bob) \gset
INSERT INTO character_items (character_id, read, item_id, type_id, quantity, location_id, flag, singleton)
SELECT 90000002, :latest, 100000 + n, CASE WHEN n <= 200 THEN 3465 ELSE 34 END, 1, CASE WHEN n <= 200 THEN 1035466600000 + n % 40 ELSE 100001 + n % 200 END,
    'Hangar', n <= 200 FROM generate_series(1, 20000) n;
SET statement_timeout = '5s';
EXECUTE inventory_switch(90000002, :bob, :latest, 2000000000);
RESET statement_timeout;
SELECT count(*), sum(stacks) FROM character_item_rows WHERE character_id = 90000002;
SELECT '-- its structures to name and its page, each within a second';
SET statement_timeout = '1s';
EXECUTE structures_wanted(90000002, :latest);
EXECUTE inventory_rows(:bob, 0, 'fort', '', '', '', '', 0, 2, 0);
RESET statement_timeout;
SELECT '-- the tick goes, and everything read with it';
DELETE FROM user_features WHERE user_id = :ann AND feature = 3;
SELECT (SELECT count(*) FROM character_item_rows WHERE character_id IN (90000001, 90000003))
    + (SELECT count(*) FROM character_structures WHERE character_id IN (90000001, 90000003));
SELECT count(*) FROM character_structures WHERE character_id = 90000002;
SQL
} > "$work/check.sql"

# shellcheck disable=SC2086
$psql -X -q -tA -F ' | ' -v ON_ERROR_STOP=1 < "$work/check.sql" > "$work/got.txt"

cat > "$work/want.txt" <<'WANT'
90000001
90000001
90000001
90000001
90000002
90000002
-- every row of Ann
3465 | Large Secure Container | Secure Cargo Container |  | 90000001 | 7 | 0 |  | 3465 | Large Secure Container |  | f |  |  |  | f | 2 | 2 | 0 |  |  | 15
3465 | Large Secure Container | Secure Cargo Container |  | 90000001 | 1 | 60003760 | Jita IV - Moon 4 - Caldari Navy Assembly Plant | 3465 | Large Secure Container | 箱 | t |  |  |  | f | 1 | 1 | 0 |  |  | 15
3465 | Large Secure Container | Secure Cargo Container |  | 90000001 | 1 | 60003760 | Jita IV - Moon 4 - Caldari Navy Assembly Plant | 3465 | Large Secure Container |  | t |  |  |  | f | 1 | 1 | 0 |  |  | 15
3465 | Large Secure Container | Secure Cargo Container | Ящик «один» | 90000001 | 1 | 60003760 | Jita IV - Moon 4 - Caldari Navy Assembly Plant | 0 |  |  | f |  |  |  | f | 1 | 1 | 0 |  |  | 15
3465 | Large Secure Container | Secure Cargo Container | 箱 | 90000001 | 1 | 60003760 | Jita IV - Moon 4 - Caldari Navy Assembly Plant | 3465 | Large Secure Container | Ящик «один» | f |  |  |  | f | 1 | 1 | 0 |  |  | 15
587 | Rifter | Frigate | Rifter <b> | 90000001 | 1 | 60003760 | Jita IV - Moon 4 - Caldari Navy Assembly Plant | 0 |  |  | f |  |  |  | f | 1 | 1 | 0 |  |  | 15
691 | Rifter Blueprint | Frigate Blueprint |  | 90000001 | 1 | 60003760 | Jita IV - Moon 4 - Caldari Navy Assembly Plant | 3465 | Large Secure Container | Ящик «один» | f | -1 | 10 | 20 | f | 1 | 1 | 0 |  |  | 15
691 | Rifter Blueprint | Frigate Blueprint |  | 90000001 | 1 | 60003760 | Jita IV - Moon 4 - Caldari Navy Assembly Plant | 0 |  |  | f | 10 | 4 | 8 | t | 1 | 1 | 0 |  |  | 15
34 | Tritanium | Mineral |  | 90000001 | 4 | 1035466617946 |  | 0 |  |  | f |  |  |  | f | 4 | 1 | 0 |  |  | 15
34 | Tritanium | Mineral |  | 90000001 | 7 | 0 |  | 3465 | Large Secure Container |  | f |  |  |  | f | 7 | 1 | 0 |  |  | 15
34 | Tritanium | Mineral |  | 90000001 | 3 | 0 |  | 0 |  |  | f |  |  |  | f | 3 | 1 | 0 |  |  | 15
34 | Tritanium | Mineral |  | 90000001 | 2 | 30000142 | Jita | 0 |  |  | f |  |  |  | f | 1 | 1 | 0 |  |  | 15
34 | Tritanium | Mineral |  | 90000001 | 1 | 60003760 | Jita IV - Moon 4 - Caldari Navy Assembly Plant | 3465 | Large Secure Container |  | t |  |  |  | f | 100 | 1 | 0 |  |  | 15
34 | Tritanium | Mineral |  | 90000001 | 1 | 60003760 | Jita IV - Moon 4 - Caldari Navy Assembly Plant | 0 |  |  | f |  |  |  | f | 11 | 2 | 0 |  |  | 15
34 | Tritanium | Mineral |  | 90000001 | 5 | 0 |  | 0 |  |  | f |  |  |  | f | 4 | 3 | 0 |  |  | 15
-- Bob's character, asked for by Ann
-- a search in other alphabets and any case, by place, and copies
691 | Rifter Blueprint | Frigate Blueprint |  | 90000001 | 1 | 60003760 | Jita IV - Moon 4 - Caldari Navy Assembly Plant | 3465 | Large Secure Container | Ящик «один» | f | -1 | 10 | 20 | f | 1 | 1 | 0 |  |  | 1
691 | Rifter Blueprint | Frigate Blueprint |  | 90000001 | 1 | 60003760 | Jita IV - Moon 4 - Caldari Navy Assembly Plant | 3465 | Large Secure Container | Ящик «один» | f | -1 | 10 | 20 | f | 1 | 1 | 0 |  |  | 2
691 | Rifter Blueprint | Frigate Blueprint |  | 90000001 | 1 | 60003760 | Jita IV - Moon 4 - Caldari Navy Assembly Plant | 0 |  |  | f | 10 | 4 | 8 | t | 1 | 1 | 0 |  |  | 2
691 | Rifter Blueprint | Frigate Blueprint |  | 90000001 | 1 | 60003760 | Jita IV - Moon 4 - Caldari Navy Assembly Plant | 0 |  |  | f | 10 | 4 | 8 | t | 1 | 1 | 0 |  |  | 1
-- the second page
34 | Tritanium | Mineral |  | 90000001 | 3 | 0 |  | 0 |  |  | f |  |  |  | f | 3 | 1 | 0 |  |  | 15
34 | Tritanium | Mineral |  | 90000001 | 2 | 30000142 | Jita | 0 |  |  | f |  |  |  | f | 1 | 1 | 0 |  |  | 15
34 | Tritanium | Mineral |  | 90000001 | 1 | 60003760 | Jita IV - Moon 4 - Caldari Navy Assembly Plant | 3465 | Large Secure Container |  | t |  |  |  | f | 100 | 1 | 0 |  |  | 15
34 | Tritanium | Mineral |  | 90000001 | 1 | 60003760 | Jita IV - Moon 4 - Caldari Navy Assembly Plant | 0 |  |  | f |  |  |  | f | 11 | 2 | 0 |  |  | 15
34 | Tritanium | Mineral |  | 90000001 | 5 | 0 |  | 0 |  |  | f |  |  |  | f | 4 | 3 | 0 |  |  | 15
-- characters
90000001 | Ann Bee | 448 | t
-- structures: Ann is given the name, Bob in the same one is refused and never sees it
90000002
90000002
1035466617946
1035466617946
90000001
90000002
-- Ann's second character there is asked nothing, and her page names it in both
90000003
90000003
34 | Tritanium | Mineral |  | 90000001 | 4 | 1035466617946 | Fort «Ann» | 0 |  |  | f |  |  |  | f | 4 | 1 | 0 |  |  | 2
34 | Tritanium | Mineral |  | 90000003 | 4 | 1035466617946 | Fort «Ann» | 0 |  |  | f |  |  |  | f | 9 | 1 | 0 |  |  | 2
34 | Tritanium | Mineral |  | 90000002 | 4 | 1035466617946 |  | 0 |  |  | f |  |  |  | f | 7 | 1 | 0 |  |  | 2
34 | Tritanium | Mineral |  | 90000002 | 1 | 60003760 | Jita IV - Moon 4 - Caldari Navy Assembly Plant | 0 |  |  | f |  |  |  | f | 50 | 1 | 0 |  |  | 2
-- a refusal is asked again after a week, a name after 30 days
1035466617946
1035466617946
-- a token without the third scope keeps nothing
0
-- a new read that never switches leaves the old one shown
90000001
0
15
-- 20,000 stacks in 200 containers in 40 structures, within the app's 5 seconds
90000002
80 | 20000
-- its structures to name and its page, each within a second
1035466600000
1035466600001
1035466600002
1035466600003
1035466600004
1035466600005
1035466600006
1035466600007
1035466600008
1035466600009
1035466600010
1035466600011
1035466600012
1035466600013
1035466600014
1035466600015
1035466600016
1035466600017
1035466600018
1035466600019
-- the tick goes, and everything read with it
0
1
WANT

if ! diff -u "$work/want.txt" "$work/got.txt"; then
    echo "The inventory statements read back something else than they should." >&2
    exit 1
fi
echo "The inventory statements store, switch and read back as they should."
