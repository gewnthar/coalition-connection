#!/bin/sh
# Reads CCP's real static data export with the app's own loader: starts the built server on
# an empty database, as a fresh install does, waits until every table the loader reads is
# stored, and checks the rows: enough of them, known names, and nothing that points at a
# row that isn't there. Then it waits for ESI's public prices and cost indexes, which the
# server reads two minutes after the start, and checks those too: the app's only look at
# ESI's real answers. So a change in the export's layout shows up here first, and not in
# an install.
#
# Usage: sh tools/static_data_check.sh <work folder>
#
# psql connects as the PG* variables say, as a superuser, to an empty database named
# coalition; $PSQL replaces the plain `psql`. Valkey listens on 127.0.0.1:6379 and
# $VALKEY_CLI (plain `valkey-cli` unless set) reaches it as its default user. Postgres's
# port as the server sees it, on 127.0.0.1, is $POSTGRES_PORT (5432 unless set), and
# $CA_BUNDLE is the authorities the server trusts (Ubuntu's unless set). The work folder
# must not exist yet. Run from the repository.
set -eu

work=$1
psql=${PSQL:-psql}
valkey=${VALKEY_CLI:-valkey-cli}
port=${POSTGRES_PORT:-5432}
bundle=${CA_BUNDLE:-/etc/ssl/certs/ca-certificates.crt}
# Every table src/sde/tables.zig reads, by the export's names, sorted.
expected="blueprints categories groups mapSolarSystems planetSchematics typeDogma types"
# Made up for the test, never used anywhere else: letters and digits, as the app requires.
postgres_password=madeUpStaticPostgresPassword0123456789
owner_password=madeUpStaticOwnerPassword0123456789abcd
valkey_password=madeUpStaticValkeyPassword0123456789ab

umask 077
mkdir "$work"
work=$(cd "$work" && pwd)

# The roles, as deploy/postgres/app-role.sh makes them, with the database the owner's, and
# Valkey's user, as deploy/valkey/start.sh makes it.
# shellcheck disable=SC2086 # $PSQL is a command line, split into its words.
$psql -X -q -v ON_ERROR_STOP=1 > /dev/null <<SQL
CREATE ROLE coalition_owner LOGIN PASSWORD '$owner_password';
CREATE ROLE coalition_app LOGIN PASSWORD '$postgres_password';
ALTER DATABASE coalition OWNER TO coalition_owner;
SQL
# shellcheck disable=SC2086
$valkey ACL SETUSER coalition on ">$valkey_password" resetchannels -@all \
    +hello +auth +ping +get +set +del '~login:*' '~session:*' > /dev/null

# The config: the example's, with the socket, the secrets and the CA bundle in the work
# folder. No one signs in and the database has no characters, so the static data's host
# and ESI's public prices are all the server has to ask for.
cp "$bundle" "$work/ca-bundle.pem"
printf '%s\n' "madeUpEveClientSecret0123456789" > "$work/eve-client-secret"
printf '%s\n' "$valkey_password" > "$work/valkey-password"
printf '%s\n' "$postgres_password" > "$work/postgres-password"
printf '%s\n' "$owner_password" > "$work/owner-password"
printf '\001madeUpTokenKey0123456789abcdefgh' > "$work/token-key"
sed -e "s|\"/run/coalition-connection/app.sock\"|\"$work/app.sock\"|" \
    -e "s|\.proxy_user = 101,|.proxy_user = $(id -u),|" \
    -e "s|\"/run/secrets/eve-client-secret\"|\"$work/eve-client-secret\"|" \
    -e "s|\"/run/secrets/valkey-password\"|\"$work/valkey-password\"|" \
    -e "s|\"/etc/coalition-connection/app/ca-bundle.pem\"|\"$work/ca-bundle.pem\"|" \
    -e "s|\.postgres_port = 5432,|.postgres_port = $port,|" \
    -e "s|\"/run/secrets/postgres-app-password\"|\"$work/postgres-password\"|" \
    -e "s|\"/run/secrets/token-key\"|\"$work/token-key\"|" \
    docs/config.example.zon > "$work/config.zon"

