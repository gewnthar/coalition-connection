#!/bin/sh
# The speed test's query plans, on a real Postgres: loads the schema and the filled database
# (tools/speed_seed.sql), explains every statement the app sends, and fails on a statement
# that reads a whole table growing with people or characters, or a table left without rows
# (tools/speed_plans.zig says which are listed, and why). It plans every statement on the
# tables just filled, with autovacuum off them, and again after VACUUM ANALYZE, and both
# must pass.
#
# Usage: sh tools/speed_plans.sh <work folder>
# psql connects as the PG* variables say, to an empty database it may fill; $PSQL replaces
# the plain `psql` (for instance with a `docker exec -i ... psql`). Run from the repository.
set -eu

work=$1
psql=${PSQL:-psql}

zig build speed-sql --release=safe -- schema 2> "$work/schema.sql"
zig build speed-sql --release=safe -- plans 2> "$work/plans.sql"
# shellcheck disable=SC2086 # $PSQL is a command line, split into its words.
$psql -X -q -v ON_ERROR_STOP=1 < "$work/schema.sql" > /dev/null
# Autovacuum stays off the tables, so the first round sees only what the seed analyzed.
# shellcheck disable=SC2086
echo "DO \$\$ DECLARE t text; BEGIN FOR t IN SELECT tablename FROM pg_tables WHERE schemaname = 'public' LOOP
EXECUTE format('ALTER TABLE %I SET (autovacuum_enabled = false)', t); END LOOP; END \$\$;" | $psql -X -q -v ON_ERROR_STOP=1 > /dev/null
# shellcheck disable=SC2086
$psql -X -q -v ON_ERROR_STOP=1 < tools/speed_seed.sql > /dev/null
# Twice: on tables just filled, as before autovacuum has looked at them, and after VACUUM
# ANALYZE, as after it has. A plan may differ between the two.
# shellcheck disable=SC2086
$psql -X -q -tA -v ON_ERROR_STOP=1 < "$work/plans.sql" > "$work/plans.txt"
zig build speed-sql --release=safe -- check "$work/plans.txt"
# shellcheck disable=SC2086
echo "VACUUM ANALYZE;" | $psql -X -q -v ON_ERROR_STOP=1 > /dev/null
# shellcheck disable=SC2086
$psql -X -q -tA -v ON_ERROR_STOP=1 < "$work/plans.sql" > "$work/plans_analyzed.txt"
zig build speed-sql --release=safe -- check "$work/plans_analyzed.txt"
echo "Every statement's plan reads only what it needs, before and after VACUUM ANALYZE."
