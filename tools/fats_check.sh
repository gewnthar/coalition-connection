#!/bin/sh
# Fleet participation on a real Postgres, through the app's own statements
# (src/users/fats.zig): only a commander (a row, or a first admin) asks, and only for a
# character of theirs whose token holds the fleet scope; a fleet of 1,000 known characters
# and 24 unknown ones is stored as each person once with their count, the unknown only
# counted; a second record of the same fleet within 30 minutes is a repeat unless
# confirmed, and two at once count once; a stale ask stores nothing; a failure stores no
# record. Taking someone off and removing a record are the record's commander's or an
# admin's, each logged. A link counts a pilot once, and not after its 20 minutes. Two
# years of fleets: a person's last fleet and months read through the index, and the sweep
# deletes what is past 24 months. Who hasn't been seen reads each person's last fleet and
# months the same way. A read job's plan ticks the fleet only while an ask waits.
# The store is timed with the most members the app
# allows, on tables without statistics.
#
# Usage: zig build groups-sql 2> groups.sql && sh tools/fats_check.sh groups.sql
# $1 is what `zig build groups-sql` prints. psql connects as the PG* variables say, to an
# empty database it may change; $PSQL replaces the plain `psql`.
set -eu

sql=$1
psql=${PSQL:-psql}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# shellcheck disable=SC2086 # $PSQL is a command line, split into its words.
grep -v '^PREPARE ' "$sql" | $psql -X -q -v ON_ERROR_STOP=1 > /dev/null

q() {
    # shellcheck disable=SC2086
    $psql -X -q -tA -F ' ' -v ON_ERROR_STOP=1 -c "$1"
}
# Runs prepared statement $1 with the arguments $2.
run() {
    # shellcheck disable=SC2086
    { grep "^PREPARE $1 " "$sql"; printf 'EXECUTE %s(%s);\n' "$1" "$2"; } | $psql -X -q -tA -F ' ' -v ON_ERROR_STOP=1
}

# Users 1 to 3: a commander, a first admin (character 91000002), a pilot. Users 4 to 403
# hold the fleet's 1,000 characters, two or three each. Characters 91000001 to 91000003
# are the three's own, and the admin has 91000004 too; all but 91000002 have the fleet
# scope (65536).
cat > "$work/fill.sql" <<'SQL'
SET client_min_messages = warning;
INSERT INTO users SELECT FROM generate_series(1, 403);
INSERT INTO characters (character_id, user_id, owner_hash, name)
SELECT 91000000 + n, CASE WHEN n = 4 THEN 2 ELSE n END, 'h' || n, 'Lead ' || n FROM generate_series(1, 4) n;
INSERT INTO characters (character_id, user_id, owner_hash, name)
SELECT 92000000 + n, 4 + (n % 400), 'm' || n, 'Pilot ' || n FROM generate_series(1, 1000) n;
INSERT INTO esi_tokens (character_id, version, key_id, nonce, tag, ciphertext, scopes)
SELECT character_id, 1, 0, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), '\x01', 65536
FROM characters WHERE character_id IN (91000001, 91000003, 91000004);
INSERT INTO esi_tokens (character_id, version, key_id, nonce, tag, ciphertext, scopes)
SELECT 91000002, 1, 0, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), '\x01', 1;
INSERT INTO fleet_commanders (user_id) VALUES (1);
SQL
# shellcheck disable=SC2086
$psql -X -q -v ON_ERROR_STOP=1 < "$work/fill.sql" > /dev/null
admins="'91000002'"
t=1800000000

# Only a commander asks, for a character of theirs with the scope.
test "$(run fat_ask "3, $admins, 91000003, 'Home defense', false, $t")" = "f t t f"
test "$(run fat_ask "1, $admins, 91000002, 'Home defense', false, $t")" = "t f f f"
test "$(run fat_ask "2, $admins, 91000002, 'Home defense', false, $t")" = "t t f f"
test "$(run fat_ask "1, $admins, 91000001, 'Home defense', false, $t")" = "t t t t"
test "$(q 'SELECT count(*) FROM fleet_asks')" -eq 1

# The fleet: every known character and 24 unknown ones, in one answer.
members=$(q "SELECT string_agg(id::text, ',') FROM (SELECT character_id AS id FROM characters WHERE character_id > 92000000
    UNION ALL SELECT 93000000 + n FROM generate_series(1, 24) n) x")