zig build --release=safe
zig-out/bin/coalition-connection migrate "$work/config.zon" "$work/owner-password"
zig-out/bin/coalition-connection "$work/config.zon" > "$work/server.out" 2> "$work/server.log" &
server=$!
trap 'kill -TERM "$server" 2> /dev/null || true' EXIT

# The loader looks a minute after the start. A failed look isn't tried again for an hour,
# so it ends the wait, and so do four minutes without another table: each takes far less.
loaded=""
waited=0
while [ "$waited" -lt 48 ] && [ "$loaded" != "$expected" ]; do
    sleep 5
    waited=$((waited + 1))
    kill -0 "$server" 2> /dev/null || break
    ! grep -q 'static data: .*; the next look is in an hour' "$work/server.log" || break
    # shellcheck disable=SC2086
    now=$($psql -X -q -tA -v ON_ERROR_STOP=1 \
        -c "SELECT string_agg(name, ' ' ORDER BY name COLLATE \"C\") FROM sde_tables")
    [ "$now" = "$loaded" ] || waited=0
    loaded=$now
done

# The price read asks two minutes after the start; a failed one waits an hour, so it ends
# the wait too.
waited=0
read_kinds=0
while [ "$waited" -lt 60 ] && [ "$read_kinds" != 2 ]; do
    kill -0 "$server" 2> /dev/null || break
    ! grep -q 'price read: ' "$work/server.log" || break
    # shellcheck disable=SC2086
    read_kinds=$($psql -X -q -tA -v ON_ERROR_STOP=1 -c "SELECT count(*) FROM industry_reads")
    [ "$read_kinds" = 2 ] || sleep 5
    waited=$((waited + 1))
done

# The industry book looks every minute and fills again once a table it reads changed, so
# a fill after the last table and the prices comes within two minutes.
waited=0
while [ "$waited" -lt 24 ]; do
    kill -0 "$server" 2> /dev/null || break
    things=$(sed -n 's/.*industry book: \([0-9]*\) things, .*/\1/p' "$work/server.log" | tail -n 1)
    [ "${things:-0}" -lt 3900 ] || break
    sleep 5
    waited=$((waited + 1))
done

echo "The loader's messages:"
grep -E 'static data:|price read:|industry book:' "$work/server.log" || echo "(none)"
echo
status=0
if [ "$loaded" != "$expected" ]; then
    echo "FAILED: loaded ${loaded:-nothing}; expected $expected"
    status=1
fi
# A table the index doesn't list, or a field that no record of a table has.
if grep -qE 'static data: (the index lists no table|no record of) ' "$work/server.log"; then
    echo "FAILED: the export no longer has something the app reads; the messages above say what"
    status=1
fi

# The rows. The least counts are about a tenth under what the export of December 2026 has.
# A type in group 0 is in CCP's placeholder, which the app doesn't keep, so in no group.
# shellcheck disable=SC2086
$psql -X -q -tA -v ON_ERROR_STOP=1 > "$work/problems" <<'SQL'
SELECT format('%s has %s rows, fewer than %s', name, found, least) FROM (VALUES
    ('types', (SELECT count(*) FROM sde_types), 48000),
    ('groups', (SELECT count(*) FROM sde_groups), 1450),
    ('categories', (SELECT count(*) FROM sde_categories), 42),
    ('planetSchematics', (SELECT count(*) FROM sde_schematics), 61),
    ('mapSolarSystems', (SELECT count(*) FROM sde_systems), 7600),
    ('blueprints', (SELECT count(*) FROM sde_blueprints), 4600),
    ('typeDogma', (SELECT count(*) FROM sde_skills), 400)
) AS t (name, found, least) WHERE found < least
UNION ALL
SELECT 'skill 3380 isn''t Industry, rank 1, needing no skill' WHERE NOT EXISTS (
    SELECT 1 FROM sde_skills k JOIN sde_types t ON t.id = k.id WHERE k.id = 3380 AND t.name = 'Industry' AND k.rank = 1
        AND k.requires = '[]')
