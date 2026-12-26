#!/bin/sh
# Turns skill queue alerts on for one of two people on a real Postgres, and judges their
# characters' stored queues through the app's own statement with made-up times: fine,
# ending, stopped (empty, ended and paused), a queue not read lately, a second judgment that
# tells what got worse once, a queue EVE refused, old alerts expiring, the read mark kept to one's own alerts,
# and everything gone once the choice is off (src/alerts/watch.zig, migration 24). Then alerts by
# email (src/alerts/mail.zig, migration 25): the marks the judging makes, each person's turn, and
# the queueing checked against what was read (an alert gone, an address changed, the Alerts choice
# off, a mark made since, the same queueing twice, both caps), drops, stale marks and the box off.
#
# Usage: zig build groups-sql 2> groups.sql && sh tools/alerts_check.sh groups.sql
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

{
    grep '^PREPARE ' "$sql"
    cat <<'SQL'
WITH a AS (INSERT INTO users DEFAULT VALUES RETURNING id), b AS (INSERT INTO users DEFAULT VALUES RETURNING id)
SELECT (SELECT id FROM a) AS ann, (SELECT id FROM b) AS bob \gset
INSERT INTO characters (character_id, user_id, owner_hash, name)
SELECT 90000000 + n, CASE WHEN n = 6 THEN :bob ELSE :ann END, 'h' || n, 'Pilot ' || n FROM generate_series(1, 6) n;
INSERT INTO esi_tokens (character_id, version, key_id, nonce, tag, ciphertext, scopes)
SELECT 90000000 + n, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode('00', 'hex'), 31
FROM generate_series(1, 6) n;
INSERT INTO user_features (user_id, feature) VALUES (:ann, 1), (:bob, 1);
SELECT '-- Ann turns skill queues on: a watch for each of her characters, none for Bob';
EXECUTE alerts_choose(:ann, 2, 0, 0);
EXECUTE alerts_choose(:ann, 2, 0, 0);
SELECT string_agg(character_id::text, ',' ORDER BY character_id) FROM alert_watches;
SELECT '-- the token loses the scope, then gets it back';
UPDATE esi_tokens SET scopes = 29 WHERE character_id = 90000005;
SELECT count(*) FROM alert_watches;
UPDATE esi_tokens SET scopes = 31 WHERE character_id = 90000005;
SELECT count(*) FROM alert_watches;
SELECT '-- a claim of two reads';
EXECUTE alerts_claim(2);
SELECT count(*) FROM alert_watches WHERE step = 1 AND due_at > now() + interval '9 minutes';
SELECT '-- first judgments';
INSERT INTO esi_reads (route, subject, page, expires_at, read_at)
SELECT 2, 90000000 + n, 0, now(), CASE WHEN n = 4 THEN now() - interval '2 hours' ELSE now() - interval '5 minutes' END
FROM generate_series(1, 5) n;
INSERT INTO character_queue (character_id, position, skill_id, level, starts_at, finishes_at) VALUES
    (90000001, 0, 3300, 1, now() - interval '1 day', now() + interval '1 day'),
    (90000001, 1, 3301, 2, now() + interval '1 day', now() + interval '3 days'),
    (90000002, 0, 3300, 1, now() - interval '1 day', now() + interval '5 hours'),
    (90000004, 0, 3300, 1, now() - interval '1 day', now() + interval '1 hour'),
    (90000005, 0, 3300, 1, NULL, NULL);
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second', state = CASE WHEN character_id = 90000005 THEN 0 END;
EXECUTE alerts_claim(4);
SELECT character_id, coalesce(state::text, '-'), step, round(extract(epoch FROM due_at - now()) / 3600) FROM alert_watches ORDER BY character_id;
SELECT character_id, event, about_at IS NOT NULL FROM alerts ORDER BY made_at, character_id;
SELECT '-- nothing is due: nothing judged, nothing told again';
EXECUTE alerts_claim(4);
SELECT count(*) FROM alerts;
SELECT '-- second judgments: fine to ending, ending to stopped (ended), stopped stays';
UPDATE character_queue SET finishes_at = now() + interval '1 hour' WHERE character_id = 90000001 AND position = 0;
UPDATE character_queue SET finishes_at = now() + interval '2 hours' WHERE character_id = 90000001 AND position = 1;
UPDATE character_queue SET finishes_at = now() - interval '1 minute' WHERE character_id = 90000002;
UPDATE esi_reads SET read_at = now() WHERE route = 2;
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second';
EXECUTE alerts_claim(0);
SELECT character_id, coalesce(state::text, '-'), round(extract(epoch FROM due_at - now()) / 3600) FROM alert_watches ORDER BY character_id;
SELECT character_id, event FROM alerts ORDER BY made_at, character_id;
SELECT '-- EVE refused the queue: not judged, and looked at again a day on';
UPDATE esi_reads SET refused_at = now() WHERE route = 2 AND subject = 90000001;
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second' WHERE character_id = 90000001;
EXECUTE alerts_claim(0);
SELECT state, round(extract(epoch FROM due_at - now()) / 3600) FROM alert_watches WHERE character_id = 90000001;
SELECT '-- the read mark: only one''s own alerts, and never lowered';
SELECT max(id) AS newest, min(id) AS oldest FROM alerts \gset
EXECUTE alerts_seen(:bob, :newest);
EXECUTE alerts_seen(:ann, :newest);
EXECUTE alerts_seen(:ann, :oldest);
SELECT alerts_seen_id = :newest FROM users WHERE id = :ann;
SELECT '-- an old alert expires';
INSERT INTO alerts (user_id, character_id, kind, event, made_at) VALUES (:ann, 90000003, 1, 2, now() - interval '31 days');
EXECUTE alerts_claim(0);
SELECT count(*) FROM alerts WHERE made_at < now() - interval '30 days';
SELECT '-- the tick goes: the watches and their alerts with it; back again, fresh';
DELETE FROM user_features WHERE user_id = :ann;
SELECT (SELECT count(*) FROM alert_watches) + (SELECT count(*) FROM alerts);
INSERT INTO user_features (user_id, feature) VALUES (:ann, 1);
SELECT count(*), count(state) FROM alert_watches;
SELECT '-- the choice goes, logged';
EXECUTE alerts_choose(:ann, 0, 0, 0);
SELECT count(*) FROM alert_watches;
SELECT action, detail FROM audit_log WHERE action LIKE 'alert.%' ORDER BY id;
SELECT '-- by email: Ann has a confirmed address with alerts on, Bob none; both choose skill queues by email';
INSERT INTO contact_addresses (user_id, confirmed_version, confirmed_key_id, confirmed_nonce, confirmed_tag,
    confirmed_ciphertext, confirmations_day, confirmations, alerts)
VALUES (:ann, 1, 1, decode(repeat('01', 24), 'hex'), decode(repeat('02', 16), 'hex'), convert_to('pilot@example.org', 'UTF8'),
    current_date, 0, true);
EXECUTE alerts_choose(:ann, 2, 2, 0);
EXECUTE alerts_choose(:bob, 2, 2, 0);
EXECUTE alerts_choose(:bob, 2, 2, 0);
SELECT '-- the page''s read and the sweep''s, each column of the type the app declares';
EXECUTE notes_read(:ann) \gdesc
EXECUTE alert_mail_pick \gdesc
SELECT '-- the page reads the boxes and whether an email can reach each';
EXECUTE notes_read(:ann);
EXECUTE notes_read(:bob);
SELECT '-- judged by email: each alert marked, each person a turn five minutes on';
DELETE FROM character_queue;
INSERT INTO character_queue (character_id, position, skill_id, level, starts_at, finishes_at)
SELECT 90000000 + n, 0, 3300, 1, now() - interval '1 day', now() + interval '2 hours' FROM generate_series(1, 6) n;
DELETE FROM esi_reads;
INSERT INTO esi_reads (route, subject, page, expires_at, read_at) SELECT 2, 90000000 + n, 0, now(), now() FROM generate_series(1, 6) n;
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second';
EXECUTE alerts_claim(0);
SELECT user_id = :ann, count(*), count(*) FILTER (WHERE mailing) FROM alerts GROUP BY user_id ORDER BY 1;
SELECT id = :ann, alert_marks, round(extract(epoch FROM alert_mail_due - now()) / 60), alert_mailed_at IS NULL FROM users ORDER BY id;
SELECT '-- nobody''s turn yet';
EXECUTE alert_mail_pick;
SELECT '-- Ann''s turn: her five, oldest first, her address';
UPDATE users SET alert_mail_due = now() - interval '1 second' WHERE id = :ann;
CREATE TEMP TABLE picked (shape, id, words, n, made, newest, v, k, nonce, tag, sealed) AS EXECUTE alert_mail_pick;
SELECT shape, id = :ann, words, n, newest = (SELECT max(id) FROM alerts WHERE user_id = :ann), v, k, length(nonce), length(sealed)
FROM picked WHERE shape = 0;
SELECT shape, words, n, made IS NOT NULL FROM picked WHERE shape = 1 ORDER BY id;
SELECT n AS marks, made AS marked, newest FROM picked WHERE shape = 0 \gset
SELECT '-- an alert gone between the read and the queueing: nothing queued, nothing counted';
DELETE FROM alerts WHERE id = (SELECT min(id) FROM alerts WHERE user_id = :ann);
EXECUTE alert_mail_queue(:ann, 300, 3, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode('00', 'hex'), :newest, :marked, :marks, decode(repeat('01', 24), 'hex'));
SELECT (SELECT count(*) FROM mail_queue), (SELECT count(*) FROM mail_days);
SELECT '-- read again: an address changed, or the Alerts choice off, between: nothing queued';
DROP TABLE picked;
CREATE TEMP TABLE picked (shape, id, words, n, made, newest, v, k, nonce, tag, sealed) AS EXECUTE alert_mail_pick;
SELECT n AS marks, made AS marked, newest FROM picked WHERE shape = 0 \gset
SELECT :marked, count(*) FROM picked WHERE shape = 1;
UPDATE contact_addresses SET confirmed_nonce = decode(repeat('03', 24), 'hex') WHERE user_id = :ann;
EXECUTE alert_mail_queue(:ann, 300, 3, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode('00', 'hex'), :newest, :marked, :marks, decode(repeat('01', 24), 'hex'));
UPDATE contact_addresses SET confirmed_nonce = decode(repeat('01', 24), 'hex'), alerts = false WHERE user_id = :ann;
EXECUTE alert_mail_queue(:ann, 300, 3, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode('00', 'hex'), :newest, :marked, :marks, decode(repeat('01', 24), 'hex'));
UPDATE contact_addresses SET alerts = true WHERE user_id = :ann;
SELECT (SELECT count(*) FROM mail_queue), (SELECT count(*) FROM mail_days);
SELECT '-- an alert marked after the read stays marked, and keeps a turn an hour on; the rest go in one email';
INSERT INTO alerts (user_id, character_id, kind, event, about_at, mailing) VALUES (:ann, 90000001, 1, 2, NULL, true);
UPDATE users SET alert_marks = alert_marks + 1 WHERE id = :ann;
EXECUTE alert_mail_queue(:ann, 300, 3, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode('00', 'hex'), :newest, :marked, :marks, decode(repeat('01', 24), 'hex'));
SELECT user_id = :ann, kind, topic FROM mail_queue;
SELECT count(*) FILTER (WHERE mailing), count(*) FILTER (WHERE mailing AND id > :newest) FROM alerts WHERE user_id = :ann;
SELECT alert_marks = :marks + 1, round(extract(epoch FROM alert_mail_due - now()) / 60), alert_mailed_at IS NOT NULL FROM users WHERE id = :ann;
SELECT '-- the same queueing again, as after a restart: nothing more';
EXECUTE alert_mail_queue(:ann, 300, 3, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode('00', 'hex'), :newest, :marked, :marks, decode(repeat('01', 24), 'hex'));
SELECT count(*) FROM mail_queue;
SELECT '-- the caps: ten today for Ann, then the site''s own; the alert stays marked and waits an hour';
UPDATE users SET alert_mail_due = now() - interval '1 second' WHERE id = :ann;
DROP TABLE picked;
CREATE TEMP TABLE picked (shape, id, words, n, made, newest, v, k, nonce, tag, sealed) AS EXECUTE alert_mail_pick;
SELECT n AS marks, made AS marked, newest FROM picked WHERE shape = 0 \gset
UPDATE mail_days SET count = 10 WHERE user_id = :ann;
\set ON_ERROR_STOP 0
EXECUTE alert_mail_queue(:ann, 300, 3, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode('00', 'hex'), :newest, :marked, :marks, decode(repeat('01', 24), 'hex'));
UPDATE mail_days SET count = 1 WHERE user_id = :ann;
EXECUTE alert_mail_queue(:ann, 1, 3, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode('00', 'hex'), :newest, :marked, :marks, decode(repeat('01', 24), 'hex'));
\set ON_ERROR_STOP 1
EXECUTE alert_mail_hold(:ann);
SELECT (SELECT count(*) FROM mail_queue), (SELECT count(*) FILTER (WHERE mailing) FROM alerts WHERE user_id = :ann),
    (SELECT round(extract(epoch FROM alert_mail_due - now()) / 60) FROM users WHERE id = :ann);
SELECT '-- Bob can''t be emailed: his marks are cleared, his turn too';
UPDATE users SET alert_mail_due = now() - interval '1 second' WHERE id = :bob;
DROP TABLE picked;
CREATE TEMP TABLE picked (shape, id, words, n, made, newest, v, k, nonce, tag, sealed) AS EXECUTE alert_mail_pick;
SELECT id = :bob, n, made, v IS NULL, sealed IS NULL FROM picked WHERE shape = 0;
SELECT n AS marks, newest FROM picked WHERE shape = 0 \gset
EXECUTE alert_mail_drop(:bob, :newest, :marks, NULL);
SELECT (SELECT count(*) FILTER (WHERE mailing) FROM alerts WHERE user_id = :bob), (SELECT alert_mail_due IS NULL FROM users WHERE id = :bob);
SELECT '-- a drop while a new mark came keeps a turn five minutes on';
UPDATE users SET alert_marks = alert_marks + 1 WHERE id = :bob;
EXECUTE alert_mail_drop(:bob, :newest, :marks, NULL);
SELECT round(extract(epoch FROM alert_mail_due - now()) / 60) FROM users WHERE id = :bob;
SELECT '-- a mark older than a day is cleared unsent, and never listed; unticking the box clears the rest';
UPDATE alerts SET made_at = now() - interval '2 days' WHERE user_id = :ann AND mailing;
UPDATE users SET alert_mail_due = now() - interval '1 second' WHERE id = :ann;
DROP TABLE picked;
CREATE TEMP TABLE picked (shape, id, words, n, made, newest, v, k, nonce, tag, sealed) AS EXECUTE alert_mail_pick;
SELECT shape, n, made, newest FROM picked;
SELECT count(*) FILTER (WHERE mailing) FROM alerts WHERE user_id = :ann;
INSERT INTO alerts (user_id, character_id, kind, event, mailing) VALUES (:ann, 90000001, 1, 2, true);
EXECUTE alerts_choose(:ann, 2, 0, 0);
SELECT count(*) FILTER (WHERE mailing) FROM alerts WHERE user_id = :ann;
SELECT '-- a mark a judging made while the box went off is cleared when it goes on again; a site without email keeps the box';
INSERT INTO alerts (user_id, character_id, kind, event, mailing) VALUES (:ann, 90000001, 1, 2, true);
EXECUTE alerts_choose(:ann, 2, 2, 0);
SELECT count(*) FILTER (WHERE mailing) FROM alerts WHERE user_id = :ann;
EXECUTE alerts_choose(:ann, 2, -1, 0);
SELECT email FROM alert_choices WHERE user_id = :ann;
SELECT '-- a drop finds Ann''s address changed since the read: nothing changes';
INSERT INTO alerts (user_id, character_id, kind, event, mailing) VALUES (:ann, 90000001, 1, 2, true);
EXECUTE alert_mail_drop(:ann, 999999, 0, NULL);
EXECUTE alert_mail_drop(:ann, 999999, 0, decode(repeat('09', 24), 'hex'));
SELECT count(*) FILTER (WHERE mailing) FROM alerts WHERE user_id = :ann;
SELECT action, detail FROM audit_log WHERE action LIKE 'alert.email.%' ORDER BY id;
SQL
} > "$work/check.sql"