store_started=$(date +%s%N)
test "$(run fat_store "91000001, 5000000001, 1::int2, '$members', $((t + 5))")" -eq 1
store_ms=$((($(date +%s%N) - store_started) / 1000000))
echo "store of 1,024 members on tables without statistics: ${store_ms} ms"
test "$store_ms" -lt 3000
test "$(q 'SELECT count(*), sum(characters), min(characters), max(characters) FROM fleet_members')" = "400 1000 2 3"
test "$(q 'SELECT unknown, recorded_by, fleet_id FROM fleet_records')" = "24 1 5000000001"
test "$(q 'SELECT outcome, record_id IS NOT NULL FROM fleet_asks')" = "1 t"
# No unknown character's ID is kept anywhere.
test "$(q "SELECT count(*) FROM fleet_members m JOIN characters c ON c.user_id = m.user_id WHERE c.character_id > 93000000")" -eq 0
# An ended ask ends no more.
test "$(run fat_store "91000001, 5000000001, 1::int2, '$members', $((t + 6))")" -eq 0

# The admin records the same fleet 10 minutes on: a repeat, then confirmed, a record.
run fat_ask "2, $admins, 91000004, 'Home defense', false, $((t + 600))" > /dev/null
test "$(run fat_store "91000004, 5000000001, 1::int2, '92000001', $((t + 601))")" -eq 1
test "$(q 'SELECT outcome FROM fleet_asks WHERE character_id = 91000004')" -eq 2
test "$(q 'SELECT count(*) FROM fleet_records')" -eq 1
run fat_ask "2, $admins, 91000004, 'Home defense', true, $((t + 620))" > /dev/null
test "$(run fat_store "91000004, 5000000001, 1::int2, '92000001', $((t + 621))")" -eq 1
test "$(q 'SELECT outcome FROM fleet_asks WHERE character_id = 91000004')" -eq 1
test "$(q 'SELECT count(*) FROM fleet_records')" -eq 2

# A stale ask stores nothing; a failure ends the ask with no record.
run fat_ask "1, $admins, 91000001, 'Roam', false, $((t + 1000))" > /dev/null
test "$(run fat_store "91000001, 5000000002, 1::int2, '92000001', $((t + 1121))")" -eq 0
run fat_ask "1, $admins, 91000001, 'Roam', false, $((t + 1200))" > /dev/null
test "$(run fat_store "91000001, 0, 3::int2, '', $((t + 1201))")" -eq 1
test "$(q 'SELECT outcome, fleet_id IS NULL, record_id IS NULL FROM fleet_asks WHERE character_id = 91000001')" = "3 t t"
test "$(q 'SELECT count(*) FROM fleet_records')" -eq 2

# Two records of one new fleet at once: the second waits on the claim and is a repeat.
run fat_ask "1, $admins, 91000001, 'Race', false, $((t + 3000))" > /dev/null
run fat_ask "2, $admins, 91000004, 'Race', false, $((t + 3000))" > /dev/null
{
    grep '^PREPARE fat_store ' "$sql"
    printf 'BEGIN;\nEXECUTE fat_store(91000001, 5000000003, 1::int2, %s, %s);\nSELECT pg_sleep(2);\nCOMMIT;\n' "'92000002'" $((t + 3001))
} > "$work/first.sql"
# shellcheck disable=SC2086
$psql -X -q -tA -v ON_ERROR_STOP=1 < "$work/first.sql" > "$work/first.out" &
first=$!
sleep 1
test "$(run fat_store "91000004, 5000000003, 1::int2, '92000002', $((t + 3001))")" -eq 1
wait "$first"
test "$(q 'SELECT count(*) FROM fleet_records WHERE fleet_id = 5000000003')" -eq 1
test "$(q 'SELECT outcome FROM fleet_asks ORDER BY character_id')" = "$(printf '1\n2')"

# Taking someone off and removing a record: the record's commander or an admin, logged.
record=$(q 'SELECT min(id) FROM fleet_records')
test "$(run fat_remove_person "3, $admins, $record, 'Pilot 400'")" -eq 0
test "$(run fat_remove_person "1, $admins, $record, 'Nobody'")" -eq 0
test "$(run fat_remove_person "1, $admins, $record, 'Pilot 400'")" -eq 1
test "$(run fat_remove_person "1, $admins, $record, 'Pilot 800'")" -eq 0
test "$(q "SELECT count(*) FROM audit_log WHERE action = 'fat.person_removed' AND subject_user_id = 4 AND detail = 'fleet $record: Home defense'")" -eq 1
second=$(q 'SELECT max(id) FROM fleet_records WHERE fleet_id = 5000000001')
test "$(run fat_remove_record "1, '', $second")" -eq 0
test "$(run fat_remove_record "2, $admins, $second")" -eq 1
test "$(q "SELECT count(*) FROM audit_log WHERE action = 'fat.record_removed'")" -eq 1
test "$(q "SELECT count(*) FROM fleet_members WHERE record_id = $second")" -eq 0

