#!/bin/sh
# The Build page's statements on a real Postgres: the book's fill (its stamp, every
# recipe and every item) and what one person's page reads (characters, best blueprint,
# held materials, skills, solar system, the whole chain's blueprints and holdings, the
# blueprint's other activities and the one it is invented from, and skills' names),
# with two people who hold the same materials,
# and the person's reads timed with 100,000 stacks on tables without statistics.
#
# Usage: sh tools/industry_check.sh <file printed by zig build groups-sql>
# PSQL may name the psql command line (default psql).
set -eu

sql=$1
psql=${PSQL:-psql}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

grep -v '^PREPARE ' "$sql" | $psql -X -q -v ON_ERROR_STOP=1 > /dev/null

{
    grep '^PREPARE ' "$sql"
    cat <<'SQL'
INSERT INTO sde_groups (id, category_id, name, release) VALUES (18, 4, 'Mineral', '1'), (25, 6, 'Frigate', '1'), (105, 9, 'Frigate Blueprint', '1'),
    (429, 4, 'Composite', '1'), (1888, 9, 'Composite Reaction Formulas', '1'), (1042, 43, 'Basic Commodities - Tier 1', '1'), (1032, 42, 'Planet Solid - Raw Resource', '1');
INSERT INTO sde_types (id, group_id, name, published, volume, capacity, release, packaged_volume) VALUES
    (34, 18, 'Tritanium', true, 0.01, 0, '1', 0.01), (35, 18, 'Pyerite', true, 0.01, 0, '1', 0.01), (36, 18, 'Mexallon', true, 0.01, 0, '1', 0.01),
    (37, 18, 'Isogen', true, 0.01, 0, '1', 0.01), (587, 25, 'Rifter', true, 27289, 140, '1', 2500), (691, 105, 'Rifter Blueprint', true, 0.01, 0, '1', 0.01),
    (16679, 429, 'Fullerides', true, 0.15, 0, '1', 0.15), (46209, 1888, 'Fullerides Reaction Formula', true, 0.01, 0, '1', NULL),
    (16659, 429, 'Carbon Polymers', true, 0.2, 0, '1', NULL), (2393, 1042, 'Bacteria', true, 0.38, 0, '1', 0.38), (2073, 1032, 'Microorganisms', true, 0.01, 0, '1', 0.01),
    (999, 105, 'Unpublished Blueprint', false, 0.01, 0, '1', 0.01), (998, 25, 'Secret Frigate', true, 1, 0, '1', 1);
INSERT INTO sde_blueprints (id, max_production_limit, activities, release) VALUES
 (691, 30, '{"copying":{"time":4800,"materials":[],"products":[],"skills":[]},"manufacturing":{"time":6000,"materials":[{"type_id":34,"quantity":32000},{"type_id":35,"quantity":6000},{"type_id":36,"quantity":2500},{"type_id":37,"quantity":500}],"products":[{"type_id":587,"quantity":1}],"skills":[{"type_id":3380,"level":1}]},"invention":{"time":63900,"materials":[{"type_id":20172,"quantity":2}],"products":[{"type_id":11372,"quantity":1,"probability":3e-1}],"skills":[]}}', '1'),
 (46209, 1000, '{"reaction":{"time":10800,"materials":[{"type_id":4051,"quantity":5},{"type_id":16659,"quantity":100},{"type_id":16662,"quantity":100}],"products":[{"type_id":16679,"quantity":3000}],"skills":[{"type_id":45746,"level":3}]}}', '1'),
 (999, 1, '{"manufacturing":{"time":1,"materials":[{"type_id":34,"quantity":1}],"products":[{"type_id":998,"quantity":1}],"skills":[]}}', '1'),
 (700, 1, '{"manufacturing":{"time":1,"materials":[{"type_id":34,"quantity":1}],"products":[{"type_id":587,"quantity":1}],"skills":[]},"invention":{"time":1,"materials":[],"products":[{"type_id":11372,"quantity":5,"probability":5e-1}],"skills":[]}}', '1'),
 (998, 1, '{"research_time":{"time":1,"materials":[],"products":[],"skills":[{"type_id":3403,"level":1}]},"research_material":{"time":1,"materials":[],"products":[],"skills":[{"type_id":3409,"level":2}]},"invention":{"time":1,"materials":[{"type_id":20410,"quantity":8}],"products":[{"type_id":11372,"quantity":9,"probability":9e-1}],"skills":[{"type_id":3402,"level":1}]}}', '1');
INSERT INTO sde_types (id, group_id, name, published, volume, capacity, release, packaged_volume) VALUES (700, 105, 'Second Rifter Blueprint', true, 0.01, 0, '1', 0.01),
    (20172, 333, 'Datacore - Minmatar Starship Engineering', true, 0.1, 0, '1', 0.1);
INSERT INTO sde_schematics (id, name, cycle_time, types, release) VALUES (131, 'Bacteria', 1800, '[{"type_id":2073,"quantity":3000,"input":true},{"type_id":2393,"quantity":20,"input":false}]', '1');
INSERT INTO sde_tables (name, version, release, loaded_at) VALUES ('blueprints', 'v1', '1', '2026-12-25 00:00:00+00');
INSERT INTO industry_reads (name, answer_id, etag, row_count, read_at) VALUES ('prices', 7, NULL, 3, now());
INSERT INTO eve_prices (answer_id, type_id, average_price, adjusted_price) VALUES (7, 34, 5.12, 4.995), (7, 587, NULL, 400000.5), (6, 35, 9, 9), (7, 36, 1e20, 1);
INSERT INTO sde_systems (id, name, security, release) VALUES (30000142, 'Jita', 0.946, '1'), (30002053, 'Hek', 0.45, '1'), (30004759, '1DQ1-A', -0.38, '1');
INSERT INTO industry_reads (name, answer_id, etag, row_count, read_at) VALUES ('systems', 3, NULL, 2, now());
INSERT INTO eve_cost_indexes (answer_id, system_id, manufacturing, reaction) VALUES (3, 30000142, 0.0523, NULL), (2, 30002053, 0.9, 0.9), (3, 30004759, 0.1, 0.0125);
SELECT '-- the book';
EXECUTE book_stamp;
EXECUTE book_recipes;
EXECUTE book_items;
WITH a AS (INSERT INTO users DEFAULT VALUES RETURNING id), b AS (INSERT INTO users DEFAULT VALUES RETURNING id)
SELECT (SELECT id FROM a) AS ann, (SELECT id FROM b) AS bob \gset
INSERT INTO characters (character_id, user_id, owner_hash, name) VALUES (90000001, :ann, 'a', 'Ann Bee'), (90000003, :ann, 'c', 'Ann Two'),
    (90000002, :bob, 'b', 'Bob Sea');
INSERT INTO esi_tokens (character_id, version, key_id, nonce, tag, ciphertext, scopes)
SELECT c, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode('00', 'hex'), 511 FROM (VALUES (90000001), (90000002), (90000003)) AS v(c);
INSERT INTO user_features (user_id, feature) VALUES (:ann, 3), (:ann, 1), (:bob, 3);
EXECUTE inventory_begin(90000001, :ann) \gset
EXECUTE inventory_items(90000001, :ann, :latest, '1,2,3,4,5,6', '34,34,35,34,587,37', '1000,500,70,9,1,4', '60003760,1,60003760,5,60003760,60003760',
    'Hangar,Cargo,Hangar,HiSlot0,Hangar,Hangar', 'f,f,f,f,t,f');
EXECUTE inventory_blueprints(90000001, :ann, :latest, '10,11,12', '691,691,691', '60003760,60003760,60003760', 'Hangar,Hangar,Hangar', '-1,5,9', '8,10,10', '20,20,0');
EXECUTE inventory_switch(90000001, :ann, :latest, 2000000000) \g /dev/null
EXECUTE inventory_begin(90000002, :bob) \gset
EXECUTE inventory_items(90000002, :bob, :latest, '1', '34', '77', '60003760', 'Hangar', 'f');
EXECUTE inventory_blueprints(90000002, :bob, :latest, '10', '691', '60003760', 'Hangar', '-1', '10', '20');
EXECUTE inventory_switch(90000002, :bob, :latest, 2000000000) \g /dev/null
INSERT INTO character_skills (character_id, skill_id, trained_level, active_level, skill_points) VALUES
    (90000001, 3380, 4, 4, 1), (90000003, 3380, 1, 0, 1), (90000003, 45746, 3, 3, 1), (90000002, 3380, 5, 5, 1);
SELECT '-- Ann: her characters, her best blueprint, what she holds, her skills';
EXECUTE build_who(:ann);
EXECUTE build_best(:ann, 691);
EXECUTE build_held(:ann, '34,35,36,37');
EXECUTE build_skills(:ann, '3380,45746');
EXECUTE build_owned(:ann, '691,46209');
EXECUTE build_stock(:ann, '34,35,36,37,587,16679');
SELECT '-- Bob holds the same materials and sees only his own';
EXECUTE build_who(:bob);
EXECUTE build_best(:bob, 691);
EXECUTE build_held(:bob, '34,35,36,37');
EXECUTE build_skills(:bob, '3380,45746');
EXECUTE build_owned(:bob, '691,46209');
EXECUTE build_stock(:bob, '34,35,36,37,587,16679');
SELECT '-- the blueprint''s other activities; the invention that makes 11372, the lowest published';
EXECUTE build_activities(691);
EXECUTE build_activities(998);
EXECUTE build_activities(11372);
EXECUTE build_activities(46209);
SELECT '-- names by type, an unknown one left out';
EXECUTE build_names('587,34,5');
SELECT '-- systems in any case, an old index ignored';
EXECUTE build_system('JITA');
EXECUTE build_system('hek');
EXECUTE build_system('1dq1-a');
EXECUTE build_system('Nowhere');
SELECT '-- 100,000 stacks, each read within a second';
EXECUTE inventory_begin(90000003, :ann) \gset
INSERT INTO character_items (character_id, read, item_id, type_id, quantity, location_id, flag, singleton)
SELECT 90000003, :latest, 100000 + n, 34 + n % 4, 1, 60003760, CASE WHEN n % 10 = 0 THEN 'MedSlot1' ELSE 'Hangar' END, false
FROM generate_series(1, 100000) n;
INSERT INTO character_blueprints (character_id, read, item_id, type_id, location_id, flag, runs, material_efficiency, time_efficiency)
SELECT 90000003, :latest, 300000 + n, 691 + n % 50, 60003760, 'Hangar', 1, n % 11, 0 FROM generate_series(1, 5000) n;
EXECUTE inventory_switch(90000003, :ann, :latest, 2000000000) \g /dev/null
SET statement_timeout = '1s';
EXECUTE build_who(:ann);
EXECUTE build_best(:ann, 691);
EXECUTE build_held(:ann, '34,35,36,37');
EXECUTE build_skills(:ann, '3380,45746');
EXECUTE build_owned(:ann, '691,700,720,740,46209');
EXECUTE build_stock(:ann, '34,35,36,37,587,16679');
RESET statement_timeout;
SQL
} > "$work/check.sql"

