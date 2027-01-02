-- Fills an empty database, at the newest schema, to the size the app is meant for: 25,000
-- people and 75,000 characters (twenty people with 50 each), skills, a queue and state for
-- a third of the characters, and every other table in proportion. Every name, ID, token
-- and address is made up: the IDs sit in ranges EVE uses, the sealed bytes are zeros and
-- no key opens them. tools/speed_plans.zig prints a check after it that fails on any table
-- left without rows, unless that table is on its list with a reason.
--
-- Usage: psql -v ON_ERROR_STOP=1 -f tools/speed_seed.sql (after the schema).

BEGIN;

-- People first, without mains: a main names one of the person's own characters.
INSERT INTO users (id, created_at, timezone, availability, last_login_at, last_checkin_at, checkins_day, checkins)
OVERRIDING SYSTEM VALUE
SELECT u,
    now() - (u % 900) * interval '1 day',
    CASE WHEN u % 3 = 0 THEN 'Europe/London' WHEN u % 3 = 1 THEN 'America/New_York' END,
    CASE WHEN u % 5 = 0 THEN 'd 1800-2200' END,
    CASE WHEN u % 10 <> 0 THEN now() - (u % 120) * interval '1 day' END,
    CASE WHEN u % 50 = 0 THEN now() - (u % 40) * interval '1 day' END,
    CASE WHEN u % 50 = 0 THEN current_date END,
    CASE WHEN u % 50 = 0 THEN 1 ELSE 0 END
FROM generate_series(1, 25000) AS u;
SELECT setval(pg_get_serial_sequence('users', 'id'), 25000);

-- 1,000 on leave, each for two weeks.
UPDATE users SET leave_start = now() - interval '3 days', leave_end = now() + interval '11 days',
    leave_note = 'Away for a while'
WHERE id % 25 = 0;

-- Characters 1 to 1,000 belong to people 1 to 20, fifty each; the other 74,000 go round
-- people 21 to 25,000, two or three each.
INSERT INTO characters (character_id, user_id, owner_hash, name, label, corporation_id, alliance_id,
    affiliation_changed_at, affiliation_due_at)
SELECT 90000000 + c,
    CASE WHEN c <= 1000 THEN 1 + (c - 1) / 50 ELSE 21 + (c - 1001) % 24980 END,
    'owner-' || c,
    'Pilot ' || c,
    CASE WHEN c % 7 = 0 THEN 'alt ' || (c % 13) END,
    98000000 + c % 500,
    CASE WHEN c % 4 <> 0 THEN 99000000 + c % 50 END,
    now() - (c % 300) * interval '1 day',
    now() + (c % 86400) * interval '1 second'
FROM generate_series(1, 75000) AS c;

UPDATE users AS u SET main_character_id = first.character_id
FROM (SELECT user_id, min(character_id) AS character_id FROM characters GROUP BY user_id) AS first
WHERE first.user_id = u.id;

-- Both features ticked by two people in three, the first by everyone else but one in ten.
INSERT INTO user_features (user_id, feature)
SELECT u, f FROM generate_series(1, 25000) AS u, generate_series(1, 2) AS f
WHERE (u % 3 <> 0) OR (f = 1 AND u % 10 <> 0);

-- Time in game: the tick above made each sharer's row; most have a stretch of hours
-- within the last month, half of them of two hours or more.
UPDATE user_time_in_game SET since_at = now() - interval '60 days',
    stretch_start = now() - (user_id % 30) * interval '1 day' - interval '150 minutes',
    stretch_end = now() - (user_id % 30) * interval '1 day',
    hour_end = now() - (user_id % 30) * interval '1 day',
    two_hours_end = CASE WHEN user_id % 2 = 0 THEN now() - (user_id % 30) * interval '1 day' END
WHERE user_id % 7 <> 0;

-- A token for every character, under one made-up key.
INSERT INTO esi_tokens (character_id, version, key_id, nonce, tag, ciphertext, scopes)
SELECT 90000000 + c, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'),
    decode(repeat('00', 300), 'hex'), 63
FROM generate_series(1, 75000) AS c;

-- Skills (50 each), a queue (10 each) and state for every third character.
INSERT INTO character_skills (character_id, skill_id, trained_level, active_level, skill_points)
SELECT 90000000 + c, 3300 + s, s % 6, s % 6, s * 1000
FROM generate_series(3, 75000, 3) AS c, generate_series(1, 50) AS s;

INSERT INTO character_queue (character_id, position, skill_id, level, starts_at, finishes_at)
SELECT 90000000 + c, p, 3400 + p, 1 + p % 5, now() + p * interval '1 day', now() + (p + 1) * interval '1 day'
FROM generate_series(3, 75000, 3) AS c, generate_series(0, 9) AS p;

-- Attributes for every third character, and a training plan of 30 levels for every
-- ninth.
INSERT INTO character_attributes (character_id, charisma, intelligence, memory, perception, willpower)
SELECT 90000000 + c, 17, 27, 21, 20, 19 FROM generate_series(3, 75000, 3) AS c;
INSERT INTO training_plans (character_id, skill_id, level, goal_type_id, goal_kind)
SELECT 90000000 + c, 3350 + l / 5, 1 + l % 5, 587, 1 FROM generate_series(9, 75000, 9) AS c, generate_series(0, 29) AS l;

INSERT INTO character_state (character_id, total_sp, unallocated_sp, system_id, station_id, ship_type_id,
    ship_name, wallet_cents)
SELECT 90000000 + c, 50000000 + c, c % 1000, 30000000 + c % 5000, 60000000 + c % 400, 580 + c % 100,
    'Ship ' || c, c * 100
FROM generate_series(3, 75000, 3) AS c;

INSERT INTO character_online (character_id, seen_at, due_at)
SELECT 90000000 + c, now() - (c % 60) * interval '1 day', now() + (c % 86400) * interval '1 second'
FROM generate_series(3, 75000, 3) AS c
ON CONFLICT (character_id) DO UPDATE SET seen_at = EXCLUDED.seen_at, due_at = EXCLUDED.due_at;

