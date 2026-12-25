#!/bin/sh
# Alerts in a Discord channel (src/alerts/hook.zig, migration 27) on a real Postgres: the
# webhook set, replaced, tested at most once a minute and removed, with its audit entries;
# the marks the judging makes only while a webhook is set; each person's turn, held while
# their post is out; what each of Discord's answers writes (a post, failures tried after
# 1, 5 and 30 minutes and then left unsent, a 429's wait, a webhook gone), each refused for
# a webhook replaced since the read; marks made since a post; drops, holds, stale marks and
# the box off; and what the page reads.
#
# Usage: zig build groups-sql 2> groups.sql && sh tools/hooks_check.sh groups.sql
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
SELECT 90000000 + n, CASE WHEN n = 4 THEN :bob ELSE :ann END, 'h' || n, 'Pilot ' || n FROM generate_series(1, 4) n;
INSERT INTO esi_tokens (character_id, version, key_id, nonce, tag, ciphertext, scopes)
SELECT 90000000 + n, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode('00', 'hex'), 31
FROM generate_series(1, 4) n;
INSERT INTO user_features (user_id, feature) VALUES (:ann, 1), (:bob, 1);
SELECT '-- Ann sets a webhook, then sets another: one row, two audit entries; a test asked for at once';
EXECUTE hook_change(:ann, 1, 1, 1, decode(repeat('01', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode(repeat('41', 30), 'hex'));
EXECUTE hook_change(:ann, 1, 1, 1, decode(repeat('02', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode(repeat('41', 30), 'hex'));
SELECT count(*), bool_and(encode(nonce, 'hex') = repeat('02', 24)) FROM alert_hooks;
EXECUTE hook_change(:ann, 3, NULL, NULL, NULL, NULL, NULL);
SELECT '-- a second test within the minute changes nothing';
EXECUTE hook_change(:ann, 3, NULL, NULL, NULL, NULL, NULL);
SELECT testing, due_at <= now() FROM alert_hooks;
SELECT '-- the test is picked, and held five minutes';
CREATE TEMP TABLE picked (shape, id, words, marks, marked, newest, testing, v, k, nonce, tag, sealed) AS EXECUTE hook_pick;
SELECT shape, id = :ann, marks, marked, newest, testing, v, k, length(nonce), length(sealed) FROM picked;
SELECT round(extract(epoch FROM due_at - now()) / 60) FROM alert_hooks;
SELECT '-- nobody else is due';
EXECUTE hook_pick;
SELECT '-- the test posted: cleared, no turn';
EXECUTE hook_posted(:ann, 0, 0, 0, decode(repeat('02', 24), 'hex'), 0);
SELECT testing, due_at IS NULL, posted_at IS NOT NULL, tries FROM alert_hooks;
SELECT '-- Ann chooses skill queues to Discord, Bob by email only and has no webhook';
EXECUTE alerts_choose(:ann, 2, 0, 2);
EXECUTE alerts_choose(:bob, 2, 0, 2);
SELECT '-- judged: Ann''s alerts marked and her turn five minutes on; Bob''s not, with no webhook';
INSERT INTO esi_reads (route, subject, page, expires_at, read_at)
SELECT 2, 90000000 + n, 0, now(), now() - interval '5 minutes' FROM generate_series(1, 4) n;
INSERT INTO character_queue (character_id, position, skill_id, level, starts_at, finishes_at)
SELECT 90000000 + n, 0, 3300, 1, now() - interval '1 day', now() + interval '1 hour' FROM generate_series(1, 4) n;
UPDATE alert_watches SET step = 1, due_at = now() - interval '1 second', state = 0;
EXECUTE alerts_claim(0);
SELECT user_id = :ann, posting, count(*) FROM alerts GROUP BY 1, 2 ORDER BY 1, 2;
SELECT marks, round(extract(epoch FROM due_at - now()) / 60) FROM alert_hooks;
SELECT '-- the page reads the webhook set and the Discord boxes; Bob none';
CREATE TEMP TABLE nr1 (a, b, c, d, e, f, g, h, i, j, k) AS EXECUTE notes_read(:ann);
SELECT d, f, i, j FROM nr1 WHERE a = 0;
CREATE TEMP TABLE nr2 (a, b, c, d, e, f, g, h, i, j, k) AS EXECUTE notes_read(:bob);
SELECT d, f, i, j FROM nr2 WHERE a = 0;
SELECT '-- Ann''s turn: her three, oldest first';
UPDATE alert_hooks SET due_at = now() - interval '1 second';
DROP TABLE picked;
CREATE TEMP TABLE picked (shape, id, words, marks, marked, newest, testing, v, k, nonce, tag, sealed) AS EXECUTE hook_pick;
SELECT shape, words, marks, CASE WHEN shape = 0 THEN marked END, newest > 0, testing FROM picked ORDER BY shape, id;
SELECT max(id) AS newest FROM alerts WHERE user_id = :ann \gset
SELECT '-- a failure tries again after a minute, five, thirty, then leaves the alerts unsent';
EXECUTE hook_failed(:ann, :newest, 3, 0, decode(repeat('02', 24), 'hex'));
SELECT tries, round(extract(epoch FROM due_at - now()) / 60) FROM alert_hooks;
EXECUTE hook_failed(:ann, :newest, 3, 0, decode(repeat('02', 24), 'hex'));
SELECT tries, round(extract(epoch FROM due_at - now()) / 60) FROM alert_hooks;
EXECUTE hook_failed(:ann, :newest, 3, 0, decode(repeat('02', 24), 'hex'));
SELECT tries, round(extract(epoch FROM due_at - now()) / 60) FROM alert_hooks;
SELECT count(*) FROM alerts WHERE posting;
EXECUTE hook_failed(:ann, :newest, 3, 0, decode(repeat('02', 24), 'hex'));
SELECT tries, due_at IS NULL FROM alert_hooks;
SELECT count(*) FROM alerts WHERE posting;
SELECT '-- a webhook replaced between the read and the write keeps its own state';
UPDATE alerts SET posting = true WHERE user_id = :ann;
UPDATE alert_hooks SET marks = 6, due_at = now() + interval '5 minutes';
EXECUTE hook_failed(:ann, :newest, 6, 0, decode(repeat('09', 24), 'hex'));
EXECUTE hook_limited(:ann, 30, decode(repeat('09', 24), 'hex'));
EXECUTE hook_gone(:ann, decode(repeat('09', 24), 'hex'));
EXECUTE hook_drop(:ann, 6, decode(repeat('09', 24), 'hex'));
SELECT tries, round(extract(epoch FROM due_at - now()) / 60), count(*) FROM alert_hooks GROUP BY 1, 2;
SELECT '-- a post: the alerts up to the newest read unmarked; one marked since stays, with a turn';
INSERT INTO alerts (user_id, character_id, kind, event, posting) VALUES (:ann, 90000001, 1, 2, true);
EXECUTE hook_posted(:ann, :newest, 6, 0, decode(repeat('02', 24), 'hex'), 0);
UPDATE alert_hooks SET marks = 7;
SELECT count(*) FROM alerts WHERE posting;
SELECT due_at IS NULL FROM alert_hooks;
EXECUTE hook_posted(:ann, :newest, 6, 0, decode(repeat('02', 24), 'hex'), 2);
SELECT round(extract(epoch FROM due_at - now()) / 60), round(extract(epoch FROM not_before - now())) FROM alert_hooks;
SELECT '-- a 429 waits as long as it says';
EXECUTE hook_limited(:ann, 120, decode(repeat('02', 24), 'hex'));
SELECT round(extract(epoch FROM due_at - now())), round(extract(epoch FROM not_before - now())) FROM alert_hooks;
SELECT '-- a test asked for during a wait waits too';
UPDATE users SET alert_hook_tested_at = NULL WHERE id = :ann;
EXECUTE hook_change(:ann, 3, NULL, NULL, NULL, NULL, NULL);
SELECT round(extract(epoch FROM due_at - now())) FROM alert_hooks;
SELECT '-- nothing marked and no test: a drop clears the turn; with marks made since, a turn stays';
UPDATE alert_hooks SET testing = false;
EXECUTE hook_drop(:ann, 6, decode(repeat('02', 24), 'hex'));
SELECT due_at IS NULL FROM alert_hooks;
EXECUTE hook_drop(:ann, 7, decode(repeat('02', 24), 'hex'));
SELECT due_at IS NULL FROM alert_hooks;
SELECT '-- rows that don''t decode wait an hour';
EXECUTE hook_hold(:ann);
SELECT round(extract(epoch FROM due_at - now()) / 60) FROM alert_hooks;
SELECT '-- the Discord box off clears the marks';
EXECUTE alerts_choose(:ann, 2, 0, 0);
SELECT count(*) FROM alerts WHERE posting;
EXECUTE alerts_choose(:ann, 2, 0, 2);
SELECT '-- a stale mark is cleared unsent, and never listed';
UPDATE alerts SET posting = true, made_at = now() - interval '2 days' WHERE user_id = :ann;
UPDATE alert_hooks SET due_at = now() - interval '1 second';
EXECUTE hook_pick;
SELECT count(*) FROM alerts WHERE posting;
SELECT '-- Discord says the webhook is gone: forgotten, marks cleared, the page says so';
UPDATE alerts SET posting = true, made_at = now() WHERE user_id = :ann;
EXECUTE hook_gone(:ann, decode(repeat('02', 24), 'hex'));
SELECT count(*) FROM alert_hooks;
SELECT count(*) FROM alerts WHERE posting;
CREATE TEMP TABLE nr3 (a, b, c, d, e, f, g, h, i, j, k) AS EXECUTE notes_read(:ann);
SELECT d, f, i, j FROM nr3 WHERE a = 0;
SELECT '-- setting one again clears the note; removing it is an audit entry, and nothing to remove changes nothing; setting it again makes no room for another test within the minute';
EXECUTE hook_change(:ann, 1, 1, 1, decode(repeat('03', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode(repeat('41', 30), 'hex'));
SELECT alert_hook_lost_at IS NULL FROM users WHERE id = :ann;
EXECUTE hook_change(:ann, 2, NULL, NULL, NULL, NULL, NULL);
EXECUTE hook_change(:ann, 2, NULL, NULL, NULL, NULL, NULL);
EXECUTE hook_change(:ann, 1, 1, 1, decode(repeat('04', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode(repeat('41', 30), 'hex'));
EXECUTE hook_change(:ann, 3, NULL, NULL, NULL, NULL, NULL);
SELECT action FROM audit_log WHERE action LIKE 'alert.discord%' ORDER BY id;
SQL
} > "$work/run.sql"

# shellcheck disable=SC2086
$psql -X -q -t -A -F ' | ' -v ON_ERROR_STOP=1 < "$work/run.sql" > "$work/got.txt"

cat > "$work/want.txt" <<'WANT'
-- Ann sets a webhook, then sets another: one row, two audit entries; a test asked for at once
1
1
1 | t
1
-- a second test within the minute changes nothing
0
t | t
-- the test is picked, and held five minutes
0 | t | 0 | 0 | 0 | 1 | 1 | 1 | 24 | 30
5
-- nobody else is due
-- the test posted: cleared, no turn
1
f | t | t | 0
-- Ann chooses skill queues to Discord, Bob by email only and has no webhook
2
2
-- judged: Ann's alerts marked and her turn five minutes on; Bob's not, with no webhook
 |  | 4
f | f | 1
t | t | 3
3 | 5
-- the page reads the webhook set and the Discord boxes; Bob none
2 | 0 | 1 | 2
2 | 0 | 0 | 2
-- Ann's turn: her three, oldest first
0 |  | 3 | 3 | t | 0
1 | Pilot 1 | 90000001 |  | t | 1
1 | Pilot 2 | 90000002 |  | t | 1
1 | Pilot 3 | 90000003 |  | t | 1
-- a failure tries again after a minute, five, thirty, then leaves the alerts unsent
1
1 | 1
1
2 | 5
1
3 | 30
3
1
0 | t
0
-- a webhook replaced between the read and the write keeps its own state
0 | 5 | 1
-- a post: the alerts up to the newest read unmarked; one marked since stays, with a turn
1
1
t
1
5 | 2
-- a 429 waits as long as it says
1
120 | 120
-- a test asked for during a wait waits too
1
120
-- nothing marked and no test: a drop clears the turn; with marks made since, a turn stays
1
f
1
t
-- rows that don't decode wait an hour
1
60
-- the Discord box off clears the marks
1
0
1
-- a stale mark is cleared unsent, and never listed
0 | 1 |  | 7 | 0 | 0 | 0 | 1 | 1 | \x020202020202020202020202020202020202020202020202 | \x00000000000000000000000000000000 | \x414141414141414141414141414141414141414141414141414141414141
0
-- Discord says the webhook is gone: forgotten, marks cleared, the page says so
1
0
0
2 | 0 | 2 | 2
-- setting one again clears the note; removing it is an audit entry, and nothing to remove changes nothing; setting it again makes no room for another test within the minute
1
t
1
0
1
0
alert.discord.set
alert.discord.set
alert.discord.on
alert.discord.on
alert.discord.off
alert.discord.on
alert.discord.set
alert.discord.removed
alert.discord.set
WANT

if ! diff -u "$work/want.txt" "$work/got.txt"; then
    echo "The Discord statements keep, post or forget something else than they should." >&2
    exit 1
fi
echo "The Discord statements keep, post and forget as they should."
