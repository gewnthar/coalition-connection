#!/bin/sh
# Industry jobs on a real Postgres, through the app's own statements (migration 32): a read
# stored whole and guarded by the token, the scope, the tick and the person, a second read
# that drops a delivered job, My characters' counts, and the jobs gone with the tick
# (src/esi/industry_jobs_store.zig). Then the alerts (src/alerts/industry_watch.zig): a
# first judgment that only notes, a done job told once with its words, a second one within
# 30 minutes held until the gap has passed, a paused job and a delivered one never told, a
# job that ended only after the read waiting for the next one, a read not made lately or refused, and the watch's notes gone with the choice.
#
# Usage: zig build groups-sql 2> groups.sql && sh tools/industry_jobs_check.sh groups.sql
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
SELECT 90000000 + n, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode('00', 'hex'), 8192
FROM generate_series(1, 3) n;
INSERT INTO user_features (user_id, feature) VALUES (:ann, 7), (:bob, 7);
INSERT INTO sde_types (id, group_id, name, published, volume, capacity, release) VALUES
    (587, 25, 'Rifter', true, 1, 1, 'r'), (691, 105, 'Rifter Blueprint', true, 1, 1, 'r');
SELECT '-- a read stored whole: three jobs, one with no product';
EXECUTE industry_jobs_store(90000001, '"e1"', extract(epoch FROM now() + interval '5 minutes')::int8, '11,12,13', '1,4,1', '691,691,691',
    '587,,587', '10,1,2', (extract(epoch FROM now() - interval '1 hour')::int8 || ',' || extract(epoch FROM now() - interval '1 hour')::int8 || ',' || extract(epoch FROM now() - interval '1 hour')::int8),
    ('4102444800,' || extract(epoch FROM now() - interval '1 minute')::int8 || ',' || extract(epoch FROM now() + interval '2 hours')::int8),
    '0,4,3', :ann);
SELECT job_id, activity, coalesce(product_type_id::text, '-'), runs, status FROM character_industry_jobs ORDER BY job_id;
SELECT route, etag, refused_at IS NULL FROM esi_reads WHERE subject = 90000001;
SELECT '-- another person, a token without the scope, or no tick: nothing stored';
EXECUTE industry_jobs_store(90000001, NULL, 0, '14', '1', '691', '587', '1', '0', '0', '0', :bob);
UPDATE esi_tokens SET scopes = 1 WHERE character_id = 90000003;
EXECUTE industry_jobs_store(90000003, NULL, 0, '14', '1', '691', '587', '1', '0', '0', '0', :bob);
UPDATE esi_tokens SET scopes = 8192 WHERE character_id = 90000003;
SELECT count(*) FROM character_industry_jobs;
SELECT '-- My characters: one running, one done, the next end, the tick; a paused one is neither';
EXECUTE my_characters_list(:ann, 90000001) \g | cut -d'|' -f41-44
SELECT '-- a second read drops the job delivered, and keeps the ETag it gives';
EXECUTE industry_jobs_store(90000001, NULL, extract(epoch FROM now())::int8, '11,13', '1,1', '691,691', '587,587', '10,2',
    '0,0', (extract(epoch FROM now() + interval '1 hour')::int8 || ',' || extract(epoch FROM now() + interval '2 hours')::int8), '0,3', :ann);
SELECT string_agg(job_id::text, ',' ORDER BY job_id) FROM character_industry_jobs;
SELECT coalesce(etag, '-') FROM esi_reads WHERE subject = 90000001;
SELECT '-- an empty list deletes every job';
EXECUTE industry_jobs_store(90000002, NULL, 0, '21', '1', '691', '587', '1', '0', '0', '0', :ann);
EXECUTE industry_jobs_store(90000002, NULL, 0, '', '', '', '', '', '', '', '', :ann);
SELECT count(*) FROM character_industry_jobs WHERE character_id = 90000002;
SELECT '-- Ann turns industry job alerts on: a watch for each of her characters';
EXECUTE alerts_choose(:ann, 64, 0, 0);
SELECT string_agg(character_id::text, ',' ORDER BY character_id) FROM alert_watches WHERE kind = 6;
SELECT '-- a first judgment only notes what is done; the next read comes at the next end';
DELETE FROM character_industry_jobs;
INSERT INTO character_industry_jobs (character_id, job_id, activity, blueprint_type_id, product_type_id, runs, starts_at, ends_at, status) VALUES
    (90000001, 31, 1, 691, 587, 10, now() - interval '1 day', now() - interval '1 hour', 4),
    (90000001, 32, 1, 691, 587, 5, now() - interval '1 day', now() + interval '40 minutes', 0),
    (90000001, 33, 1, 691, 587, 5, now() - interval '1 day', now() - interval '2 hours', 3),
    (90000002, 41, 4, 691, NULL, 1, now() - interval '1 day', now() + interval '12 minutes', 0);
