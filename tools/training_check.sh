#!/bin/sh
# Training plans on a real Postgres, through the app's own statements
# (src/users/training.zig, src/esi/attributes_store.zig): a chain of made-up skills where
# each needs the one before at level 5, a goal that needs the last, added for a character
# who has some trained; the plan holds every level not trained, once, in no more than the
# limit, and a second add past the limit adds nothing. Removing a level takes out every
# level that needs it. Another person's character is never touched. Then the statements
# are timed with the most levels a plan holds, on tables without statistics.
#
# Usage: zig build groups-sql 2> groups.sql && sh tools/training_check.sh groups.sql
# $1 is what `zig build groups-sql` prints. psql connects as the PG* variables say, to an
# empty database it may change; $PSQL replaces the plain `psql`.
set -eu

sql=$1
psql=${PSQL:-psql}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# shellcheck disable=SC2086 # $PSQL is a command line, split into its words.
grep -v '^PREPARE ' "$sql" | $psql -X -q -v ON_ERROR_STOP=1 > /dev/null

# Skills 1001 to 1040: each needs the one before at level 5 (1001 needs nothing), all
# rank 2, intelligence and memory. 2001 needs 1001 at 3 and 1002 at 1. Ann has 1001 at 4.
cat > "$work/fill.sql" <<'SQL'
SET client_min_messages = warning;
WITH a AS (INSERT INTO users DEFAULT VALUES RETURNING id), b AS (INSERT INTO users DEFAULT VALUES RETURNING id)
SELECT (SELECT id FROM a) AS ann, (SELECT id FROM b) AS bob \gset
INSERT INTO characters (character_id, user_id, owner_hash, name) VALUES
    (90000001, :ann, 'h1', 'Ann'), (90000002, :ann, 'h2', 'Ann Alt'), (90000003, :bob, 'h3', 'Bob');
INSERT INTO sde_skills (id, rank, primary_attribute, secondary_attribute, requires, release)
SELECT 1000 + n, 2, 165, 166, CASE WHEN n = 1 THEN '[]'::jsonb
    ELSE jsonb_build_array(jsonb_build_object('type_id', 999 + n, 'level', 5)) END, '1'
FROM generate_series(1, 40) n;
INSERT INTO sde_skills (id, rank, primary_attribute, secondary_attribute, requires, release) VALUES
    (2001, 1, 167, 168, '[{"type_id":1001,"level":3},{"type_id":1002,"level":1}]', '1');
INSERT INTO sde_types (id, name, group_id, published, volume, capacity, release)
SELECT 1000 + n, 'Skill ' || n, 1, true, 0, 0, '1' FROM generate_series(1, 40) n;
INSERT INTO sde_types (id, name, group_id, published, volume, capacity, release) VALUES (587, 'Rifter', 1, true, 0, 0, '1');
INSERT INTO character_skills (character_id, skill_id, trained_level, active_level, skill_points) VALUES
    (90000001, 1001, 4, 4, 90510);
INSERT INTO character_attributes (character_id, charisma, intelligence, memory, perception, willpower) VALUES
    (90000001, 17, 27, 21, 20, 19);
SQL
# shellcheck disable=SC2086
$psql -X -q -v ON_ERROR_STOP=1 < "$work/fill.sql" > /dev/null

# One statement for person $1 (1 for the first, 2 for the second), its rows as text.
run() {
    # shellcheck disable=SC2086
    {
        grep '^PREPARE training_' "$sql"
        printf 'SELECT id AS person FROM users ORDER BY id OFFSET %s - 1 LIMIT 1 \\gset\n%s\n' "$1" "$2"
    } | $psql -X -q -tA -F ' ' -v ON_ERROR_STOP=1
}
count() {
    # shellcheck disable=SC2086
    $psql -X -q -tA -v ON_ERROR_STOP=1 -c "SELECT count(*) FROM training_plans WHERE character_id = $1 $2"
}

# 2001 at 2 for Ann: 1001 5 (4 is trained), 1002 1, 2001 1 and 2: four levels.
test "$(run 1 "EXECUTE training_add(:person, 90000001, '2001', '2', 587, 1);")" = "Ann"
test "$(count 90000001 '')" -eq 4
test "$(count 90000001 'AND skill_id = 1001 AND level < 5')" -eq 0
# The same again adds nothing and still has room.
test "$(run 1 "EXECUTE training_add(:person, 90000001, '2001', '2', 587, 1);")" = "Ann"
test "$(count 90000001 '')" -eq 4
# Bob can't add to Ann's character, and Ann not to Bob's.
test -z "$(run 2 "EXECUTE training_add(:person, 90000001, '1003', '1', NULL, 6);")"
test -z "$(run 1 "EXECUTE training_add(:person, 90000003, '1003', '1', NULL, 6);")"
test "$(count 90000003 '')" -eq 0
# 1030 at 5 on the alt: 30 skills of 5 levels is exactly the limit of 150.
test "$(run 1 "EXECUTE training_add(:person, 90000002, '1030', '5', NULL, 6);")" = "Ann Alt"
test "$(count 90000002 '')" -eq 150
# One more level is past it: no row, nothing added.
test -z "$(run 1 "EXECUTE training_add(:person, 90000002, '1031', '1', NULL, 6);")"
test "$(count 90000002 '')" -eq 150