# shellcheck disable=SC2086
$psql -X -q -tA -F ' | ' -v ON_ERROR_STOP=1 < "$work/check.sql" > "$work/got.txt"

cat > "$work/want.txt" <<'WANT'
-- Ann turns skill queues on: a watch for each of her characters, none for Bob
1
0
90000001,90000002,90000003,90000004,90000005
-- the token loses the scope, then gets it back
4
5
-- a claim of two reads
90000001 | 1 | 
90000002 | 1 | 
 |  | 0
2
-- first judgments
 |  | 5
90000001 | 0 | 0 | 24
90000002 | 1 | 0 | 5
90000003 | 2 | 0 | 24
90000004 | - | 0 | 3
90000005 | 2 | 0 | 24
90000002 | 1 | t
90000005 | 2 | f
-- nothing is due: nothing judged, nothing told again
 |  | 0
2
-- second judgments: fine to ending, ending to stopped (ended), stopped stays
 |  | 5
90000001 | 1 | 2
90000002 | 2 | 24
90000003 | 2 | 24
90000004 | 1 | 1
90000005 | 2 | 24
90000002 | 1
90000005 | 2
90000001 | 1
90000002 | 2
90000004 | 1
-- EVE refused the queue: not judged, and looked at again a day on
 |  | 1