UNION ALL
SELECT 'skill 3387, Mass Production, doesn''t need Industry; 24625 doesn''t need Mass Production' WHERE NOT EXISTS (
    SELECT 1 FROM sde_skills WHERE id = 3387 AND requires @> '[{"type_id": 3380}]') OR NOT EXISTS (
    SELECT 1 FROM sde_skills WHERE id = 24625 AND requires @> '[{"type_id": 3387}]')
UNION ALL
SELECT 'type 587 isn''t the Rifter, a published frigate of 2,500 m³ packaged' WHERE NOT EXISTS (
    SELECT 1 FROM sde_types WHERE id = 587 AND name = 'Rifter' AND group_id = 25 AND published AND volume > 0
        AND packaged_volume = 2500)
UNION ALL
SELECT 'blueprint 691 doesn''t take 32,000 of type 34 and make one 587' WHERE NOT EXISTS (
    SELECT 1 FROM sde_blueprints WHERE id = 691
        AND activities -> 'manufacturing' -> 'materials' @> '[{"type_id": 34, "quantity": 32000}]'
        AND activities -> 'manufacturing' -> 'products' = '[{"type_id": 587, "quantity": 1}]')
UNION ALL
SELECT 'formula 46209 doesn''t make 3,000 of type 16679' WHERE NOT EXISTS (
    SELECT 1 FROM sde_blueprints WHERE id = 46209
        AND activities -> 'reaction' -> 'products' = '[{"type_id": 16679, "quantity": 3000}]')
UNION ALL
SELECT 'group 25 isn''t Frigate, in category 6, Ship' WHERE NOT EXISTS (
    SELECT 1 FROM sde_groups g JOIN sde_categories c ON c.id = g.category_id
    WHERE g.id = 25 AND g.name = 'Frigate' AND c.id = 6 AND c.name = 'Ship')
UNION ALL
SELECT 'system 30000142 isn''t Jita, in high security' WHERE NOT EXISTS (
    SELECT 1 FROM sde_systems WHERE id = 30000142 AND name = 'Jita' AND security > 0.5)
UNION ALL
SELECT 'schematic 65 isn''t Superconductors, with two inputs and an output' WHERE NOT EXISTS (
    SELECT 1 FROM sde_schematics WHERE id = 65 AND name = 'Superconductors' AND cycle_time > 0
        AND jsonb_array_length(types) = 3
        AND jsonb_array_length(jsonb_path_query_array(types, '$[*] ? (@.input == true)')) = 2)
UNION ALL
SELECT 'ESI''s prices and cost indexes were not both stored' WHERE (SELECT count(*) FROM industry_reads) <> 2
UNION ALL
SELECT format('%s prices are stored, fewer than 10000', count(*)) FROM eve_prices p
JOIN industry_reads r ON r.name = 'prices' AND p.answer_id = r.answer_id HAVING count(*) < 10000
UNION ALL
SELECT format('%s cost indexes are stored, fewer than 4000', count(*)) FROM eve_cost_indexes c
JOIN industry_reads r ON r.name = 'systems' AND c.answer_id = r.answer_id HAVING count(*) < 4000
UNION ALL
SELECT 'Tritanium (34) has no adjusted price' WHERE NOT EXISTS (
    SELECT 1 FROM eve_prices p JOIN industry_reads r ON r.name = 'prices' AND p.answer_id = r.answer_id
    WHERE p.type_id = 34 AND p.adjusted_price > 0)
UNION ALL
SELECT 'Jita (30000142) has no manufacturing cost index' WHERE NOT EXISTS (
    SELECT 1 FROM eve_cost_indexes c JOIN industry_reads r ON r.name = 'systems' AND c.answer_id = r.answer_id
    WHERE c.system_id = 30000142 AND c.manufacturing > 0)