-- What ESI last answered: every route but the journal, for every third character.
INSERT INTO esi_reads (route, subject, page, etag, expires_at, last_modified, pages, read_at)
SELECT r, 90000000 + c, 0, '"etag-' || c || '"', now() + (c % 3600) * interval '1 second', now(), 1, now()
FROM generate_series(3, 75000, 3) AS c, generate_series(0, 5) AS r
ON CONFLICT (route, subject, page) DO NOTHING;

-- Names for every ID the characters hold, a few already due.
INSERT INTO eve_names (id, category, name, read_at, due_at)
SELECT id, category, category || ' ' || id, now(), now() + (id % 30) * interval '1 day' - interval '2 days'
FROM (
    SELECT 98000000 + n AS id, 'corporation' AS category FROM generate_series(0, 499) AS n
    UNION ALL SELECT 99000000 + n, 'alliance' FROM generate_series(0, 49) AS n
    UNION ALL SELECT 3300 + n, 'inventory_type' FROM generate_series(1, 50) AS n
    UNION ALL SELECT 3400 + n, 'inventory_type' FROM generate_series(0, 9) AS n
    UNION ALL SELECT 580 + n, 'inventory_type' FROM generate_series(0, 99) AS n
    UNION ALL SELECT 30000000 + n, 'solar_system' FROM generate_series(0, 4999) AS n
    UNION ALL SELECT 60000000 + n, 'station' FROM generate_series(0, 399) AS n
) AS ids
ON CONFLICT (id) DO NOTHING;

-- 200 groups; everyone in three, and one person in five asking to join a fourth.
INSERT INTO groups (id, name, description, kind) OVERRIDING SYSTEM VALUE
SELECT g, 'Group ' || g, 'A made-up group',
    CASE WHEN g % 3 = 0 THEN 'open' WHEN g % 3 = 1 THEN 'request' ELSE 'hidden' END
FROM generate_series(1, 200) AS g;
SELECT setval(pg_get_serial_sequence('groups', 'id'), 200);

INSERT INTO group_members (group_id, user_id, leader)
SELECT 1 + (u + o) % 200, u, u % 100 = o
FROM generate_series(1, 25000) AS u, (VALUES (0), (7), (13)) AS offsets(o);

INSERT INTO group_requests (group_id, user_id, note)
SELECT 1 + (u + 100) % 200, u, 'Please'
FROM generate_series(5, 25000, 5) AS u;

-- A confirmed address for half the people, a pending one for one in twenty.
INSERT INTO contact_addresses (user_id, confirmed_version, confirmed_key_id, confirmed_nonce, confirmed_tag,
    confirmed_ciphertext, confirmations_day, confirmations, leadership, alerts)
SELECT u, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode(repeat('00', 40), 'hex'),
    current_date, 1, u % 4 = 0, u % 8 = 0
FROM generate_series(2, 25000, 2) AS u;

INSERT INTO contact_addresses (user_id, pending_version, pending_key_id, pending_nonce, pending_tag,
    pending_ciphertext, pending_token_hash, pending_ends_at, confirmations_day, confirmations)
SELECT u, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode(repeat('00', 40), 'hex'),
    decode(repeat('00', 32), 'hex'), now() + interval '1 day', current_date, 1
FROM generate_series(1, 25000, 20) AS u;

-- Mail: a day's counts for one person in five, and a short queue that comes due over ten
-- hours: few are due when the plans are made, however long this file took to load.
INSERT INTO mail_days (day, user_id, count)
SELECT current_date - d, u, 1 FROM generate_series(10, 25000, 5) AS u, generate_series(0, 1) AS d;

INSERT INTO mail_queue (user_id, kind, next_try_at, version, key_id, nonce, tag, ciphertext, topic)
SELECT u, 1, now() + (u % 600) * interval '1 minute', 1, 1, decode(repeat('00', 24), 'hex'),
    decode(repeat('00', 16), 'hex'), decode(repeat('00', 400), 'hex'), u % 3
FROM generate_series(4, 25000, 25) AS u;

-- Ten audit entries a person.
INSERT INTO audit_log (at, actor_user_id, action, subject_user_id, detail)
SELECT now() - (u % 400) * interval '1 day' - e * interval '1 hour', 1 + (u + e) % 25000,
    CASE WHEN e % 2 = 0 THEN 'login' ELSE 'admin.inactive_view' END, u, 'entry ' || e
FROM generate_series(1, 25000) AS u, generate_series(1, 10) AS e;

-- EVE's static data, at its real size: it doesn't grow with people.
INSERT INTO sde_categories (id, name, release) SELECT n, 'Category ' || n, '1' FROM generate_series(1, 50) AS n;
INSERT INTO sde_groups (id, category_id, name, release)
SELECT n, 1 + n % 50, 'Group ' || n, '1' FROM generate_series(1, 1500) AS n;
INSERT INTO sde_types (id, group_id, name, published, volume, capacity, packaged_volume, release)
SELECT n, 1 + n % 1500, 'Type ' || n, n % 3 <> 0, n % 1000, 0, CASE WHEN n % 50 <> 0 THEN n % 500 END, '1'
FROM generate_series(1, 50000) AS n;
INSERT INTO sde_blueprints (id, max_production_limit, activities, release)
SELECT n, 30, jsonb_build_object('manufacturing', jsonb_build_object('time', 6000,
    'materials', '[{"type_id":34,"quantity":32000},{"type_id":35,"quantity":6000}]'::jsonb,
    'products', jsonb_build_array(jsonb_build_object('type_id', 1 + n % 50000, 'quantity', 1)),
    'skills', '[{"type_id":3380,"level":1}]'::jsonb)), '1'