# Giving and taking the permission, logged once each way.
# Only a first admin may: a commander who isn't one changes nothing and is told so.
test "$(run fat_set_commander "1, $admins, 3, true")" -eq -1
test "$(run fat_set_commander "2, $admins, 3, true")" -eq 1
test "$(run fat_set_commander "2, $admins, 3, true")" -eq 0
test "$(run fat_set_commander "1, $admins, 3, false")" -eq -1
test "$(run fat_set_commander "2, $admins, 3, false")" -eq 1
test "$(run fat_set_commander "2, $admins, 999999, true")" -eq 0
test "$(q "SELECT string_agg(action, ' ' ORDER BY id) FROM audit_log WHERE action LIKE 'fleet_commander.%'")" = "fleet_commander.given fleet_commander.taken"

# A link: only a commander makes one; a pilot is counted once, and not after 20 minutes.
hash="'\\x$(printf '6b%.0s' $(seq 1 32))'"
test -z "$(run fat_make_link "3, $admins, 'Comms down', $hash::bytea, $((t + 4000))")"
link=$(run fat_make_link "1, $admins, 'Comms down', $hash::bytea, $((t + 4000))")
test -n "$link"
test "$(run fat_join "3, $hash::bytea, $((t + 4010))")" = "Comms down t"
test "$(run fat_join "3, $hash::bytea, $((t + 4020))")" = "Comms down f"
test -z "$(run fat_join "4, $hash::bytea, $((t + 4000 + 1200))")"
test "$(q "SELECT count(*) FROM fleet_members WHERE record_id = $link")" -eq 1

# Two years of fleets, two a day with 50 people each, for the reads and the sweep.
cat > "$work/years.sql" <<SQL
SET client_min_messages = warning;
INSERT INTO fleet_records (fleet_id, name, recorded_at, recorded_by, unknown)
SELECT 6000000000 + n, 'Fleet ' || n, to_timestamp($t - n * 43200), 1, 0 FROM generate_series(1, 1500) n;
INSERT INTO fleet_members (record_id, user_id, recorded_at, characters)
SELECT r.id, 4 + ((r.id * 7 + k) % 400), r.recorded_at, 1 FROM fleet_records r, generate_series(1, 50) k
WHERE r.fleet_id > 6000000000 ON CONFLICT DO NOTHING;
SQL
# shellcheck disable=SC2086
$psql -X -q -v ON_ERROR_STOP=1 < "$work/years.sql" > /dev/null
# The account page's read (src/users/account.zig) gives a person their last fleet and 12
# months, through the members' index.
mine_started=$(date +%s%N)
run time_read_account "10" > /dev/null
mine_ms=$((($(date +%s%N) - mine_started) / 1000000))
echo "a person's fleets among $(q 'SELECT count(*) FROM fleet_members') member rows: ${mine_ms} ms"
test "$mine_ms" -lt 1000
{ grep '^PREPARE time_read_account ' "$sql"; printf 'EXPLAIN EXECUTE time_read_account(10);\n'; } | $psql -X -q -tA > "$work/plan.out"
grep -q 'fleet_members_user' "$work/plan.out"
if grep -q 'Seq Scan on fleet_members' "$work/plan.out"; then
    echo "FAILED: a person's fleets read the whole members table" >&2
    exit 1
fi

# The sweep deletes what is past 24 months, a batch at a time, oldest first.
old=$(q "SELECT count(*) FROM fleet_records WHERE recorded_at < to_timestamp($t) - interval '24 months'")
test "$old" -gt 0
deleted=$(run fat_sweep "$t")
test "$deleted" -eq "$((old < 1000 ? old : 1000))"
while [ "$(run fat_sweep "$t")" -gt 0 ]; do :; done
test "$(q "SELECT count(*) FROM fleet_records WHERE recorded_at < to_timestamp($t) - interval '24 months'")" -eq 0
test "$(q "SELECT count(*) FROM fleet_members m WHERE NOT EXISTS (SELECT 1 FROM fleet_records r WHERE r.id = m.record_id)")" -eq 0
run fat_sweep "$((t + 90000))" > /dev/null
test "$(q 'SELECT count(*) FROM fleet_asks') $(q 'SELECT count(*) FROM fleet_claims') $(q 'SELECT count(*) FROM fleet_links')" = "0 0 0"
# Who hasn't been seen, by a FAT (src/admin/inactivity.zig): each person with a main is
# listed, with their last fleet, when recording began, and their fleets this month and last
# in EVE time, each as the members table says (a join counts at its record's time); by a FAT, someone with none counts from when
# recording began. The reads go through the members' index.
q "UPDATE users SET main_character_id = 91000000 + id WHERE id BETWEEN 1 AND 3" > /dev/null
inactive() {
    # shellcheck disable=SC2086
    { grep '^PREPARE time_inactive ' "$sql"; printf 'EXECUTE time_inactive(%s);\n' "$1"; } | $psql -X -q -tA -F '|' -v ON_ERROR_STOP=1
}
now=$((t + 5000))
inactive "$now, 60, 0, 3" | cut -d '|' -f 1,10,15-18 > "$work/inactive.out"
test "$(wc -l < "$work/inactive.out")" -eq 3
month="date_trunc('month', to_timestamp($now) AT TIME ZONE 'UTC') AT TIME ZONE 'UTC'"
last="(date_trunc('month', to_timestamp($now) AT TIME ZONE 'UTC') - interval '1 month') AT TIME ZONE 'UTC'"
q "SELECT c.name || '|' || u.id || '|' || coalesce(extract(epoch FROM (SELECT max(recorded_at) FROM fleet_members m WHERE m.user_id = u.id))::int8::text, '') || '|' ||
    (SELECT extract(epoch FROM min(recorded_at))::int8 FROM fleet_records) || '|' ||
    (SELECT count(*) FROM fleet_members m WHERE m.user_id = u.id AND m.recorded_at >= $month) || '|' ||
    (SELECT count(*) FROM fleet_members m WHERE m.user_id = u.id AND m.recorded_at >= $last AND m.recorded_at < $month)
    FROM users u JOIN characters c ON c.character_id = u.main_character_id ORDER BY u.id" | sort > "$work/expected.out"
