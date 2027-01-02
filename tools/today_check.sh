#!/bin/sh
# The front page's list of what needs the pilot (src/users/today.zig) on a real
# Postgres, at its limits: one person with 256 characters, each with a skill queue, a
# training plan, 200 finished contracts beside the ones that count, dens and operations,
# and a second person whose rows must never show. Checks what each kind of character
# reads back and that the statement stays fast on tables without statistics.
#
# Usage: sh tools/today_check.sh <groups.sql>, with PSQL naming the psql command line.
set -eu

sql=$1
psql=${PSQL:-psql}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

grep -v '^PREPARE ' "$sql" | $psql -X -q -v ON_ERROR_STOP=1 > /dev/null

# The queue's route: the third read the statement counts, right before the oldest read.
queue_route=$(grep '^PREPARE today_needs ' "$sql" | sed "s/.*x\.route = \([0-9]*\) AND x\.refused_at IS NULL), ',', coalesce.*/\1/")
test "$queue_route" -gt 0 2> /dev/null

cat > "$work/fill.sql" <<'SQL'
SET client_min_messages = warning;
WITH a AS (INSERT INTO users DEFAULT VALUES RETURNING id), b AS (INSERT INTO users DEFAULT VALUES RETURNING id)
SELECT (SELECT id FROM a) AS ann, (SELECT id FROM b) AS bob \gset
INSERT INTO characters (character_id, user_id, owner_hash, name, label)
SELECT 90000000 + n, CASE WHEN n > 256 THEN :bob ELSE :ann END, 'h' || n, 'Pilot ' || n, NULL FROM generate_series(1, 260) n;
INSERT INTO esi_tokens (character_id, version, key_id, nonce, tag, ciphertext, scopes)
SELECT 90000000 + n, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode('00', 'hex'), 8192
FROM generate_series(1, 260) n;
INSERT INTO user_features (user_id, feature) VALUES (:ann, 1), (:ann, 4), (:ann, 7), (:bob, 1);
-- Stockpiles at their limits: 29 of the person's 30 want 200 things each that nobody
-- holds, one wants nothing; the other person's one short stockpile never counts.
INSERT INTO stockpiles (user_id, name) SELECT :ann, 'Pile ' || n FROM generate_series(1, 30) n;
INSERT INTO stockpiles (user_id, name) VALUES (:bob, 'Theirs');
INSERT INTO stockpile_things (stockpile_id, type_id, wanted)
SELECT s.id, 1000 + t, 5 FROM stockpiles s CROSS JOIN generate_series(1, 200) t WHERE s.name <> 'Pile 30';
-- The queue by n % 4: none, paused (no ends), the last end within two hours with the
-- plan's first level in it, or three days ahead.
INSERT INTO character_queue (character_id, position, skill_id, level, starts_at, finishes_at)
SELECT 90000000 + n, k, CASE WHEN k = 0 THEN 3300 ELSE 3301 + k END, 1, NULL,
    CASE n % 4 WHEN 1 THEN NULL WHEN 2 THEN now() + (k + 1) * interval '40 minutes' ELSE now() + (k + 1) * interval '1 day' END
FROM generate_series(1, 260) n, generate_series(0, 2) k WHERE n % 4 <> 0 AND NOT (n % 4 = 1 AND k = 2);
INSERT INTO training_plans (character_id, skill_id, level, goal_kind)
SELECT 90000000 + n, CASE WHEN n % 4 = 2 THEN 3300 ELSE 3399 END, l, 1 FROM generate_series(1, 260) n, generate_series(1, 3) l;
-- Per character: one it issued ending within the hour, one waiting for it from someone
-- else, one it issued that is finished, and 200 more finished; and each of the first ten
-- gets one from the next of the person's own, which counts only as the issuer's, and one
-- that expired last week, still outstanding, which counts as nothing.
INSERT INTO contract_lists (corporation, owner_id, latest, shown, shown_at)
SELECT false, 90000000 + n, 1, 1, now() FROM generate_series(1, 260) n;
INSERT INTO contracts (corporation, owner_id, contract_id, read, type, status, availability, issuer_id, issuer_corporation_id,
    for_corporation, assignee_id, acceptor_id, title, price_cents, reward_cents, collateral_cents, volume, days_to_complete,
    issued_at, expires_at, seen_at)
SELECT false, 90000000 + n, n * 1000 + k, 1, 1, CASE WHEN k < 2 THEN 0 ELSE 4 END, 1,
    CASE WHEN k = 1 THEN 99 ELSE 90000000 + n END, 98000001, false, CASE WHEN k = 1 THEN 90000000 + n ELSE 0 END, 0,
    'Contract ' || k, 100, 0, 0, 1, 0, now() - interval '1 day',
    CASE WHEN k = 0 THEN now() + interval '1 hour' WHEN k = 1 THEN now() + interval '2 days' ELSE now() - interval '1 hour' END, now()