UPDATE esi_reads SET read_at = now() - interval '1 minute' WHERE subject = 90000001;
UPDATE esi_reads SET read_at = now() - interval '1 hour' WHERE subject = 90000002;
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE kind = 6;
EXECUTE industry_alerts_claim(0);
SELECT character_id, step, round(extract(epoch FROM due_at - now()) / 60) FROM alert_watches WHERE kind = 6 ORDER BY character_id;
SELECT character_id, job_id FROM industry_alert_jobs ORDER BY job_id;
SELECT character_id, told_at IS NULL FROM industry_alert_marks ORDER BY character_id;
SELECT count(*) FROM alerts;
SELECT '-- two jobs end together: one alert names the first, its words kept with it';
UPDATE character_industry_jobs SET ends_at = now() - interval '2 minutes' WHERE job_id = 32;
INSERT INTO character_industry_jobs (character_id, job_id, activity, blueprint_type_id, product_type_id, runs, starts_at, ends_at, status) VALUES
    (90000001, 34, 4, 691, NULL, 1, now() - interval '1 day', now() - interval '1 minute', 0);
UPDATE esi_reads SET read_at = now() WHERE subject = 90000001;
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE kind = 6 AND character_id = 90000001;
EXECUTE industry_alerts_claim(0);
SELECT kind, event, round(extract(epoch FROM now() - about_at) / 60) FROM alerts;
SELECT jobs, type_id, activity, runs FROM industry_alert_words;
EXECUTE notes_read(:ann) \g | cut -d'|' -f1-9
SELECT string_agg(job_id::text, ',' ORDER BY job_id) FROM industry_alert_jobs WHERE character_id = 90000001;
SELECT '-- judged again at once: nothing more';
UPDATE esi_reads SET read_at = now() WHERE subject = 90000001;
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE kind = 6 AND character_id = 90000001;
EXECUTE industry_alerts_claim(0);
SELECT count(*) FROM alerts;
SELECT '-- another ends within 30 minutes: held, and read again when the gap has passed';
INSERT INTO character_industry_jobs (character_id, job_id, activity, blueprint_type_id, product_type_id, runs, starts_at, ends_at, status) VALUES
    (90000001, 35, 8, 691, 587, 3, now() - interval '1 day', now() - interval '1 minute', 0);
UPDATE industry_alert_marks SET told_at = now() - interval '20 minutes' WHERE character_id = 90000001;
UPDATE esi_reads SET read_at = now() WHERE subject = 90000001;
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE kind = 6 AND character_id = 90000001;
EXECUTE industry_alerts_claim(0);
SELECT count(*), (SELECT count(*) FROM industry_alert_jobs WHERE job_id = 35) FROM alerts;
SELECT round(extract(epoch FROM due_at - now()) / 60) FROM alert_watches WHERE kind = 6 AND character_id = 90000001;
SELECT '-- the gap passed, but the pilot delivered it meanwhile: never told, and the told ones forgotten once gone';
UPDATE industry_alert_marks SET told_at = now() - interval '31 minutes' WHERE character_id = 90000001;
DELETE FROM character_industry_jobs WHERE job_id IN (31, 35);
UPDATE esi_reads SET read_at = now() WHERE subject = 90000001;
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE kind = 6 AND character_id = 90000001;
EXECUTE industry_alerts_claim(0);
SELECT count(*) FROM alerts;
SELECT string_agg(job_id::text, ',' ORDER BY job_id) FROM industry_alert_jobs WHERE character_id = 90000001;
SELECT '-- the gap passed with a job waiting: told';
INSERT INTO character_industry_jobs (character_id, job_id, activity, blueprint_type_id, product_type_id, runs, starts_at, ends_at, status) VALUES
    (90000001, 36, 9, 691, NULL, 1, now() - interval '1 day', now() - interval '1 minute', 0);
UPDATE esi_reads SET read_at = now() WHERE subject = 90000001;
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE kind = 6 AND character_id = 90000001;
EXECUTE industry_alerts_claim(0);
SELECT count(*) FROM alerts;
SELECT '-- a job that ended only after the read: not told, and read again five minutes on';
INSERT INTO character_industry_jobs (character_id, job_id, activity, blueprint_type_id, product_type_id, runs, starts_at, ends_at, status) VALUES
    (90000001, 38, 1, 691, 587, 1, now() - interval '1 day', now() - interval '1 minute', 0);
