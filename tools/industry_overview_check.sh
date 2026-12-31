#!/bin/sh
# The industry overview on a real Postgres, through the app's own statements
# (src/users/industry.zig): one person with the most characters the limits allow, each
# with the seven slot skills, 64 jobs (every class, an unknown activity, paused, ready and
# past their end, and a delivered one that holds no slot) and six colonies, and another
# person whose rows never show. The counts are checked for one character, the jobs list
# stops one past its limit, the soonest end first, and the three statements are timed on
# tables without statistics.
#
# Usage: zig build groups-sql 2> groups.sql && sh tools/industry_overview_check.sh groups.sql
# $1 is what `zig build groups-sql` prints. psql connects as the PG* variables say, to an
# empty database it may change; $PSQL replaces the plain `psql`.
set -eu

sql=$1
psql=${PSQL:-psql}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# shellcheck disable=SC2086 # $PSQL is a command line, split into its words.
grep -v '^PREPARE ' "$sql" | $psql -X -q -v ON_ERROR_STOP=1 > /dev/null

grep '^PREPARE \(industry_who\|industry_jobs\|planets_lines\|build_slots\) ' "$sql" > "$work/fill.sql"
cat >> "$work/fill.sql" <<'SQL'
SET client_min_messages = warning;
WITH a AS (INSERT INTO users DEFAULT VALUES RETURNING id), b AS (INSERT INTO users DEFAULT VALUES RETURNING id)
SELECT (SELECT id FROM a) AS ann, (SELECT id FROM b) AS bob \gset
INSERT INTO characters (character_id, user_id, owner_hash, name, label)
SELECT 90000000 + n, CASE WHEN n > 256 THEN :bob ELSE :ann END, 'h' || n, 'Pilot ' || n,
    CASE WHEN n % 3 = 0 THEN NULL ELSE 'Label ' || n % 3 END FROM generate_series(1, 260) n;
INSERT INTO esi_tokens (character_id, version, key_id, nonce, tag, ciphertext, scopes)
SELECT 90000000 + n, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode('00', 'hex'), 8192
FROM generate_series(1, 260) n;
INSERT INTO user_features (user_id, feature) VALUES (:ann, 1), (:ann, 4), (:ann, 7), (:bob, 1), (:bob, 7);
INSERT INTO character_skills (character_id, skill_id, trained_level, active_level, skill_points)
SELECT 90000000 + n, s, 5, (n + s) % 6, 1000 FROM generate_series(1, 260) n,
    unnest(ARRAY[3387, 24625, 3406, 24624, 45748, 45749, 2495, 3300]) s;
-- Per character: 20 manufacturing, 30 science, 10 reactions, 2 of activity 42, one
-- delivered; of those, the first of each kind ready, and 3 of the manufacturing ones past
-- their end but still active.
INSERT INTO character_industry_jobs (character_id, job_id, activity, blueprint_type_id, product_type_id, runs, starts_at, ends_at, status)
SELECT 90000000 + n, n * 100 + j,
    CASE WHEN j < 20 THEN 1 WHEN j < 50 THEN (ARRAY[3, 4, 5, 7, 8])[j % 5 + 1] WHEN j < 60 THEN 9 + 2 * (j % 2) WHEN j < 62 THEN 42 ELSE 1 END,
    691, CASE WHEN j % 4 = 0 THEN NULL ELSE 587 END, 1 + j, now() - interval '1 day',
    CASE WHEN j IN (1, 2, 3, 63) THEN now() - j * interval '1 minute' ELSE now() + (n * 64 + j) * interval '1 minute' END,
    CASE WHEN j IN (0, 20, 50, 60) THEN 4 WHEN j = 62 THEN 2 WHEN j = 63 THEN 3 ELSE 0 END
FROM generate_series(1, 260) n, generate_series(0, 63) j;
INSERT INTO character_planets (character_id, shown, latest, shown_at)
SELECT 90000000 + n, 1, 1, now() FROM generate_series(1, 260) n;
INSERT INTO planet_colonies (character_id, read, planet_id, planet_type, system_id, level, last_update)
SELECT 90000000 + n, 1, 40000000 + n * 10 + k, k % 8, 30000142, 4, now() - interval '1 hour'
FROM generate_series(1, 260) n, generate_series(1, 6) k;
INSERT INTO planet_pins (character_id, read, planet_id, pin_id, type_id, schematic_id, last_cycle_start, product_type_id,
    cycle_s, qty_per_cycle, expiry_at)