UNION ALL
SELECT format('%s published types have no name', count(*)) FROM sde_types
WHERE published AND name IS NULL HAVING count(*) > 0
UNION ALL
SELECT format('%s types are in a group that isn''t there', count(*)) FROM sde_types t
WHERE t.group_id <> 0 AND NOT EXISTS (SELECT 1 FROM sde_groups g WHERE g.id = t.group_id)
HAVING count(*) > 0
UNION ALL
SELECT format('%s groups are in a category that isn''t there', count(*)) FROM sde_groups g
WHERE NOT EXISTS (SELECT 1 FROM sde_categories c WHERE c.id = g.category_id) HAVING count(*) > 0
UNION ALL
SELECT format('%s inputs and outputs of schematics aren''t types', count(*))
FROM sde_schematics s, jsonb_array_elements(s.types) AS e
WHERE NOT EXISTS (SELECT 1 FROM sde_types t WHERE t.id = (e ->> 'type_id')::int4) HAVING count(*) > 0
UNION ALL
-- The groups src/industry/by_hand.zig names, by their English names.
SELECT format('group %s, which src/industry/by_hand.zig names, is gone from the export', n) FROM (VALUES
    ('Dreadnought'), ('Lancer Dreadnought'), ('Carrier'), ('Force Auxiliary'), ('Capital Industrial Ship'),
    ('Titan'), ('Supercarrier')
) AS g (n) WHERE NOT EXISTS (SELECT 1 FROM sde_groups WHERE name = g.n)
UNION ALL
-- The skills that add industry slots and planets, which src/industry/by_hand.zig names by ID.
SELECT format('skill %s (%s), which src/industry/by_hand.zig names, isn''t that type in the export', s.n, s.id) FROM (VALUES
    (3387, 'Mass Production'), (24625, 'Advanced Mass Production'), (3406, 'Laboratory Operation'),
    (24624, 'Advanced Laboratory Operation'), (45748, 'Mass Reactions'), (45749, 'Advanced Mass Reactions'),
    (2495, 'Interplanetary Consolidation')
) AS s (id, n) WHERE NOT EXISTS (SELECT 1 FROM sde_types WHERE id = s.id AND name = s.n)
UNION ALL
-- The decryptors src/industry/by_hand.zig names by ID.
SELECT format('decryptor %s (%s), which src/industry/by_hand.zig names, isn''t that type in the export', d.n, d.id) FROM (VALUES
    (34201, 'Accelerant Decryptor'), (34202, 'Attainment Decryptor'), (34203, 'Augmentation Decryptor'),
    (34207, 'Optimized Attainment Decryptor'), (34208, 'Optimized Augmentation Decryptor'),
    (34204, 'Parity Decryptor'), (34205, 'Process Decryptor'), (34206, 'Symmetry Decryptor')
) AS d (id, n) WHERE NOT EXISTS (SELECT 1 FROM sde_types WHERE id = d.id AND name = d.n)
UNION ALL
-- The raw materials src/industry/by_hand.zig gives the kinds of planet, by their English
-- names: each is a type, each is taken by a schematic, and every raw material a schematic
-- takes (an input no schematic makes) is one of them.
(WITH named (n) AS (VALUES
    ('Aqueous Liquids'), ('Autotrophs'), ('Base Metals'), ('Carbon Compounds'), ('Complex Organisms'),
    ('Felsic Magma'), ('Heavy Metals'), ('Ionic Solutions'), ('Microorganisms'), ('Noble Gas'),
    ('Noble Metals'), ('Non-CS Crystals'), ('Planktic Colonies'), ('Reactive Gas'), ('Suspended Plasma')
), parts AS (
    SELECT (e ->> 'type_id')::int4 AS type_id, (e ->> 'input')::bool AS input
    FROM sde_schematics s, jsonb_array_elements(s.types) AS e
), raws AS (
    SELECT DISTINCT p.type_id FROM parts p
    WHERE p.input AND NOT EXISTS (SELECT 1 FROM parts m WHERE m.type_id = p.type_id AND NOT m.input)
)
SELECT format('raw material %s, which src/industry/by_hand.zig names, isn''t a type in the export', n)
FROM named WHERE NOT EXISTS (SELECT 1 FROM sde_types WHERE name = named.n)
UNION ALL
SELECT format('raw material %s, which src/industry/by_hand.zig names, is taken by no schematic', n)
FROM named WHERE NOT EXISTS (SELECT 1 FROM raws r JOIN sde_types t ON t.id = r.type_id WHERE t.name = named.n)
UNION ALL
SELECT format('a schematic takes %s (%s), a raw material no kind of planet has in src/industry/by_hand.zig',
    coalesce(t.name, 'a type without a name'), r.type_id)
FROM raws r LEFT JOIN sde_types t ON t.id = r.type_id
WHERE t.name IS NULL OR t.name NOT IN (SELECT n FROM named));
SQL
if [ -s "$work/problems" ]; then
    sed 's/^/FAILED: /' "$work/problems"
    status=1
