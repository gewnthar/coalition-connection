#!/bin/sh
# Mercenary dens on a real Postgres, through the app's own statements (migration 33): a
# list stored whole and guarded by the token, both scopes, the tick and the person; the
# details due, ten at most, oldest first; the operations and the details due of those
# whose state may still change; a read marked whole or stopped; a den dropped only by a
# whole list (src/esi/dens_store.zig). Then the alerts (src/alerts/dens_watch.zig): a
# first judgment that only notes; a den reinforced, disabled or gone, and an operation
# available, each told once, with its words; a read not made lately or refused; and all
# of it forgotten with the tick. Last, each statement timed with every limit full.
#
# Usage: zig build groups-sql 2> groups.sql && sh tools/dens_check.sh groups.sql
# $1 is what `zig build groups-sql` prints. psql connects as the PG* variables say, to an
# empty database it may change (its people and alerts are numbered from 1); $PSQL replaces
# the plain `psql`.
set -eu

sql=$1
psql=${PSQL:-psql}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# shellcheck disable=SC2086 # $PSQL is a command line, split into its words.
grep -v '^PREPARE ' "$sql" | $psql -X -q -v ON_ERROR_STOP=1 > /dev/null

# shellcheck disable=SC2086 # $PSQL is a command line, split into its words.
{
    grep '^PREPARE ' "$sql"
    cat <<'SQL'
WITH a AS (INSERT INTO users DEFAULT VALUES RETURNING id), b AS (INSERT INTO users DEFAULT VALUES RETURNING id)
SELECT (SELECT id FROM a) AS ann, (SELECT id FROM b) AS bob \gset
INSERT INTO characters (character_id, user_id, owner_hash, name)
SELECT 90000000 + n, CASE WHEN n = 3 THEN :bob ELSE :ann END, 'h' || n, 'Pilot ' || n FROM generate_series(1, 3) n;
INSERT INTO esi_tokens (character_id, version, key_id, nonce, tag, ciphertext, scopes)
SELECT 90000000 + n, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode('00', 'hex'), 49152
FROM generate_series(1, 3) n;
INSERT INTO user_features (user_id, feature) VALUES (:ann, 8), (:bob, 8);
SELECT '-- never listed: the list is due';
EXECUTE dens_begin(90000001, :ann);
SELECT '-- a list stored whole; then not due for an hour';
EXECUTE dens_storelist(90000001, :ann, '1046336290101,1046336290102', '40009081,40009082');
SELECT den_id, planet_id, detail_at IS NULL FROM character_dens ORDER BY den_id;
EXECUTE dens_begin(90000001, :ann);
SELECT '-- another person, a token short of a scope, or no tick: nothing stored, no row';
EXECUTE dens_storelist(90000001, :bob, '1', '1');
UPDATE esi_tokens SET scopes = 16384 WHERE character_id = 90000003;
EXECUTE dens_storelist(90000003, :bob, '2', '2');
UPDATE esi_tokens SET scopes = 49152 WHERE character_id = 90000003;
DELETE FROM user_features WHERE user_id = :bob;
EXECUTE dens_storelist(90000003, :bob, '3', '3');
EXECUTE dens_begin(90000003, :bob);
INSERT INTO user_features (user_id, feature) VALUES (:bob, 8);
SELECT count(*) FROM character_dens;
SELECT '-- both details due; one stored, reinforced; then only the other';
EXECUTE dens_duedens(90000001, :ann);
EXECUTE dens_storeden(90000001, :ann, 1046336290101, 85230, 2, 100, 0, 1, 50, 3,
    extract(epoch FROM now() + interval '1 day')::int8);
SELECT den_id, type_id, state, infomorphs, anarchy_level, development, development_level, reinforced_until > now() FROM character_dens WHERE detail_at IS NOT NULL;
EXECUTE dens_duedens(90000001, :ann);
SELECT '-- an hour on, it is due again, after the one never read';
UPDATE character_dens SET detail_at = now() - interval '1 hour' WHERE den_id = 1046336290101;
EXECUTE dens_duedens(90000001, :ann);
SELECT '-- a den of another character is no detail of this one';
EXECUTE dens_storeden(90000001, :ann, 999, 1, 1, 1, 1, 1, 1, 1, NULL);
SELECT count(*) FROM character_dens WHERE den_id = 999 OR type_id = 1;
SELECT '-- the operations: both due, one stored available and one completed';
EXECUTE dens_storeoperations(90000001, :ann, '0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0,0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f1', '1046336290101,1046336290102');
EXECUTE dens_dueoperations(90000001, :ann);
EXECUTE dens_storeoperation(90000001, :ann, '0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0', 7, extract(epoch FROM now() + interval '2 days')::int8, 1);
EXECUTE dens_storeoperation(90000001, :ann, '0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f1', 8, extract(epoch FROM now() + interval '2 days')::int8, 3);
EXECUTE dens_dueoperations(90000001, :ann);
SELECT '-- five minutes on, the open one is due again; the completed one never';
UPDATE character_den_operations SET detail_at = now() - interval '5 minutes';
EXECUTE dens_dueoperations(90000001, :ann);
SELECT '-- the read marked whole, vouched in esi_reads; a stop notes its failure';
EXECUTE dens_switch(90000001, :ann, extract(epoch FROM now() + interval '5 minutes')::int8);
SELECT r.read_at IS NOT NULL, r.failure IS NULL, e.route, e.refused_at IS NULL FROM character_den_reads r JOIN esi_reads e ON e.subject = r.character_id;
EXECUTE dens_stop(90000001, :ann, 0, 1);
SELECT failure, failed_at IS NOT NULL, read_at IS NOT NULL FROM character_den_reads;
EXECUTE dens_switch(90000001, :ann, 0);
SELECT failure IS NULL FROM character_den_reads;
SELECT '-- an operation no longer listed goes';
EXECUTE dens_storeoperations(90000001, :ann, '0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0', '1046336290101');
SELECT operation_id, state FROM character_den_operations;
SELECT '-- Ann turns den alerts on: a watch for each of her characters';
EXECUTE alerts_choose(:ann, 128, 0, 0);
SELECT string_agg(character_id::text, ',' ORDER BY character_id) FROM alert_watches WHERE kind = 7;
SELECT '-- a first judgment waits while a den detail is unread, then only notes what is there';
UPDATE character_den_reads SET read_at = now();
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE kind = 7;
EXECUTE den_alerts_claim(0);
SELECT count(*) FROM den_alert_marks;
UPDATE character_dens SET detail_at = now(), state = 1, type_id = 85230, infomorphs = 0, anarchy = 0, anarchy_level = 0, development = 0,
    development_level = 0 WHERE detail_at IS NULL;
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE kind = 7;
EXECUTE den_alerts_claim(0);
SELECT character_id, step, round(extract(epoch FROM due_at - now()) / 60) FROM alert_watches WHERE kind = 7 ORDER BY character_id;
SELECT den_id, planet_id, reinforced_until IS NOT NULL, disabled FROM den_alert_dens ORDER BY den_id;
SELECT count(*) FROM den_alert_operations;
SELECT (SELECT count(*) FROM den_alert_marks), (SELECT count(*) FROM alerts);
SELECT '-- judged again: nothing new, nothing told';
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE kind = 7 AND character_id = 90000001;
EXECUTE den_alerts_claim(0);
SELECT count(*) FROM alerts;
SELECT '-- a new reinforcement, a den disabled and an operation available: each told once, with its words';
UPDATE character_dens SET reinforced_until = now() + interval '2 days' WHERE den_id = 1046336290101;
UPDATE character_dens SET detail_at = now(), state = 3, type_id = 85230,
    infomorphs = 0, anarchy = 0, anarchy_level = 0, development = 0, development_level = 0 WHERE den_id = 1046336290102;
INSERT INTO character_den_operations (character_id, operation_id, den_id, detail_at, dungeon_type_id, expires_at, state)
VALUES (90000001, '0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f2', 1046336290102, now(), 9, now() + interval '3 days', 1);
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE kind = 7 AND character_id = 90000001;
EXECUTE den_alerts_claim(0);
SELECT kind, event, about_id, round(extract(epoch FROM about_at - now()) / 86400) FROM alerts ORDER BY event;
EXECUTE notes_read(:ann) \g | cut -d'|' -f2,6,8,9
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE kind = 7 AND character_id = 90000001;
EXECUTE den_alerts_claim(0);
SELECT count(*) FROM alerts;
SELECT '-- running again, then disabled again: told again';
UPDATE character_dens SET state = 1 WHERE den_id = 1046336290102;
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE kind = 7 AND character_id = 90000001;
EXECUTE den_alerts_claim(0);
UPDATE character_dens SET state = 3 WHERE den_id = 1046336290102;
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE kind = 7 AND character_id = 90000001;
EXECUTE den_alerts_claim(0);
SELECT count(*) FILTER (WHERE event = 17) FROM alerts;
SELECT '-- a den a whole list no longer has: told gone once, with its planet';
EXECUTE dens_storelist(90000001, :ann, '1046336290101', '40009081');
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE kind = 7 AND character_id = 90000001;
EXECUTE den_alerts_claim(0);
SELECT event, about_id FROM alerts WHERE event = 18;
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE kind = 7 AND character_id = 90000001;
EXECUTE den_alerts_claim(0);
SELECT count(*), (SELECT string_agg(den_id::text, ',') FROM den_alert_dens) FROM alerts;
SELECT '-- a read not made lately: nothing judged, read again five minutes on; a refused one a day on';
UPDATE character_dens SET reinforced_until = now() + interval '3 days';
UPDATE character_den_reads SET read_at = now() - interval '1 hour';
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE kind = 7 AND character_id = 90000001;
EXECUTE den_alerts_claim(0);
SELECT count(*), (SELECT round(extract(epoch FROM due_at - now()) / 60) FROM alert_watches WHERE kind = 7 AND character_id = 90000001) FROM alerts;
UPDATE character_den_reads SET read_at = now();
UPDATE esi_reads SET refused_at = now() WHERE subject = 90000001;
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE kind = 7 AND character_id = 90000001;
EXECUTE den_alerts_claim(0);
SELECT count(*), (SELECT round(extract(epoch FROM due_at - now()) / 3600) FROM alert_watches WHERE kind = 7 AND character_id = 90000001) FROM alerts;
SELECT '-- a new grant clears the refusal; a claim takes due watches to step judge, ten minutes on';
UPDATE esi_tokens SET scopes = 49152 WHERE character_id = 90000001;
SELECT count(*) FROM esi_reads WHERE refused_at IS NOT NULL;
SELECT '-- and wakes the watch a refusal left a day on; a login with nothing refused leaves a watch as it is';
SELECT due_at <= now() FROM alert_watches WHERE kind = 7 AND character_id = 90000001;
UPDATE alert_watches SET due_at = now() + interval '3 hours' WHERE kind = 7 AND character_id = 90000001;
UPDATE esi_tokens SET scopes = 49152 WHERE character_id = 90000001;
SELECT due_at > now() + interval '2 hours' FROM alert_watches WHERE kind = 7 AND character_id = 90000001;
UPDATE alert_watches SET step = 0, due_at = now() - interval '1 second' WHERE kind = 7;
EXECUTE den_alerts_claim(5);
SELECT count(*) FROM alert_watches WHERE kind = 7 AND step = 1 AND due_at > now() + interval '9 minutes';
SELECT '-- unticking forgets the dens, the watches and their notes';
DELETE FROM user_features WHERE user_id = :ann AND feature = 8;
SELECT (SELECT count(*) FROM character_dens), (SELECT count(*) FROM character_den_operations), (SELECT count(*) FROM character_den_reads),
    (SELECT count(*) FROM esi_reads WHERE route = 24), (SELECT count(*) FROM alert_watches WHERE kind = 7), (SELECT count(*) FROM den_alert_dens),
    (SELECT count(*) FROM den_alert_marks);
SELECT '-- every limit full: 20,000 characters with 16 dens and 32 operations each, no statistics';
CREATE TEMP TABLE bulk AS WITH u AS (INSERT INTO users SELECT FROM generate_series(1, 20000) RETURNING id)
SELECT id, row_number() OVER (ORDER BY id) AS n FROM u;
SELECT id AS heavy FROM bulk WHERE n = 10000 \gset
INSERT INTO characters (character_id, user_id, owner_hash, name) SELECT 91000000 + n, id, 'x' || n, 'Bulk ' || n FROM bulk;
INSERT INTO user_features (user_id, feature) SELECT id, 8 FROM bulk;
INSERT INTO esi_tokens (character_id, version, key_id, nonce, tag, ciphertext, scopes)
SELECT 91000000 + n, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode('00', 'hex'), 49152 FROM bulk;
INSERT INTO character_dens (character_id, den_id, planet_id, detail_at, state, reinforced_until)
SELECT 91000000 + n, d, 40000000 + d, now() - interval '2 hours', 1, now() + interval '1 day' FROM bulk, generate_series(1, 16) d;
INSERT INTO character_den_operations (character_id, operation_id, den_id, detail_at, dungeon_type_id, expires_at, state)
SELECT 91000000 + n, ('00000000-0000-0000-0000-' || lpad(o::text, 12, '0'))::uuid, 1, now() - interval '1 hour', 1, now() + interval '1 day', 1
FROM bulk, generate_series(1, 32) o;
INSERT INTO character_den_reads (character_id, listed_at, read_at) SELECT 91000000 + n, now(), now() FROM bulk;
INSERT INTO alert_watches (character_id, kind) SELECT 91000000 + n, 7 FROM bulk;
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE kind = 7;
INSERT INTO den_alert_marks (character_id, kind) SELECT character_id, 7 FROM alert_watches WHERE kind = 7;
CREATE TEMP TABLE timed (name text, ms numeric);
CREATE FUNCTION pg_temp.timed(name text, started timestamptz) RETURNS void LANGUAGE sql AS
$$ INSERT INTO timed VALUES (name, extract(epoch FROM clock_timestamp() - started) * 1000) $$;
SELECT clock_timestamp() AS t0 \gset
EXECUTE dens_begin(91010000, :heavy) \g /dev/null
SELECT pg_temp.timed('begin', :'t0');
SELECT clock_timestamp() AS t0 \gset
EXECUTE dens_storelist(91010000, :heavy, '1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16', '40000001,40000002,40000003,40000004,40000005,40000006,40000007,40000008,40000009,40000010,40000011,40000012,40000013,40000014,40000015,40000016') \g /dev/null
SELECT pg_temp.timed('storelist', :'t0');
SELECT clock_timestamp() AS t0 \gset
EXECUTE dens_duedens(91010000, :heavy) \g /dev/null
SELECT pg_temp.timed('duedens', :'t0');
SELECT clock_timestamp() AS t0 \gset
EXECUTE dens_storeden(91010000, :heavy, 1, 1, 1, 1, 1, 1, 1, 1, NULL) \g /dev/null
SELECT pg_temp.timed('storeden', :'t0');
SELECT clock_timestamp() AS t0 \gset
EXECUTE dens_dueoperations(91010000, :heavy) \g /dev/null
SELECT pg_temp.timed('dueoperations', :'t0');
SELECT clock_timestamp() AS t0 \gset
EXECUTE dens_storeoperation(91010000, :heavy, '00000000-0000-0000-0000-000000000001', 1, 0, 1) \g /dev/null
SELECT pg_temp.timed('storeoperation', :'t0');
SELECT clock_timestamp() AS t0 \gset
EXECUTE dens_switch(91010000, :heavy, 0) \g /dev/null
SELECT pg_temp.timed('switch', :'t0');
SELECT clock_timestamp() AS t0 \gset
EXECUTE den_alerts_claim(32) \g /dev/null
SELECT pg_temp.timed('claim', :'t0');
SELECT name, ms < 500 FROM timed ORDER BY name;
SQL
} | $psql -X -q -tA -v ON_ERROR_STOP=1 > "$work/got.txt"