FROM generate_series(1, 5200) AS n;
-- The largest chain a Build page draws ("build-tree" in tools/speed.zig): one product of
-- 30 parts and a raw material, each part of 16 raw materials, 512 different items in all,
-- as many as the planner takes. Nothing else makes any of them.
INSERT INTO sde_blueprints (id, max_production_limit, activities, release)
SELECT 45000 + n, 30, jsonb_build_object('manufacturing', jsonb_build_object('time', 3600,
    'materials', CASE WHEN n = 1
        THEN (SELECT jsonb_agg(jsonb_build_object('type_id', 14000 + p, 'quantity', 1000)) FROM generate_series(2, 31) AS p)
            || '[{"type_id":10600,"quantity":7}]'::jsonb
        ELSE (SELECT jsonb_agg(jsonb_build_object('type_id', 10000 + n * 16 + r, 'quantity', 1 + r)) FROM generate_series(0, 15) AS r) END,
    'products', jsonb_build_array(jsonb_build_object('type_id', 14000 + n, 'quantity', CASE WHEN n = 1 THEN 1 ELSE 10 END)),
    'skills', '[{"type_id":3380,"level":1}]'::jsonb)), '1'
FROM generate_series(1, 31) AS n;
UPDATE sde_types SET published = true WHERE id BETWEEN 45001 AND 45031;
-- Skills' dogma: 500 skills, each needing the one before at level 3.
INSERT INTO sde_skills (id, rank, primary_attribute, secondary_attribute, requires, release)
SELECT 3300 + n, 1 + n % 16, 165, 166, CASE WHEN n = 1 THEN '[]'::jsonb
    ELSE jsonb_build_array(jsonb_build_object('type_id', 3299 + n, 'level', 3)) END, '1'
FROM generate_series(1, 500) AS n;
INSERT INTO sde_schematics (id, name, cycle_time, types, release)
SELECT n, 'Schematic ' || n, 3600, '[{"type_id":1,"quantity":40,"input":true}]', '1' FROM generate_series(1, 70) AS n;
INSERT INTO sde_systems (id, name, security, release)
SELECT 30000000 + n, 'System ' || n, (n % 20) / 10.0 - 1, '1' FROM generate_series(1, 8500) AS n;
-- EVE's public prices and cost indexes, one whole answer each.
INSERT INTO eve_prices (answer_id, type_id, average_price, adjusted_price)
SELECT 1, n, CASE WHEN n % 7 <> 0 THEN n * 1.5 END, n * 1.25 FROM generate_series(1, 15000) AS n;
INSERT INTO eve_cost_indexes (answer_id, system_id, manufacturing, reaction)
SELECT 1, 30000000 + n, (n % 100) / 1000.0, CASE WHEN n % 3 = 0 THEN 0.01 END FROM generate_series(1, 5400) AS n;
INSERT INTO industry_reads (name, answer_id, etag, row_count, read_at)
VALUES ('prices', 1, '"p1"', 15000, now()), ('systems', 1, '"s1"', 5400, now());
INSERT INTO sde_tables (name, version, release, loaded_at)
VALUES ('types', 'v1', '1', now()), ('groups', 'v1', '1', now()), ('categories', 'v1', '1', now()),
    ('planetSchematics', 'v1', '1', now()), ('mapSolarSystems', 'v1', '1', now()), ('blueprints', 'v1', '1', now());

-- Inventory for 2,500 characters (people 21 to 2,520), 200 items each, a tenth of them
-- blueprints: one read shown, its rows and names, and the token's three scopes.
INSERT INTO user_features (user_id, feature)
SELECT DISTINCT user_id, 3 FROM characters WHERE character_id BETWEEN 90001001 AND 90003500;
UPDATE esi_tokens SET scopes = 511 WHERE character_id BETWEEN 90001001 AND 90003500;
INSERT INTO character_inventory (character_id, shown, latest, shown_at)
SELECT 90000000 + c, 1, 1, now() - (c % 60) * interval '1 minute' FROM generate_series(1001, 3500) AS c;
INSERT INTO character_items (character_id, read, item_id, type_id, quantity, location_id, flag, singleton)
SELECT 90000000 + c, 1, 1000000000000 + c * 1000 + i, 1 + (c + i) % 50000, 1 + i % 100,
    CASE WHEN i % 10 = 0 THEN 60000000 + c % 400 ELSE 1000000000000 + c * 1000 + i - i % 10 END,
    CASE WHEN i % 10 = 0 THEN 'Hangar' ELSE 'Cargo' END, i % 10 = 0
FROM generate_series(1001, 3500) AS c, generate_series(1, 180) AS i;
INSERT INTO character_blueprints (character_id, read, item_id, type_id, location_id, flag, runs,
    material_efficiency, time_efficiency)
SELECT 90000000 + c, 1, 1000000000000 + c * 1000 + 500 + b, 1 + (c + b) % 50000, 60000000 + c % 400, 'Hangar',
    CASE WHEN b % 2 = 0 THEN -1 ELSE b END, b % 11, (b % 11) * 2
FROM generate_series(1001, 3500) AS c, generate_series(1, 20) AS b;
INSERT INTO character_item_names (character_id, read, item_id, name)
SELECT 90000000 + c, 1, 1000000000000 + c * 1000 + i, 'Box ' || i
FROM generate_series(1001, 3500) AS c, generate_series(10, 180, 10) AS i;
INSERT INTO esi_reads (route, subject, page, expires_at, read_at)
SELECT 9, 90000000 + c, 0, now() + (c % 3600) * interval '1 second', now() FROM generate_series(1001, 3500) AS c;
-- The places of the items that hold others: their boxes, in a station's hangar. Only the
-- rows below are built from them, so they stay in a table of this session.
CREATE TEMPORARY TABLE character_item_places (character_id int8, read int8, item_id int8, place_id int8, flag text, steps int2,
    PRIMARY KEY (character_id, read, item_id));
INSERT INTO character_item_places (character_id, read, item_id, place_id, flag, steps)
SELECT 90000000 + c, 1, 1000000000000 + c * 1000 + i, 60000000 + c % 400, 'Hangar', 1
FROM generate_series(1001, 3500) AS c, generate_series(10, 180, 10) AS i;