test "$(sort "$work/inactive.out")" = "$(cat "$work/expected.out")"
grep -q "^Lead 3|3|$((t + 4000))|" "$work/inactive.out"
# By a FAT over the last 4,000 seconds: Lead 3's fleet counts, so only the others are listed.
inactive "$now, 4000, 0, 3" | cut -d '|' -f 1 > "$work/unseen.out"
grep -q '^Lead 2$' "$work/unseen.out"
if grep -q '^Lead 3$' "$work/unseen.out"; then
    echo "FAILED: a fleet within the days didn't count as seen by a FAT" >&2
    exit 1
fi
{ grep '^PREPARE time_inactive ' "$sql"; printf 'EXPLAIN EXECUTE time_inactive(%s, 60, 0, 3);\n' "$now"; } | $psql -X -q -tA > "$work/plan.out"
grep -q 'fleet_members_user' "$work/plan.out"
if grep -q 'Seq Scan on fleet_members' "$work/plan.out"; then
    echo "FAILED: who hasn't been seen read the whole members table" >&2
    exit 1
fi

# The fleets page's read (src/users/fats_page.zig): the permission, the person's characters
# with their scope and last ask, and the records they may change, newest first, at most 20;
# an admin sees everyone's.
run fat_page "1, $admins, $t" > "$work/page.out"
test "$(head -n 1 "$work/page.out")" = "0 1 0 0 0 "
grep -q '^1 91000001 65536 ' "$work/page.out"
test "$(grep -c '^2 ' "$work/page.out")" -le 20
test "$(run fat_page "3, $admins, $t" | head -n 1)" = "0 0 0 0 0 "
test "$(run fat_page "3, $admins, $t" | grep -c '^2 ')" -eq 0
test "$(run fat_page "2, $admins, $t" | head -n 1)" = "0 1 1 0 0 "
test "$(run fat_page "2, $admins, $t" | grep -c '^2 ')" -eq 20

# A read job's plan (src/esi/character_store.zig) sets fleet participation's bit, 9, only
# while an ask of the character waits, whatever the person ticked: none, a waiting one, an
# ended one, a stale one.
q "INSERT INTO user_features (user_id, feature) VALUES (1, 1), (1, 9)" > /dev/null
ticked() { run character_plan "91000001, 1" | cut -d ' ' -f 8; }
test "$(ticked)" -eq 2
q "INSERT INTO fleet_asks (character_id, user_id, name, confirm, asked_at) VALUES (91000001, 1, 'Plan', false, now())" > /dev/null
test "$(ticked)" -eq 514
q "UPDATE fleet_asks SET outcome = 3 WHERE character_id = 91000001" > /dev/null
test "$(ticked)" -eq 2
q "UPDATE fleet_asks SET outcome = NULL, asked_at = now() - interval '121 seconds' WHERE character_id = 91000001" > /dev/null
test "$(ticked)" -eq 2
# Without the person's own tick, a waiting ask still reads the fleet: the ask is the tick.
q "UPDATE fleet_asks SET asked_at = now(); DELETE FROM user_features WHERE user_id = 1 AND feature = 9" > /dev/null
test "$(ticked)" -eq 514
q "DELETE FROM fleet_asks; DELETE FROM user_features WHERE user_id = 1" > /dev/null
echo "fleet participation: every check passed"