# The plan reads back each level with its needs, names and the attributes.
run 1 'EXECUTE training_plan(:person, 90000001);' > "$work/plan.txt"
cat "$work/plan.txt"
test "$(wc -l < "$work/plan.txt")" -eq 4
# 2001 has no name in the types: an empty field.
grep -q '^2001 1 587 1 1 167 168 1001-3.1002-1  Rifter 17 27 21 20 19$' "$work/plan.txt"
grep -q '^1002 1 587 1 2 165 166 1001-5 Skill 2 Rifter 17 27 21 20 19$' "$work/plan.txt"
test -z "$(run 2 'EXECUTE training_plan(:person, 90000001);')"

# Taking out 1001 at 5 takes 1002 1 (it needs it) and 2001 1 and 2 (2001 needs 1002 1).
test "$(run 1 'EXECUTE training_remove(:person, 90000001, 1001, 5);')" = "Ann"
test "$(count 90000001 '')" -eq 0
# On the alt, 1010 at 3 goes with 1010 4 and 5 and everything from 1011 on.
test "$(run 1 'EXECUTE training_remove(:person, 90000002, 1010, 3);')" = "Ann Alt"
test "$(count 90000002 '')" -eq 47
test -z "$(run 2 'EXECUTE training_remove(:person, 90000002, 1001, 1);')"
test "$(count 90000002 '')" -eq 47

# Two adds at once for Bob: the first, 1020 at 5 (100 levels), holds its transaction open
# while the second, 1012 at 5 (60 levels it shares), waits on the character's lock. Once
# the first commits, the second counts its 100 levels: 160 is past the limit, so it adds
# nothing and fails nothing.
first() {
    # shellcheck disable=SC2086
    {
        grep '^PREPARE training_' "$sql"
        printf "SELECT id AS person FROM users ORDER BY id OFFSET 1 LIMIT 1 \\gset\nBEGIN;\nEXECUTE training_add(:person, 90000003, '1020', '5', NULL, 6);\nSELECT pg_sleep(2);\nCOMMIT;\n"
    } | $psql -X -q -tA -v ON_ERROR_STOP=1 > "$work/first.txt"
}
first &
sleep 1
test -z "$(run 2 "EXECUTE training_add(:person, 90000003, '1012', '5', NULL, 6);")"
wait
grep -q '^Bob$' "$work/first.txt"
test "$(count 90000003 '')" -eq 100
# Levels trained since leave the plan with the next add, and stop counting at once.
# shellcheck disable=SC2086
$psql -X -q -v ON_ERROR_STOP=1 -c "INSERT INTO character_skills (character_id, skill_id, trained_level, active_level, skill_points)
    SELECT 90000003, 1000 + n, 5, 5, 512000 FROM generate_series(1, 20) n" > /dev/null
test "$(run 2 "EXECUTE training_add(:person, 90000003, '1030', '5', NULL, 6);")" = "Bob"
test "$(count 90000003 '')" -eq 50
# A goal the static data knows nothing of adds nothing: no row.
test -z "$(run 2 "EXECUTE training_add(:person, 90000003, '9999', '1', NULL, 6);")"

# Removing the character takes its plan.
# shellcheck disable=SC2086
$psql -X -q -v ON_ERROR_STOP=1 -c 'DELETE FROM characters WHERE character_id = 90000002' > /dev/null
test "$(count 90000002 '')" -eq 0

# Timing at the limit: a fresh plan of 150 levels, read and cut back, on tables without
# statistics.
run 1 '\timing on
EXECUTE training_add(:person, 90000001, '"'"'1030'"'"', '"'"'5'"'"', NULL, 6);
EXECUTE training_plan(:person, 90000001);
EXECUTE training_remove(:person, 90000001, 1002, 1);' > "$work/timing.txt"
grep '^Time' "$work/timing.txt"
awk '/^Time/ { if ($2 + 0 > 1000) bad = 1 } END { exit bad }' "$work/timing.txt"
echo "training check: passed"