-- One person with a large inventory: person 1's first 20 characters, 10,000 stacks each, a
-- tenth of them blueprints. A box in a station's hangar every 100 items holds 9 boxes, and
-- each box holds 9 items.
INSERT INTO user_features (user_id, feature) VALUES (1, 3);
UPDATE esi_tokens SET scopes = 511 WHERE character_id BETWEEN 90000001 AND 90000020;
INSERT INTO character_inventory (character_id, shown, latest, shown_at)
SELECT 90000000 + c, 1, 1, now() - c * interval '1 minute' FROM generate_series(1, 20) AS c;
INSERT INTO character_items (character_id, read, item_id, type_id, quantity, location_id, flag, singleton)
SELECT 90000000 + c, 1, 2000000000000 + c * 100000 + i, 1 + (c * 7 + i) % 50000, 1 + i % 1000,
    CASE WHEN i % 100 = 0 THEN 60000000 + (c + i / 100) % 400
        WHEN i % 10 = 0 THEN 2000000000000 + c * 100000 + i - i % 100
        ELSE 2000000000000 + c * 100000 + i - i % 10 END,
    CASE WHEN i % 100 = 0 THEN 'Hangar' ELSE 'Cargo' END, i % 10 = 0
FROM generate_series(1, 20) AS c, generate_series(0, 8999) AS i;
INSERT INTO character_blueprints (character_id, read, item_id, type_id, location_id, flag, runs,
    material_efficiency, time_efficiency)
SELECT 90000000 + c, 1, 2000000000000 + c * 100000 + 9000 + b, 1 + (c + b) % 50000,
    2000000000000 + c * 100000 + (b % 90) * 100 + 10, 'Cargo', CASE WHEN b % 2 = 0 THEN -1 ELSE b % 50 END, b % 11, (b % 11) * 2
FROM generate_series(1, 20) AS c, generate_series(0, 999) AS b;
INSERT INTO character_items (character_id, read, item_id, type_id, quantity, location_id, flag, singleton)
SELECT character_id, 1, item_id, type_id, CASE WHEN runs = -1 THEN -1 ELSE -2 END, location_id, flag, true
FROM character_blueprints WHERE character_id BETWEEN 90000001 AND 90000020;
INSERT INTO character_item_names (character_id, read, item_id, name)
SELECT 90000000 + c, 1, 2000000000000 + c * 100000 + i, 'Crate ' || i
FROM generate_series(1, 20) AS c, generate_series(0, 8999, 10) AS i;
INSERT INTO character_item_places (character_id, read, item_id, place_id, flag, steps)
SELECT 90000000 + c, 1, 2000000000000 + c * 100000 + i, 60000000 + (c + i / 100) % 400, 'Hangar',
    CASE WHEN i % 100 = 0 THEN 1 ELSE 2 END
FROM generate_series(1, 20) AS c, generate_series(0, 8999, 10) AS i;
INSERT INTO esi_reads (route, subject, page, expires_at, read_at)
SELECT 9, 90000000 + c, 0, now() + interval '1 hour', now() FROM generate_series(1, 20) AS c;

-- The page's rows, as the switch of each read groups them: here one row a stack.
INSERT INTO character_item_rows (character_id, read, first_id, type_id, type_name, group_name, own_name, place, place_id,
    system_name, holder_type, holder_type_name, holder_name, deeper, runs, material_efficiency, time_efficiency, in_job,
    quantity, stacks, words)
SELECT it.character_id, 1, it.item_id, it.type_id, 'Type ' || it.type_id, 'Group ' || (1 + it.type_id % 1500), own.name,
    1, CASE WHEN h.item_id IS NULL THEN it.location_id ELSE p.place_id END, NULL, h.type_id,
    CASE WHEN h.item_id IS NOT NULL THEN 'Type ' || h.type_id END, hn.name, coalesce(p.steps > 1, false),
    b.runs, b.material_efficiency, b.time_efficiency, false, greatest(it.quantity, 1), 1,
    lower(concat_ws(' ', 'Type ' || it.type_id, 'Group ' || (1 + it.type_id % 1500), own.name,
        CASE WHEN h.item_id IS NOT NULL THEN 'Type ' || h.type_id END, hn.name))
FROM character_items it
LEFT JOIN character_item_names own ON own.character_id = it.character_id AND own.read = 1 AND own.item_id = it.item_id
LEFT JOIN character_items h ON h.character_id = it.character_id AND h.read = 1 AND h.item_id = it.location_id
LEFT JOIN character_item_names hn ON hn.character_id = it.character_id AND hn.read = 1 AND hn.item_id = it.location_id
LEFT JOIN character_item_places p ON p.character_id = it.character_id AND p.read = 1 AND p.item_id = it.location_id
LEFT JOIN character_blueprints b ON b.character_id = it.character_id AND b.read = 1 AND b.item_id = it.item_id
WHERE it.read = 1 AND (h.item_id IS NOT NULL OR it.location_id BETWEEN 60000000 AND 63999999);

-- Player structures' names: each character with an inventory was answered about two, one
-- in five of them refused, asked over the last 40 days.
INSERT INTO character_structures (character_id, structure_id, name, system_id, asked_at)
SELECT 90000000 + c, 1035000000000 + (c * 2 + s) % 1000, CASE WHEN (c + s) % 5 <> 0 THEN 'Structure ' || (c * 2 + s) % 1000 END,
    CASE WHEN (c + s) % 5 <> 0 THEN 30000000 + c % 5000 END, now() - ((c + s) % 40) * interval '1 day'
FROM (SELECT generate_series(1, 20) UNION ALL SELECT generate_series(1001, 3500)) AS v(c), generate_series(0, 1) AS s;

-- Planets for 3,000 characters (90001001 to 90004000): six colonies each, a shown read,
-- each colony with twelve pins (two extractors, a storage holding three kinds, factories).
INSERT INTO user_features (user_id, feature)
SELECT DISTINCT user_id, 4 FROM characters WHERE character_id BETWEEN 90001001 AND 90004000;
UPDATE esi_tokens SET scopes = scopes | 512 WHERE character_id BETWEEN 90001001 AND 90004000;
INSERT INTO character_planets (character_id, shown, latest, shown_at)
SELECT 90000000 + c, 1, 1, now() - (c % 60) * interval '1 minute' FROM generate_series(1001, 4000) AS c;
INSERT INTO planet_colonies (character_id, read, planet_id, planet_type, system_id, level, last_update)
SELECT 90000000 + c, 1, 40000000 + c * 10 + k, (c + k) % 8, 30000000 + (c + k) % 8000, k % 6, now() - (c % 48) * interval '1 hour'
FROM generate_series(1001, 4000) AS c, generate_series(1, 6) AS k;
INSERT INTO planet_pins (character_id, read, planet_id, pin_id, type_id, schematic_id, last_cycle_start, product_type_id,
    cycle_s, qty_per_cycle, expiry_at)
