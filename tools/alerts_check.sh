#!/bin/sh
# Turns skill queue alerts on for one of two people on a real Postgres, and judges their
# characters' stored queues through the app's own statement with made-up times: fine,
# ending, stopped (empty, ended and paused), a queue not read lately, a second judgment that
# tells what got worse once, a queue EVE refused, old alerts expiring, the read mark kept to one's own alerts,
# and everything gone once the choice is off (src/alerts/watch.zig, migration 24).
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
EXECUTE alerts_choose(:ann, 2);
EXECUTE alerts_choose(:ann, 2);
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
EXECUTE alerts_choose(:ann, 0);
SELECT count(*) FROM alert_watches;
SELECT action, detail FROM audit_log WHERE action LIKE 'alert.%' ORDER BY id;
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
WANT

if ! diff -u "$work/want.txt" "$work/got.txt"; then
    echo "The alerts statements judge or keep something else than they should." >&2
    exit 1
fi
echo "The alerts statements judge, tell and forget as they should."