1 | 24
-- the read mark: only one's own alerts, and never lowered
5
5
t
-- an old alert expires
 |  | 0
0
-- the tick goes: the watches and their alerts with it; back again, fresh
0
5 | 0
-- the choice goes, logged
1
0
alert.chosen | Skill queues
alert.dropped | Skill queues
-- by email: Ann has a confirmed address with alerts on, Bob none; both choose skill queues by email
2
2
0
-- the page's read and the sweep's, each column of the type the app declares
int2 | smallint
timezone | text
alerts_seen_id | bigint
coalesce | bigint
coalesce | bigint
coalesce | bigint
text | text
coalesce | smallint
int2 | smallint
coalesce | bigint
int8 | bigint
int2 | smallint
id | bigint
timezone | text
alert_marks | bigint
count | bigint
coalesce | bigint
confirmed_version | smallint
confirmed_key_id | smallint
confirmed_nonce | bytea
confirmed_tag | bytea
confirmed_ciphertext | bytea
-- the page reads the boxes and whether an email can reach each
0 |  | 5 | 2 | 2 | 2 |  | 2 | 0 | 0 | 0
0 |  | 0 | 2 | 2 | 2 |  | 0 | 0 | 0 | 0
-- judged by email: each alert marked, each person a turn five minutes on
 |  | 6