SELECT 90000000 + c, 1, 40000000 + c * 10 + k, 1000000000 + (c * 10 + k) * 100 + p, 2400 + p,
    CASE WHEN p >= 4 THEN 65 + p END, CASE WHEN p >= 4 THEN now() - interval '20 minutes' END,
    CASE WHEN p < 2 THEN 2268 + p END, CASE WHEN p < 2 THEN 1800 END, CASE WHEN p < 2 THEN 5000 END,
    CASE WHEN p < 2 THEN now() + ((c * 6 + k) % 300) * interval '10 minutes' END
FROM generate_series(1001, 4000) AS c, generate_series(1, 6) AS k, generate_series(0, 11) AS p;
INSERT INTO planet_contents (character_id, read, planet_id, pin_id, type_id, amount)
SELECT 90000000 + c, 1, 40000000 + c * 10 + k, 1000000000 + (c * 10 + k) * 100 + 2, 2268 + t, 1000 * t
FROM generate_series(1001, 4000) AS c, generate_series(1, 6) AS k, generate_series(0, 2) AS t;
INSERT INTO esi_reads (route, subject, page, expires_at, read_at)
SELECT 15, 90000000 + c, 0, now() + (c % 600) * interval '1 second', now() FROM generate_series(1001, 4000) AS c;

-- Skill queue alerts turned on by one person in three (their watches come by the triggers),
-- spread over a day at both steps, and ten alerts for every watched character.
INSERT INTO alert_choices (user_id, kind) SELECT u, 1 FROM generate_series(3, 25000, 3) AS u;
UPDATE alert_watches SET due_at = now() + (character_id % 86400) * interval '1 second',
    step = character_id % 2, state = character_id % 3;
INSERT INTO alerts (user_id, character_id, kind, event, about_at, made_at)
SELECT c.user_id, w.character_id, 1, 1 + n % 2, now() - n * interval '1 day', now() - n * interval '2 days'
FROM alert_watches w JOIN characters c ON c.character_id = w.character_id, generate_series(1, 10) AS n;
UPDATE users SET alerts_seen_id = id * 10 WHERE id % 3 = 0;
-- Planet extractor alerts for the people with colonies (their watches come by the
-- triggers), spread over a day at both steps, each colony's state, and an alert for each
-- of a third of their colonies.
INSERT INTO alert_choices (user_id, kind)
SELECT DISTINCT user_id, 2 FROM characters WHERE character_id BETWEEN 90001001 AND 90004000;
UPDATE alert_watches SET due_at = now() + (character_id % 86400) * interval '1 second', step = character_id % 2, state = character_id % 3
WHERE kind = 2;
INSERT INTO planet_alert_states (character_id, planet_id, state)
SELECT w.character_id, pc.planet_id, pc.planet_id % 3 FROM alert_watches w
JOIN planet_colonies pc ON pc.character_id = w.character_id AND pc.read = 1 WHERE w.kind = 2;
INSERT INTO alerts (user_id, character_id, kind, event, about_at, about_id, made_at)
SELECT c.user_id, pc.character_id, 2, 1 + pc.planet_id % 2, now() - interval '1 hour', pc.planet_id, now() - interval '2 hours'
FROM planet_colonies pc JOIN characters c ON c.character_id = pc.character_id
JOIN alert_watches w ON w.character_id = pc.character_id AND w.kind = 2 WHERE pc.planet_id % 3 = 0;
-- Alerts by email for half of them, one alert in fifty marked, and a turn to come for one
-- person in six, spread over an hour.
UPDATE alert_choices SET email = true WHERE user_id % 2 = 0;
UPDATE alerts SET mailing = true WHERE id % 50 = 0 AND user_id % 2 = 0;
UPDATE users SET alert_marks = 1, alert_mail_due = now() + (id % 3600) * interval '1 second' WHERE id % 6 = 0;
-- Alerts to Discord for one person in nine of those, each with a webhook (sealed bytes
-- that never open), one alert in fifty of theirs marked, and a turn to come spread over
-- an hour; one person in ten without one lost a webhook once.
UPDATE alert_choices SET discord = true WHERE user_id % 9 = 0;
INSERT INTO alert_hooks (user_id, version, key_id, nonce, tag, ciphertext, due_at, marks)
SELECT u, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode(repeat('41', 40), 'hex'),
    now() + (u % 3600) * interval '1 second', 1
FROM generate_series(9, 25000, 9) AS u;
UPDATE alerts SET posting = true WHERE id % 50 = 0 AND user_id % 9 = 0;
UPDATE users SET alert_hook_lost_at = now() - interval '1 day' WHERE id % 10 = 0 AND id % 9 <> 0;

COMMIT;

ANALYZE;

-- Contracts for the same 3,000 characters: each one's own list of 40 contracts and its
-- corporation's of 200, with both alert kinds watched (their watches come by the
-- triggers), spread over the sweep's round at both steps, what each watch was told and
-- which list it noted, and an alert for each of a tenth of the contracts.
INSERT INTO user_features (user_id, feature)
SELECT DISTINCT user_id, 5 FROM characters WHERE character_id BETWEEN 90001001 AND 90004000;
UPDATE esi_tokens SET scopes = scopes | 3072 WHERE character_id BETWEEN 90001001 AND 90004000;
UPDATE characters SET corporation_id = 98000000 + character_id % 300 WHERE character_id BETWEEN 90001001 AND 90004000;
INSERT INTO contract_lists (corporation, owner_id, latest, shown, shown_at)
SELECT false, 90000000 + c, 1, 1, now() - (c % 15) * interval '1 minute' FROM generate_series(1001, 4000) AS c
UNION ALL SELECT true, 98000000 + k, 1, 1, now() - (k % 15) * interval '1 minute' FROM generate_series(0, 299) AS k;
INSERT INTO contracts (corporation, owner_id, contract_id, read, type, status, availability, issuer_id, issuer_corporation_id,
    for_corporation, assignee_id, acceptor_id, title, price_cents, reward_cents, collateral_cents, volume, days_to_complete,
    issued_at, expires_at, accepted_at, seen_at)