cat > "$work/want.txt" <<'WANT'
-- never listed: the list is due
90000001|t
-- a list stored whole; then not due for an hour
90000001
1046336290101|40009081|t
1046336290102|40009082|t
90000001|f
-- another person, a token short of a scope, or no tick: nothing stored, no row
2
-- both details due; one stored, reinforced; then only the other
90000001|1046336290101,1046336290102
90000001
1046336290101|85230|2|100|1|50|3|t
90000001|1046336290102
-- an hour on, it is due again, after the one never read
90000001|1046336290102,1046336290101
-- a den of another character is no detail of this one
90000001
0
-- the operations: both due, one stored available and one completed
90000001
90000001|0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0,0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f1
90000001
90000001
90000001|
-- five minutes on, the open one is due again; the completed one never
90000001|0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0
-- the read marked whole, vouched in esi_reads; a stop notes its failure
90000001
t|t|24|t
90000001
1|t|t
90000001
t
-- an operation no longer listed goes
90000001
0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0|1
-- Ann turns den alerts on: a watch for each of her characters
1
90000001,90000002
-- a first judgment waits while a den detail is unread, then only notes what is there
||2
0
||2
90000001|0|5
90000002|0|5
1046336290101|40009081|t|f
1046336290102|40009082|f|f
1
1|0
-- judged again: nothing new, nothing told
||1
0
-- a new reinforcement, a den disabled and an operation available: each told once, with its words
||1
7|16|40009081|2
7|17|40009082|
7|19|40009082|3
|0|0|0
the den on planet 40009082|90000001|7|19
the den on planet 40009082|90000001|7|17
the den on planet 40009081|90000001|7|16
||1
3
-- running again, then disabled again: told again
||1
||1
2
-- a den a whole list no longer has: told gone once, with its planet
90000001
||1
18|40009082
||1
5|1046336290101
-- a read not made lately: nothing judged, read again five minutes on; a refused one a day on
||1
5|5
||1
5|24
-- a new grant clears the refusal; a claim takes due watches to step judge, ten minutes on
0
-- and wakes the watch a refusal left a day on; a login with nothing refused leaves a watch as it is
t
t
90000001|1|
90000002|1|
||0
2
-- unticking forgets the dens, the watches and their notes
0|0|0|0|0|0|0
-- every limit full: 20,000 characters with 16 dens and 32 operations each, no statistics








begin|t
claim|t
duedens|t
dueoperations|t
storeden|t
storelist|t
storeoperation|t
switch|t
WANT

if ! diff -u "$work/want.txt" "$work/got.txt"; then
    echo "The mercenary dens statements keep, judge or tell something else than they should." >&2
    exit 1
fi
echo "The mercenary dens statements keep, judge, tell and forget as they should."