SELECT 90000000 + n, 1, 40000000 + n * 10 + k, 1000000000 + (n * 10 + k) * 100 + p, 2400 + p,
    CASE WHEN p >= 2 THEN 65 END, CASE WHEN p >= 2 THEN now() - interval '20 minutes' END,
    CASE WHEN p < 2 THEN 2268 + p END, CASE WHEN p < 2 THEN 1800 END, CASE WHEN p < 2 THEN 5000 END,
    CASE WHEN p < 2 THEN now() + (k - 3) * interval '1 hour' END
FROM generate_series(1, 260) n, generate_series(1, 6) k, generate_series(0, 3) p;
SQL

# The industry jobs' route, as the Build page's slots statement names it: odd characters'
# jobs were read.
route=$(grep '^PREPARE build_slots ' "$sql" | sed 's/.*x\.route = \([0-9]*\) .*/\1/')
printf 'INSERT INTO esi_reads (route, subject, page, expires_at, read_at) SELECT %s, 90000000 + n, 0, now(), now() FROM generate_series(1, 260, 2) n;\n' "$route" >> "$work/fill.sql"

# shellcheck disable=SC2086 # $PSQL is a command line, split into its words.
$psql -X -q -v ON_ERROR_STOP=1 < "$work/fill.sql" > /dev/null

# One statement for person $1 (1 for the first, 2 for the second), its rows as text.
run() {
    # shellcheck disable=SC2086
    {
        grep '^PREPARE \(industry_who\|industry_jobs\|planets_lines\|build_slots\) ' "$sql"
        printf 'SELECT id AS person, extract(epoch FROM now())::int8 AS now FROM users ORDER BY id OFFSET %s - 1 LIMIT 1 \\gset\n%s\n' "$1" "$2"
    } | $psql -X -q -tA -F ' ' -v ON_ERROR_STOP=1
}
run 1 'EXECUTE industry_who(:person, :now);' > "$work/who.txt"
run 1 'EXECUTE industry_jobs(:person, :now);' > "$work/jobs.txt"
run 2 'EXECUTE industry_who(:person, :now);' > "$work/bob.txt"
run 1 'EXECUTE build_slots(:person);' > "$work/slots.txt"
run 2 'EXECUTE build_slots(:person);' > "$work/bob_slots.txt"
run 1 '\timing on
EXECUTE industry_who(:person, :now);
EXECUTE industry_jobs(:person, :now);
EXECUTE planets_lines(:person);
EXECUTE build_slots(:person);' > "$work/timing.txt"

# Columns: id, name, label, scopes, timezone, two ticks, two esi_reads rows (3 each), the 7
# levels, then held and done per class (manufacturing, science, reactions, unknown), then
# the training plan's levels left (none here).
test "$(wc -l < "$work/who.txt")" -eq 256
test "$(wc -l < "$work/bob.txt")" -eq 4
# Character 90000004: held 21 (the paused one holds its slot, the delivered one not), 30,
# 10 and 2; done 4 (not the paused one: its end moves while it waits), 1, 1 and 1.
line=$(grep '^90000004 ' "$work/who.txt")
echo "$line"
counts=$(echo "$line" | awk '{ n = NF - 1; print $(n-7), $(n-6), $(n-5), $(n-4), $(n-3), $(n-2), $(n-1), $n }')
test "$(echo "$line" | awk '{ print $NF }')" = "0"
test "$counts" = "21 30 10 2 4 1 1 1"
# Labels first, none last, each group by name.
head -1 "$work/who.txt" | grep -q 'Label 1'
tail -1 "$work/who.txt" | grep -q '^90000099 Pilot 99  8192'
test "$(wc -l < "$work/jobs.txt")" -eq 1001
# The Build page's slots: the same counts held by key, and jobs not read without a read.
test "$(wc -l < "$work/slots.txt")" -eq 256
test "$(wc -l < "$work/bob_slots.txt")" -eq 4
grep -qx '90000004 21 30 10 t f' "$work/slots.txt"
grep -qx '90000005 21 30 10 t t' "$work/slots.txt"
# The soonest end first: the paused jobs, whose old ends passed longest ago, lead.
head -1 "$work/jobs.txt" | grep -q '^900000[0-9]* 1 3 '
if grep -q '^9000025[7-9]\|^90000260' "$work/jobs.txt"; then echo "FAILED: another person's jobs"; exit 1; fi
grep '^Time: ' "$work/timing.txt"
awk '/^Time: / { if ($2 + 0 > 500) bad = 1 } END { exit bad }' "$work/timing.txt"
echo "The industry overview reads every count by key, within the limits, in order."