SELECT false, 90000000 + c, 100000000 + c * 100 + k, 1, 1 + k % 4, k % 10, k % 4, 90000000 + c, 98000000 + c % 300, false,
    CASE WHEN k % 2 = 0 THEN 90000000 + c ELSE 0 END, CASE WHEN k % 3 = 0 THEN 2112000000 + k ELSE 0 END, 'Seed ' || k,
    k * 100000, k * 1000, 0, k, k % 4, now() - interval '2 days', now() + (k % 30) * interval '1 day',
    CASE WHEN k % 3 = 0 THEN now() - interval '1 day' END, now() - (k % 45) * interval '1 day'
FROM generate_series(1001, 4000) AS c, generate_series(1, 40) AS k
UNION ALL
SELECT true, 98000000 + m, 200000000 + m * 1000 + k, 1, 1 + k % 4, k % 10, 2, 2112000000 + k, 98000000 + m, k % 2 = 0,
    CASE WHEN k % 2 = 1 THEN 98000000 + m ELSE 0 END, 0, 'Corp ' || k, k * 100000, k * 1000, 0, k, k % 4,
    now() - interval '2 days', now() + (k % 30) * interval '1 day', NULL, now() - (k % 45) * interval '1 day'
FROM generate_series(0, 299) AS m, generate_series(1, 200) AS k;
INSERT INTO esi_reads (route, subject, page, expires_at, read_at)
SELECT r, 90000000 + c, 0, now() + (c % 300) * interval '1 second', now() FROM generate_series(1001, 4000) AS c, (VALUES (17), (18)) AS v(r);
INSERT INTO alert_choices (user_id, kind)
SELECT DISTINCT user_id, k FROM characters, (VALUES (3), (4)) AS v(k) WHERE character_id BETWEEN 90001001 AND 90004000;
UPDATE alert_watches SET due_at = now() + (character_id % 900) * interval '1 second', step = character_id % 2, state = 0
WHERE kind IN (3, 4);
INSERT INTO contract_watch_lists (character_id, kind, owner_id)
SELECT w.character_id, w.kind, CASE WHEN w.kind = 3 THEN w.character_id ELSE c.corporation_id END FROM alert_watches w
JOIN characters c ON c.character_id = w.character_id WHERE w.kind IN (3, 4);
INSERT INTO contract_alert_states (character_id, kind, contract_id, told)
SELECT w.character_id, w.kind, ct.contract_id, 8 FROM alert_watches w JOIN characters c ON c.character_id = w.character_id
JOIN contracts ct ON ct.corporation = (w.kind = 4) AND ct.owner_id = CASE WHEN w.kind = 3 THEN w.character_id ELSE c.corporation_id END
WHERE w.kind IN (3, 4);
INSERT INTO alerts (user_id, character_id, kind, event, about_at, about_id, made_at)
SELECT c.user_id, ct.owner_id, 3, 3 + ct.contract_id % 7, NULL, ct.contract_id, now() - interval '2 hours'
FROM contracts ct JOIN characters c ON c.character_id = ct.owner_id
JOIN alert_watches w ON w.character_id = ct.owner_id AND w.kind = 3 WHERE NOT ct.corporation AND ct.contract_id % 10 = 0;

-- Corporation projects for the same 300 corporations, and lists of 2,700 more read by
-- characters not seeded here: 300 projects each of the 300, a third active
-- with an end soon or far, the rest ended up to 60 days ago, with the alert kind watched
-- (its watches come by the triggers), spread over the sweep's round at both steps, what
-- each watch was told and which corporation it noted, and an alert for a tenth of them.
INSERT INTO user_features (user_id, feature)
SELECT DISTINCT user_id, 6 FROM characters WHERE character_id BETWEEN 90001001 AND 90004000;
UPDATE esi_tokens SET scopes = scopes | 4096 WHERE character_id BETWEEN 90001001 AND 90004000;
INSERT INTO project_lists (corporation_id, latest, after, quiet, shown, shown_at, shown_quiet)
SELECT 98000000 + k, 1, 'seed' || k, false, 1, now() - (k % 15) * interval '1 minute', false FROM generate_series(0, 2999) AS k;
INSERT INTO projects (corporation_id, project_id, name, state, current, desired, reward_cents, remaining_cents, changed_at,
    ends_at, detail_at, ended_at, seen_at)
SELECT 98000000 + m, md5(m || '-' || k)::uuid, 'Project ' || k, CASE WHEN k % 3 = 0 THEN 1 ELSE 2 + k % 3 END, k * 10, 3000,
    k * 100000, k * 50000, now() - (k % 60) * interval '1 day',
    CASE WHEN k % 3 = 0 THEN now() + (k % 48) * interval '1 hour' END, CASE WHEN k % 6 = 0 THEN now() - interval '1 day' END,
    CASE WHEN k % 3 <> 0 THEN now() - (k % 60) * interval '1 day' END, now() - (k % 60) * interval '1 day'
FROM generate_series(0, 299) AS m, generate_series(1, 300) AS k;
INSERT INTO esi_reads (route, subject, page, expires_at, read_at)
SELECT 19, 90000000 + c, 0, now() + (c % 300) * interval '1 second', now() FROM generate_series(1001, 4000) AS c;
INSERT INTO alert_choices (user_id, kind)
SELECT DISTINCT user_id, 5 FROM characters WHERE character_id BETWEEN 90001001 AND 90004000;
UPDATE alert_watches SET due_at = now() + (character_id % 900) * interval '1 second', step = character_id % 2, state = 0
WHERE kind = 5;
INSERT INTO project_watch_lists (character_id, kind, corporation_id)
SELECT w.character_id, w.kind, c.corporation_id FROM alert_watches w JOIN characters c ON c.character_id = w.character_id WHERE w.kind = 5;
INSERT INTO project_alert_states (character_id, kind, project_number, told)
SELECT w.character_id, w.kind, p.number, 1024 FROM alert_watches w JOIN characters c ON c.character_id = w.character_id
JOIN projects p ON p.corporation_id = c.corporation_id WHERE w.kind = 5 AND p.number % 4 = 0;
INSERT INTO alerts (user_id, character_id, kind, event, about_at, about_id, made_at)
SELECT c.user_id, w.character_id, 5, 10 + p.number % 5, CASE WHEN p.number % 5 = 4 THEN p.ends_at END, p.number, now() - interval '2 hours'
FROM alert_watches w JOIN characters c ON c.character_id = w.character_id JOIN projects p ON p.corporation_id = c.corporation_id
WHERE w.kind = 5 AND p.number % 100 = 0;