fi

# The industry book, filled again once the tables were loaded: its last fill's count of
# things, about a tenth under the 4,312 of December 2026, and no fill that failed.
echo "The industry book's last fill: ${things:-none} things"
if [ "${things:-0}" -lt 3900 ]; then
    echo "FAILED: the industry book holds ${things:-no} things, fewer than 3900"
    status=1
fi
# Every thing worked out once, made all the way down, after that fill: at least 4,000
# chains, about a tenth under December 2026's, and none refused.
chains=$(sed -n 's/.*industry book: \([0-9]*\) chains worked out, \([0-9]*\) refused.*/\1 \2/p' "$work/server.log" | tail -n 1)
worked=${chains% *}
refused=${chains#* }
echo "The industry book's chains: ${worked:-none} worked out, ${refused:-none} refused"
if [ "${worked:-0}" -lt 4000 ] || [ "${refused:-1}" != 0 ]; then
    echo "FAILED: fewer than 4000 chains worked out, or one was refused; the messages above name it"
    status=1
fi
# How many things made on planets each kind of planet can make alone, after that fill.
planets=$(grep -o 'industry book: [0-9]* things made on planets; .*' "$work/server.log" | tail -n 1)
echo "The planet planners: ${planets#industry book: }"
if [ -z "$planets" ] || grep -q 'things made on planets are not worked out' "$work/server.log"; then
    echo "FAILED: what each kind of planet can make wasn't worked out; the messages above say why"
    status=1
fi
if grep -qE 'industry book: (refused|[A-Z][A-Za-z]+$|the fill)' "$work/server.log"; then
    echo "FAILED: a fill of the industry book failed; the messages above say why"
    status=1
fi

# What was stored, as a table for the job's summary.
# shellcheck disable=SC2086
$psql -X -q -tA -v ON_ERROR_STOP=1 <<'SQL'
SELECT '| Table | Rows | Without a name |' UNION ALL SELECT '| --- | --: | --: |';
SELECT format('| %s | %s | %s |', name, found, nameless) FROM (
    SELECT 'types' AS name, count(*) AS found, count(*) FILTER (WHERE name IS NULL) AS nameless FROM sde_types
    UNION ALL SELECT 'groups', count(*), count(*) FILTER (WHERE name IS NULL) FROM sde_groups
    UNION ALL SELECT 'categories', count(*), count(*) FILTER (WHERE name IS NULL) FROM sde_categories
    UNION ALL SELECT 'planetSchematics', count(*), count(*) FILTER (WHERE name IS NULL) FROM sde_schematics
    UNION ALL SELECT 'mapSolarSystems', count(*), count(*) FILTER (WHERE name IS NULL) FROM sde_systems
    UNION ALL SELECT 'blueprints', count(*), 0 FROM sde_blueprints
    UNION ALL SELECT 'typeDogma (skills)', count(*), 0 FROM sde_skills
    UNION ALL SELECT 'ESI prices', count(*), 0 FROM eve_prices
    UNION ALL SELECT 'ESI cost indexes', count(*), 0 FROM eve_cost_indexes
) AS t;
SQL

trap - EXIT
kill -TERM "$server" 2> /dev/null || true
if ! wait "$server"; then
    echo "FAILED: the server didn't stop cleanly"
    status=1
fi
[ "$status" -ne 0 ] || echo "The app reads CCP's export."
exit "$status"