UPDATE industry_alert_marks SET told_at = now() - interval '1 hour' WHERE character_id = 90000001;
UPDATE esi_reads SET read_at = now() - interval '2 minutes' WHERE subject = 90000001;
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE kind = 6 AND character_id = 90000001;
EXECUTE industry_alerts_claim(0);
SELECT count(*), (SELECT count(*) FROM industry_alert_jobs WHERE job_id = 38),
    (SELECT round(extract(epoch FROM due_at - now()) / 60) FROM alert_watches WHERE kind = 6 AND character_id = 90000001) FROM alerts;
SELECT '-- a read not made lately: nothing judged, read again 20 minutes on; a refused one a day on';
INSERT INTO character_industry_jobs (character_id, job_id, activity, blueprint_type_id, product_type_id, runs, starts_at, ends_at, status) VALUES
    (90000001, 37, 1, 691, 587, 1, now() - interval '1 day', now() - interval '1 minute', 0);
UPDATE industry_alert_marks SET told_at = NULL;
UPDATE esi_reads SET read_at = now() - interval '1 hour' WHERE subject = 90000001;
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE kind = 6;
EXECUTE industry_alerts_claim(0);
SELECT count(*) FROM alerts;
SELECT character_id, round(extract(epoch FROM due_at - now()) / 60) FROM alert_watches WHERE kind = 6 ORDER BY character_id;
UPDATE esi_reads SET read_at = now(), refused_at = now() WHERE subject = 90000001;
UPDATE esi_reads SET read_at = now() WHERE subject = 90000001;
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE kind = 6 AND character_id = 90000001;
EXECUTE industry_alerts_claim(0);
SELECT count(*), (SELECT round(extract(epoch FROM due_at - now()) / 3600) FROM alert_watches WHERE kind = 6 AND character_id = 90000001) FROM alerts;
SELECT '-- a claim takes due watches to step judge, ten minutes on';
UPDATE alert_watches SET step = 0, due_at = now() - interval '1 second' WHERE kind = 6;
EXECUTE industry_alerts_claim(5);
SELECT count(*) FROM alert_watches WHERE kind = 6 AND step = 1 AND due_at > now() + interval '9 minutes';
SELECT '-- the choice off: watches, notes and alerts go; unticking forgets the jobs';
EXECUTE alerts_choose(:ann, 0, 0, 0);
SELECT (SELECT count(*) FROM alert_watches), (SELECT count(*) FROM industry_alert_jobs), (SELECT count(*) FROM industry_alert_marks),
    (SELECT count(*) FROM alerts), (SELECT count(*) FROM industry_alert_words);
DELETE FROM user_features WHERE user_id = :ann AND feature = 7;
SELECT (SELECT count(*) FROM character_industry_jobs), (SELECT count(*) FROM esi_reads WHERE route = 21);
SQL
} | $psql -X -q -tA -v ON_ERROR_STOP=1 > "$work/got.txt"

cat > "$work/want.txt" <<'WANT'
-- a read stored whole: three jobs, one with no product
90000001
11|1|587|10|0
12|4|-|1|4
13|1|587|2|3
21|"e1"|t
-- another person, a token without the scope, or no tick: nothing stored
3
-- My characters: one running, one done, the next end, the tick; a paused one is neither
1|1|4102444800|t
-- a second read drops the job delivered, and keeps the ETag it gives
90000001
11,13
-
-- an empty list deletes every job
90000002
90000002
0
-- Ann turns industry job alerts on: a watch for each of her characters
1
90000001,90000002
-- a first judgment only notes what is done; the next read comes at the next end
||2
90000001|0|20
90000002|0|20
90000001|31
90000001|t
0
-- two jobs end together: one alert names the first, its words kept with it
||1
6|15|2
2|587|1|5
0||0|64|128|0||0|0
1|2 industry jobs are done: Rifter, 5 runs, and 1 more|1|||90000001|Pilot 1|6|15
31,32,34
-- judged again at once: nothing more
||1
1
-- another ends within 30 minutes: held, and read again when the gap has passed
||1
1|0
10
-- the gap passed, but the pilot delivered it meanwhile: never told, and the told ones forgotten once gone
||1
1
32,34
-- the gap passed with a job waiting: told
||1
2
-- a job that ended only after the read: not told, and read again five minutes on
||1
2|0|5
-- a read not made lately: nothing judged, read again 20 minutes on; a refused one a day on
||2
2
90000001|20
90000002|20
||1
2|24
-- a claim takes due watches to step judge, ten minutes on
90000001|1|
90000002|1|
||0
2
-- the choice off: watches, notes and alerts go; unticking forgets the jobs
1
0|0|0|0|0
0|0
WANT

if ! diff -u "$work/want.txt" "$work/got.txt"; then
    echo "The industry jobs statements keep, judge or tell something else than they should." >&2
    exit 1
fi
echo "The industry jobs statements keep, judge, tell and forget as they should."