f | 1 | 1
t | 5 | 5
t | 5 | 5 | t
f | 1 | 5 | t
-- nobody's turn yet
-- Ann's turn: her five, oldest first, her address
0 | t |  | 5 | t | 1 | 1 | 24 | 17
1 | Pilot 1 | 90000001 | t
1 | Pilot 2 | 90000002 | t
1 | Pilot 3 | 90000003 | t
1 | Pilot 4 | 90000004 | t
1 | Pilot 5 | 90000005 | t
-- an alert gone between the read and the queueing: nothing queued, nothing counted
0 | 0
-- read again: an address changed, or the Alerts choice off, between: nothing queued
4 | 4
0 | 0
-- an alert marked after the read stays marked, and keeps a turn an hour on; the rest go in one email
1
t | 3 | 2
1 | 1
t | 60 | t
-- the same queueing again, as after a restart: nothing more
1
-- the caps: ten today for Ann, then the site's own; the alert stays marked and waits an hour
1
1 | 1 | 60
-- Bob can't be emailed: his marks are cleared, his turn too
t | 1 | 1 | t | t
2
0 | t
-- a drop while a new mark came keeps a turn five minutes on
2
5
-- a mark older than a day is cleared unsent, and never listed; unticking the box clears the rest
0 | 6 | 0 | 0
0
1
0
-- a mark a judging made while the box went off is cleared when it goes on again; a site without email keeps the box
1
0
0
t
-- a drop finds Ann's address changed since the read: nothing changes
1
alert.email.on | Skill queues
alert.email.on | Skill queues
alert.email.off | Skill queues
alert.email.on | Skill queues
WANT

if ! diff -u "$work/want.txt" "$work/got.txt"; then
    echo "The alerts statements judge or keep something else than they should." >&2
    exit 1
fi
echo "The alerts statements judge, tell and forget as they should."