-- Industry jobs for the same 3,000 characters: the most one read keeps, 64 each, of every
-- status, half running with an end soon or far and the rest done, with the alert kind
-- watched (its watches come by the triggers), spread over the sweep's round at both steps,
-- the jobs each watch was told of, when each last told, and an alert with its words for a
-- tenth of them.
INSERT INTO user_features (user_id, feature)
SELECT DISTINCT user_id, 7 FROM characters WHERE character_id BETWEEN 90001001 AND 90004000;
UPDATE esi_tokens SET scopes = scopes | 8192 WHERE character_id BETWEEN 90001001 AND 90004000;
INSERT INTO character_industry_jobs (character_id, job_id, activity, blueprint_type_id, product_type_id, runs, starts_at, ends_at, status)
SELECT 90000000 + c, c * 100 + k, 1 + k % 11, 691, CASE WHEN k % 4 <> 0 THEN 587 END, 1 + k, now() - interval '1 day',
    now() + (k - 32) * interval '10 minutes', CASE WHEN k % 9 = 0 THEN 3 WHEN k % 7 = 0 THEN 4 ELSE 0 END
FROM generate_series(1001, 4000) AS c, generate_series(1, 64) AS k;
INSERT INTO esi_reads (route, subject, page, expires_at, read_at)
SELECT 21, 90000000 + c, 0, now() + (c % 300) * interval '1 second', now() - (c % 1200) * interval '1 second' FROM generate_series(1001, 4000) AS c;
INSERT INTO alert_choices (user_id, kind)
SELECT DISTINCT user_id, 6 FROM characters WHERE character_id BETWEEN 90001001 AND 90004000;
UPDATE alert_watches SET due_at = now() + (character_id % 1200) * interval '1 second', step = character_id % 2, state = 0
WHERE kind = 6;
INSERT INTO industry_alert_marks (character_id, kind, told_at)
SELECT character_id, kind, CASE WHEN character_id % 3 = 0 THEN now() - (character_id % 3600) * interval '1 second' END
FROM alert_watches WHERE kind = 6;
INSERT INTO industry_alert_jobs (character_id, kind, job_id)
SELECT w.character_id, w.kind, j.job_id FROM alert_watches w JOIN character_industry_jobs j ON j.character_id = w.character_id
WHERE w.kind = 6 AND j.ends_at <= now() AND j.job_id % 2 = 0;
WITH made AS (INSERT INTO alerts (user_id, character_id, kind, event, about_at, made_at)
    SELECT c.user_id, w.character_id, 6, 15, now() - interval '3 hours', now() - interval '2 hours'
    FROM alert_watches w JOIN characters c ON c.character_id = w.character_id CROSS JOIN generate_series(1, 100)
    WHERE w.kind = 6 AND w.character_id % 10 = 0
    RETURNING id, character_id)
INSERT INTO industry_alert_words (alert_id, jobs, type_id, activity, runs)
SELECT id, 1 + character_id % 64, 587, 1 + character_id % 11, 10 FROM made;

-- Mercenary dens for the same 3,000 characters: the most one read keeps, 16 dens and 32
-- operations each, some reinforced, some disabled, some operations ended, a whole read and a
-- stopped one, with the alert kind watched (its watches come by the triggers), spread over
-- the sweep's round at both steps, the dens and operations each watch knows, and an alert
-- for a tenth of them.
INSERT INTO user_features (user_id, feature)
SELECT DISTINCT user_id, 8 FROM characters WHERE character_id BETWEEN 90001001 AND 90004000;
UPDATE esi_tokens SET scopes = scopes | 49152 WHERE character_id BETWEEN 90001001 AND 90004000;
INSERT INTO character_dens (character_id, den_id, planet_id, detail_at, type_id, state, infomorphs, anarchy, anarchy_level,
    development, development_level, reinforced_until)
SELECT 90000000 + c, 1046336000000 + c * 100 + d, 40000000 + d, now() - (d * 300) * interval '1 second', 587, CASE WHEN d % 5 = 0 THEN 3 ELSE 1 END,
    d * 10, d, d % 6, d * 2, d % 6, CASE WHEN d % 4 = 0 THEN now() + d * interval '1 hour' END
FROM generate_series(1001, 4000) AS c, generate_series(1, 16) AS d;
INSERT INTO character_den_operations (character_id, operation_id, den_id, detail_at, dungeon_type_id, expires_at, state)
SELECT 90000000 + c, ('00000000-0000-0000-' || lpad(c::text, 4, '0') || '-' || lpad(o::text, 12, '0'))::uuid, 1046336000000 + c * 100 + 1 + o % 16,
    now() - (o * 60) * interval '1 second', 1 + o, now() + o * interval '1 hour', 1 + o % 5
FROM generate_series(1001, 4000) AS c, generate_series(1, 32) AS o;
INSERT INTO character_den_reads (character_id, listed_at, read_at, failure, failed_at)
SELECT 90000000 + c, now() - (c % 3600) * interval '1 second', now() - (c % 900) * interval '1 second',
    CASE WHEN c % 10 = 0 THEN 2 END, CASE WHEN c % 10 = 0 THEN now() END