FROM generate_series(1, 260) n, generate_series(0, 202) k;
INSERT INTO contracts (corporation, owner_id, contract_id, read, type, status, availability, issuer_id, issuer_corporation_id,
    for_corporation, assignee_id, acceptor_id, title, price_cents, reward_cents, collateral_cents, volume, days_to_complete,
    issued_at, expires_at, seen_at)
SELECT false, 90000000 + n, 900000 + n * 10 + k, 1, 1, 0, 1, 90000000 + n + 1 - k, 98000001, false, 90000000 + n, 0, 'Own ' || k,
    100, 0, 0, 1, 0, now() - interval '8 days', CASE WHEN k = 0 THEN now() + interval '3 hours' ELSE now() - interval '7 days' END, now()
FROM generate_series(1, 10) n, generate_series(0, 1) k;
-- Every fifth character has a den reinforced for the hour and one that isn't; each has
-- an operation open and one completed.
INSERT INTO character_dens (character_id, den_id, planet_id, reinforced_until)
SELECT 90000000 + n, n * 10 + d, 40000000 + n, CASE WHEN d = 0 THEN now() + interval '1 hour' END
FROM generate_series(5, 260, 5) n, generate_series(0, 1) d;
INSERT INTO character_den_operations (character_id, operation_id, den_id, expires_at, state)
SELECT 90000000 + n, gen_random_uuid(), n * 10, now() + interval '1 hour', CASE WHEN o = 0 THEN 1 ELSE 3 END
FROM generate_series(1, 260) n, generate_series(0, 1) o;
SQL
printf 'INSERT INTO esi_reads (route, subject, page, expires_at, read_at, pages) SELECT %s, 90000000 + n, 0, now(), now() - interval '"'"'1 hour'"'"', 1 FROM generate_series(1, 260) n;\n' "$queue_route" >> "$work/fill.sql"

$psql -X -q -v ON_ERROR_STOP=1 < "$work/fill.sql" > /dev/null

run() {
    {
        grep '^PREPARE today_needs ' "$sql"
        printf 'SELECT id AS person, extract(epoch FROM now())::int8 AS now FROM users ORDER BY id OFFSET %s - 1 LIMIT 1 \\gset\n%s\n' "$1" "$2"
    } | $psql -X -q -tA -F '|' -v ON_ERROR_STOP=1
}
run 1 'EXECUTE today_needs(:person, :now);' > "$work/ann.txt"
run 2 'EXECUTE today_needs(:person, :now);' > "$work/bob.txt"
run 1 '\timing on
EXECUTE today_needs(:person, :now);' > "$work/timing.txt"

# Fields: 1 the character, 2 name, 3 scopes, 4 ticks, stockpiles short and timezone, 5 reads (skills, jobs,
# queue, oldest), 6 slot skill levels, 7 jobs held and done per class and the first done,
# 8 plan (left, queued), 9 queue (end, unfinished, paused), 10 contracts (ending, first,
# waiting, first), 11 dens (reinforced, until), 12 operations (open, first), 13 colonies.
field() { awk -F '|' -v id="$1" -v f="$2" '$1 == id { print $f }' "$work/ann.txt"; }
test "$(wc -l < "$work/ann.txt")" -eq 256
test "$(wc -l < "$work/bob.txt")" -eq 4
if grep -q '^9000025[7-9]|\|^90000260|' "$work/ann.txt"; then echo "FAILED: another person's characters"; exit 1; fi
test "$(field 90000004 4)" = "1,1,29,"
test "$(cut -d "|" -f 4 "$work/bob.txt" | sort -u)" = "1,0,1,"
test "$(field 90000004 9)" = ",0,0"
field 90000005 9 | grep -qx ',2,2'
field 90000006 9 | grep -qx '[0-9]*,3,0'
test "$(field 90000006 8)" = "3,1" && test "$(field 90000007 8)" = "3,0" && test "$(field 90000007 9 | cut -d, -f2)" = "3"
field 90000005 11 | grep -qx '1,[0-9]*'
test "$(field 90000006 11)" = "0,"
field 90000004 5 | grep -qx '0,0,1,[0-9]*'
test "$(field 90000004 7)" = "0,0,0,0,0,0,0,0,"
# The own contract and the expired one count as nothing for the assignee.
test "$(field 90000003 10 | cut -d, -f3)" = "1"
# Every character: one contract ending, one waiting, one operation open, no colonies.
test "$(awk -F '|' '$10 ~ /^1,[0-9]+,1,[0-9]+$/ && $12 ~ /^1,[0-9]+$/ && $13 == "f"' "$work/ann.txt" | wc -l)" -eq 256
grep '^Time: ' "$work/timing.txt"
awk '/^Time: / { if ($2 + 0 > 100) bad = 1 } END { exit bad }' "$work/timing.txt"
echo "The list reads each character's needs by key, within the limits, for the person alone."