# shellcheck disable=SC2086
$psql -X -q -tA -F ' | ' -v ON_ERROR_STOP=1 < "$work/check.sql" > "$work/got.txt"
cat > "$work/want.txt" <<'WANT'
-- the book
blueprints=v1@1798156800 | 7
587 | 691 | 0 | 1 | 6000 | 34:32000,35:6000,36:2500,37:500 | 3380:1
587 | 700 | 0 | 1 | 1 | 34:1 | 
2393 | 131 | 2 | 20 | 1800 | 2073:3000 | 
16679 | 46209 | 1 | 3000 | 10800 | 4051:5,16659:100,16662:100 | 45746:3
34 | Tritanium | 18 | Mineral | 10000 | 512 | 500
35 | Pyerite | 18 | Mineral | 10000 |  | 
36 | Mexallon | 18 | Mineral | 10000 |  | 100
37 | Isogen | 18 | Mineral | 10000 |  | 
587 | Rifter | 25 | Frigate | 2500000000 |  | 40000050
691 | Rifter Blueprint | 105 | Frigate Blueprint | 10000 |  | 
700 | Second Rifter Blueprint | 105 | Frigate Blueprint | 10000 |  | 
2073 | Microorganisms | 1032 | Planet Solid - Raw Resource | 10000 |  | 
2393 | Bacteria | 1042 | Basic Commodities - Tier 1 | 380000 |  | 
16659 | Carbon Polymers | 429 | Composite |  |  | 
16679 | Fullerides | 429 | Composite | 150000 |  | 
20172 | Datacore - Minmatar Starship Engineering | 333 |  | 100000 |  | 
46209 | Fullerides Reaction Formula | 1888 | Composite Reaction Formulas |  |  | 
90000001
90000001
90000002
90000002
-- Ann: her characters, her best blueprint, what she holds, her skills
90000001 | Ann Bee | t | t | t
90000003 | Ann Two | f | t | t
90000001 | 9 | 10
34 | 1500
35 | 70
37 | 4
90000001 | 3380 | 4
90000003 | 3380 | 0
90000003 | 45746 | 3
691 | 10
34 | 1500
35 | 70
37 | 4
587 | 1
-- Bob holds the same materials and sees only his own
90000002 | Bob Sea | t | t | f
90000002 | -1 | 10
34 | 77
90000002 | 3380 | 5
691 | 10
34 | 77
-- the blueprint's other activities; the invention that makes 11372, the lowest published
0 | 691 | 0 | 0 |  | 
3 | 691 | 0 | 0 | 20172:2 | 
1 | 998 | 0 | 0 |  | 3409:2
2 | 998 | 0 | 0 |  | 3403:1
3 | 998 | 0 | 0 | 20410:8 | 3402:1
4 | 691 | 300000 | 1 | 20172:2 | 
-- names by type, an unknown one left out
34 | Tritanium
587 | Rifter
-- systems in any case, an old index ignored
30000142 | Jita | 9 | 52300 | 
30002053 | Hek | 5 |  | 
30004759 | 1DQ1-A | -4 | 100000 | 12500
-- 100,000 stacks, each read within a second
90000001 | Ann Bee | t | t | t
90000003 | Ann Two | t | t | t
90000001 | 9 | 10
34 | 21500
35 | 25070
36 | 20000
37 | 25004
90000001 | 3380 | 4
90000003 | 3380 | 0
90000003 | 45746 | 3
691 | 10
700 | 10
720 | 10
740 | 10
34 | 21500
35 | 25070
36 | 20000
37 | 25004
587 | 1
WANT

if ! diff -u "$work/want.txt" "$work/got.txt"; then
    echo "The Build page's statements read back something else than they should." >&2
    exit 1
fi
echo "The Build page's statements read back as they should."