FROM generate_series(1001, 4000) AS c;
INSERT INTO esi_reads (route, subject, page, expires_at, read_at)
SELECT 24, 90000000 + c, 0, now() + (c % 300) * interval '1 second', now() - (c % 900) * interval '1 second' FROM generate_series(1001, 4000) AS c;
INSERT INTO alert_choices (user_id, kind)
SELECT DISTINCT user_id, 7 FROM characters WHERE character_id BETWEEN 90001001 AND 90004000;
UPDATE alert_watches SET due_at = now() + (character_id % 900) * interval '1 second', step = character_id % 2, state = 0
WHERE kind = 7;
INSERT INTO den_alert_marks (character_id, kind) SELECT character_id, kind FROM alert_watches WHERE kind = 7;
INSERT INTO den_alert_dens (character_id, kind, den_id, planet_id, reinforced_until, disabled)
SELECT w.character_id, w.kind, x.den_id, x.planet_id, x.reinforced_until, x.state = 3 FROM alert_watches w
JOIN character_dens x ON x.character_id = w.character_id WHERE w.kind = 7;
INSERT INTO den_alert_operations (character_id, kind, operation_id)
SELECT w.character_id, w.kind, o.operation_id FROM alert_watches w JOIN character_den_operations o ON o.character_id = w.character_id
WHERE w.kind = 7 AND o.state = 1;
INSERT INTO alerts (user_id, character_id, kind, event, about_at, about_id, made_at)
SELECT c.user_id, w.character_id, 7, 16 + w.character_id % 4, now() + interval '1 day', 40000001, now() - interval '2 hours'
FROM alert_watches w JOIN characters c ON c.character_id = w.character_id WHERE w.kind = 7 AND w.character_id % 10 = 0;

-- Fleet participation: 50 commanders, two fleets a day for two years, each with 200 of
-- the 25,000 people; a few asks waiting, claims and links of the last hour.
INSERT INTO fleet_commanders (user_id) SELECT u FROM generate_series(1, 50) AS u;
INSERT INTO fleet_records (fleet_id, name, recorded_at, recorded_by, unknown)
SELECT 7000000000 + n, 'Fleet ' || n, now() - n * interval '12 hours', 1 + n % 50, n % 20 FROM generate_series(1, 1460) AS n;
INSERT INTO fleet_members (record_id, user_id, recorded_at, characters)
SELECT r.id, 1 + (r.id * 97 + k * 125) % 25000, r.recorded_at, 1 + k % 3 FROM fleet_records r, generate_series(1, 200) AS k;
INSERT INTO fleet_claims (fleet_id, recorded_at) SELECT fleet_id, recorded_at FROM fleet_records ORDER BY recorded_at DESC LIMIT 2;
INSERT INTO fleet_links (record_id, key_hash, expires_at)
SELECT id, sha256(id::text::bytea), recorded_at + interval '20 minutes' FROM fleet_records ORDER BY recorded_at DESC LIMIT 2;
INSERT INTO fleet_asks (character_id, user_id, name, confirm, asked_at)
SELECT c.character_id, c.user_id, 'Fleet', false, now() FROM characters c WHERE c.user_id <= 20 AND c.character_id % 3 = 0;

-- Shopping lists: every person keeps two lists of 20 things each, so each of the load's
-- sessions reads lists of its own on /lists; every tenth person keeps a third of 40.
INSERT INTO shopping_lists (user_id, name) SELECT u, 'List ' || k FROM generate_series(1, 25000) AS u, generate_series(1, 2) AS k;
INSERT INTO shopping_lists (user_id, name) SELECT u, 'List 3' FROM generate_series(10, 25000, 10) AS u;
INSERT INTO shopping_things (list_id, type_id, quantity)
SELECT l.id, 34 + k, 1 + k * 100 FROM shopping_lists l, generate_series(1, 20) AS k;
INSERT INTO shopping_things (list_id, type_id, quantity)
SELECT l.id, 54 + k, 1 + k * 100 FROM shopping_lists l, generate_series(1, 20) AS k WHERE l.name = 'List 3';

-- Stockpiles: every person keeps one of 20 things anywhere, so each of the load's sessions
-- reads one of its own on /stockpiles; every tenth person a second in one place, counting
-- only their lowest character, with alerts on and a lower level on each thing.
INSERT INTO stockpiles (user_id, name) SELECT u, 'Doctrine' FROM generate_series(1, 25000) AS u;
INSERT INTO stockpiles (user_id, name, place_id, every, alerts)
SELECT u, 'Staging', 60003760, false, true FROM generate_series(10, 25000, 10) AS u;
INSERT INTO stockpile_characters (stockpile_id, character_id)
SELECT s.id, (SELECT min(c.character_id) FROM characters c WHERE c.user_id = s.user_id) FROM stockpiles s
WHERE NOT s.every AND EXISTS (SELECT 1 FROM characters c WHERE c.user_id = s.user_id);
INSERT INTO stockpile_things (stockpile_id, type_id, wanted)
SELECT s.id, 34 + k, 1000 + k * 100 FROM stockpiles s, generate_series(1, 20) AS k WHERE s.every;
INSERT INTO stockpile_things (stockpile_id, type_id, wanted, low)
SELECT s.id, 54 + k, 1000 + k * 100, 500 FROM stockpiles s, generate_series(1, 20) AS k WHERE NOT s.every;
-- Their alerts: the counted character watched for kind 8, spread over the judge's gap,
-- half the things told, half the stockpiles judged, and ten alerts each with their words.
INSERT INTO alert_watches (character_id, kind, due_at)
SELECT k.character_id, 8, now() + (k.character_id % 600) * interval '1 second' FROM stockpile_characters k
ON CONFLICT DO NOTHING;
UPDATE stockpile_things t SET told = true FROM stockpiles s WHERE s.id = t.stockpile_id AND s.alerts AND t.type_id % 2 = 0;
UPDATE stockpiles SET judged_at = now() - interval '1 hour' WHERE alerts AND id % 2 = 0;
WITH made AS (INSERT INTO alerts (user_id, character_id, kind, event, about_id, made_at)
    SELECT s.user_id, k.character_id, 8, 20, s.id, now() - interval '2 hours'
    FROM stockpiles s JOIN stockpile_characters k ON k.stockpile_id = s.id CROSS JOIN generate_series(1, 10)
    RETURNING id, about_id)
INSERT INTO stockpile_alert_words (alert_id, name, things, type_id, held, wanted)
SELECT id, 'Staging', 1 + about_id % 20, 56, 100, 1200 FROM made;
