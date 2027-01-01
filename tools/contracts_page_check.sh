#!/bin/sh
# The contracts and projects pages on a real Postgres, through the app's own statements
# (src/users/contracts.zig): a person's own contracts across their characters, one shared
# by two of them shown once, open first and then by end; the filter by character, type
# and state; pages of rows with the count of all. The corporations' contracts and
# projects seen only through a member now whose token, tick and read may see them
# (src/users/corp_sight.zig): not through a character without the scope, nor one whose
# read EVE refused, nor one that left. Last, each statement timed with a quarter of a
# million contracts for one person, far past real use, since EVE lists about a month.
#
# Usage: zig build groups-sql 2> groups.sql && sh tools/contracts_page_check.sh groups.sql
# $1 is what `zig build groups-sql` prints. psql connects as the PG* variables say, to an
# empty database it may change (its people are numbered from 1); $PSQL replaces the plain
# `psql`.
set -eu

sql=$1
psql=${PSQL:-psql}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# The scopes the rule asks for, as the statements name them.
corp=$(grep '^PREPARE contracts_page_rows' "$sql" | sed -n 's/.*st\.scopes & \([0-9]*\) = .*/\1/p')
proj=$(grep '^PREPARE projects_page_rows' "$sql" | sed -n 's/.*st\.scopes & \([0-9]*\) = .*/\1/p')
both=$((corp + proj))

# shellcheck disable=SC2086 # $PSQL is a command line, split into its words.
grep -v '^PREPARE ' "$sql" | $psql -X -q -v ON_ERROR_STOP=1 > /dev/null

# shellcheck disable=SC2086 # $PSQL is a command line, split into its words.
{
    grep '^PREPARE ' "$sql"
    echo "\\set corp $corp"
    echo "\\set both $both"
    cat <<'SQL'
WITH a AS (INSERT INTO users DEFAULT VALUES RETURNING id), b AS (INSERT INTO users DEFAULT VALUES RETURNING id)
SELECT (SELECT id FROM a) AS ann, (SELECT id FROM b) AS bob \gset
INSERT INTO characters (character_id, user_id, owner_hash, name, corporation_id)
SELECT 90000000 + n, CASE WHEN n = 4 THEN :bob ELSE :ann END, 'h' || n, 'Pilot ' || n,
    CASE WHEN n = 3 THEN 98000002 ELSE 98000001 END FROM generate_series(1, 4) n;
INSERT INTO esi_tokens (character_id, version, key_id, nonce, tag, ciphertext, scopes)
SELECT 90000000 + n, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode('00', 'hex'),
    CASE n WHEN 1 THEN :both WHEN 4 THEN :corp ELSE 1 END FROM generate_series(1, 4) n;
INSERT INTO user_features (user_id, feature) VALUES (:ann, 5), (:ann, 6), (:bob, 5);
INSERT INTO eve_names (id, category, name, read_at, due_at) VALUES (98000001, 'corporation', 'Corp <One>', now(), now());
INSERT INTO contract_lists (corporation, owner_id, latest) VALUES
    (false, 90000001, 1), (false, 90000002, 1), (true, 98000001, 1), (true, 98000002, 1);
INSERT INTO contracts (corporation, owner_id, contract_id, read, type, status, availability, issuer_id, issuer_corporation_id,
    for_corporation, assignee_id, acceptor_id, title, price_cents, reward_cents, collateral_cents, volume, days_to_complete,
    issued_at, expires_at) VALUES
    (false, 90000001, 1, 1, 1, 0, 1, 90000001, 98000001, false, 90000002, 0, 'Shared <one>', 100, 0, 0, 1.5, 0, now(), now() + interval '2 days'),
    (false, 90000002, 1, 1, 1, 0, 1, 90000001, 98000001, false, 90000002, 0, 'Shared <one>', 100, 0, 0, 1.5, 0, now(), now() + interval '2 days'),
    (false, 90000001, 2, 1, 1, 4, 1, 90000001, 98000001, false, 0, 90000009, 'Done', 0, 0, 0, 0, 0, now(), now() - interval '1 day'),
    (false, 90000001, 3, 1, 3, 1, 1, 90000009, 98000009, false, 90000001, 90000001, 'Haul', 0, 50000, 900000, 12345.678, 3, now(), now() + interval '1 day'),
    (true, 98000001, 10, 1, 1, 0, 2, 90000004, 98000001, true, 0, 0, 'Corp sale', 500, 0, 0, 1, 0, now(), now() + interval '3 days'),
    (true, 98000002, 20, 1, 1, 0, 2, 90000003, 98000002, true, 0, 0, 'Other corp', 500, 0, 0, 1, 0, now(), now() + interval '3 days');
INSERT INTO project_lists (corporation_id, latest) VALUES (98000001, 1), (98000002, 1);
INSERT INTO projects (corporation_id, project_id, name, state, current, desired, reward_cents, remaining_cents, changed_at, ends_at, ended_at)
VALUES (98000001, gen_random_uuid(), 'Done one', 3, 10, 10, 100, 0, now(), now() - interval '1 day', now()),
       (98000001, gen_random_uuid(), 'Mine ore', 1, 4, 10, 1000, 600, now(), now() + interval '5 days', NULL),
       (98000002, gen_random_uuid(), 'Hidden', 1, 1, 2, 1, 1, now(), NULL, NULL);
SELECT '-- own: the shared one once, open by end, then the finished; every row counts all';
EXECUTE contracts_page_rows(:ann, false, 0, -1, 0, 0);
SELECT '-- the filter: a character, a type, the finished, and a page past the first';
EXECUTE contracts_page_rows(:ann, false, 90000002, -1, 0, 0);
EXECUTE contracts_page_rows(:ann, false, 0, 3, 0, 0);
EXECUTE contracts_page_rows(:ann, false, 0, -1, 2, 0);
EXECUTE contracts_page_rows(:ann, false, 0, -1, 0, 2);
SELECT '-- corporation: only the one a member with the scope sees, never another person''s own';
EXECUTE contracts_page_rows(:ann, true, 0, -1, 0, 0);
EXECUTE contracts_page_rows(:bob, false, 0, -1, 0, 0);
SELECT '-- projects: active first, of the corporation seen alone';
EXECUTE projects_page_rows(:ann);
SELECT '-- a refused corporation read shows nothing of it';
INSERT INTO esi_reads (route, subject, page, expires_at, refused_at) VALUES (18, 90000001, 0, now(), now());
EXECUTE contracts_page_rows(:ann, true, 0, -1, 0, 0);
DELETE FROM esi_reads;
SELECT '-- a character that left: nothing of the old corporation, which another member still keeps';
UPDATE characters SET corporation_id = 98000003 WHERE character_id = 90000001;
EXECUTE contracts_page_rows(:ann, true, 0, -1, 0, 0);
EXECUTE projects_page_rows(:ann);
SELECT count(*) FROM contracts WHERE corporation AND owner_id = 98000001;
SELECT '-- the who lists name the person''s characters alone';
EXECUTE contracts_page_who(:ann) \g /dev/null
EXECUTE projects_page_who(:bob);
SELECT '-- far past real use: 256 characters, each with 1,000 contracts, in 2,000 corporations, no statistics';
CREATE TEMP TABLE bulk AS WITH u AS (INSERT INTO users SELECT FROM generate_series(1, 2000) RETURNING id)
SELECT id, row_number() OVER (ORDER BY id) AS n FROM u;
SELECT id AS heavy FROM bulk WHERE n = 1000 \gset
INSERT INTO characters (character_id, user_id, owner_hash, name, corporation_id)
SELECT 91000000 + n * 1000 + c, CASE WHEN c = 0 THEN id ELSE :heavy END, 'x', 'Bulk ' || n || ' ' || c, 97000000 + n
FROM bulk, generate_series(0, 255) c WHERE c = 0 OR n = 1000;
INSERT INTO user_features (user_id, feature) SELECT id, f FROM bulk, (VALUES (5), (6)) v(f);
INSERT INTO esi_tokens (character_id, version, key_id, nonce, tag, ciphertext, scopes)
SELECT character_id, 1, 1, decode(repeat('00', 24), 'hex'), decode(repeat('00', 16), 'hex'), decode('00', 'hex'), :both FROM characters
WHERE character_id >= 91000000;
INSERT INTO contract_lists (corporation, owner_id, latest) SELECT false, character_id, 1 FROM characters WHERE user_id = :heavy
UNION ALL SELECT true, 97000000 + n, 1 FROM bulk;
INSERT INTO contracts (corporation, owner_id, contract_id, read, type, status, availability, issuer_id, issuer_corporation_id,
    for_corporation, assignee_id, acceptor_id, title, price_cents, reward_cents, collateral_cents, volume, days_to_complete,
    issued_at, expires_at)
SELECT false, c.character_id, c.character_id * 10000 % 2000000000 + k, 1, k % 5, k % 10, 1, c.character_id, 1, false, 0, 0, repeat('t', 200),
    0, 0, 0, 1, 0, now(), now() + k * interval '1 minute' FROM characters c, generate_series(1, 1000) k WHERE c.user_id = :heavy;
INSERT INTO contracts (corporation, owner_id, contract_id, read, type, status, availability, issuer_id, issuer_corporation_id,
    for_corporation, assignee_id, acceptor_id, title, price_cents, reward_cents, collateral_cents, volume, days_to_complete,
    issued_at, expires_at)
SELECT true, 97000000 + n, 1000000000 + n * 1000 + k, 1, 1, 0, 2, 1, 1, true, 0, 0, 'c', 0, 0, 0, 1, 0, now(), now()
FROM bulk, generate_series(1, 100) k;
INSERT INTO project_lists (corporation_id, latest) SELECT 97000000 + n, 1 FROM bulk;
INSERT INTO projects (corporation_id, project_id, name, state, current, desired, reward_cents, remaining_cents, changed_at, ends_at, ended_at)
SELECT 97000000 + n, gen_random_uuid(), 'p', 1, 0, 1, 0, 0, now(), now(), NULL FROM bulk, generate_series(1, 100);
CREATE TEMP TABLE timed (name text, ms numeric);
CREATE FUNCTION pg_temp.timed(name text, started timestamptz) RETURNS void LANGUAGE sql AS
$$ INSERT INTO timed VALUES (name, extract(epoch FROM clock_timestamp() - started) * 1000) $$;
SELECT clock_timestamp() AS t0 \gset
EXECUTE contracts_page_who(:heavy) \g /dev/null
SELECT pg_temp.timed('who', :'t0');
SELECT clock_timestamp() AS t0 \gset
EXECUTE contracts_page_rows(:heavy, false, 0, -1, 0, 0) \g /dev/null
SELECT pg_temp.timed('own', :'t0');
SELECT clock_timestamp() AS t0 \gset
EXECUTE contracts_page_rows(:heavy, false, 0, -1, 0, 100000) \g /dev/null
SELECT pg_temp.timed('own_far', :'t0');
SELECT clock_timestamp() AS t0 \gset
EXECUTE contracts_page_rows(:heavy, true, 0, -1, 0, 0) \g /dev/null
SELECT pg_temp.timed('corp', :'t0');
SELECT clock_timestamp() AS t0 \gset
EXECUTE projects_page_rows(:heavy) \g /dev/null
SELECT pg_temp.timed('projects', :'t0');
SELECT name, ms < 2500 FROM timed ORDER BY name;
SQL
} | $psql -X -q -tA -v ON_ERROR_STOP=1 -v ann=0 > "$work/got.txt"

cat > "$work/want.txt" <<'WANT'
-- own: the shared one once, open by end, then the finished; every row counts all
3|Pilot 1|3|Haul|90000009||90000001|Pilot 1|90000001|Pilot 1|0|50000|900000|1234568|1|EXPIRES|3
1|Pilot 1|1|Shared <one>|90000001|Pilot 1|90000002|Pilot 2|0||100|0|0|150|0|EXPIRES|3
2|Pilot 1|1|Done|90000001|Pilot 1|0||90000009||0|0|0|0|4|EXPIRES|3
-- the filter: a character, a type, the finished, and a page past the first
1|Pilot 2|1|Shared <one>|90000001|Pilot 1|90000002|Pilot 2|0||100|0|0|150|0|EXPIRES|1
3|Pilot 1|3|Haul|90000009||90000001|Pilot 1|90000001|Pilot 1|0|50000|900000|1234568|1|EXPIRES|1
2|Pilot 1|1|Done|90000001|Pilot 1|0||90000009||0|0|0|0|4|EXPIRES|1
2|Pilot 1|1|Done|90000001|Pilot 1|0||90000009||0|0|0|0|4|EXPIRES|3
-- corporation: only the one a member with the scope sees, never another person's own
10|Corp <One>|1|Corp sale|90000004||0||0||500|0|0|100|0|EXPIRES|1
-- projects: active first, of the corporation seen alone
98000001|Corp <One>|Mine ore|1|4|10|1000|600|ENDS
98000001|Corp <One>|Done one|3|10|10|100|0|ENDS
-- a refused corporation read shows nothing of it
-- a character that left: nothing of the old corporation, which another member still keeps
1
-- the who lists name the person's characters alone
90000004|Pilot 4|2048|f|||f||
-- far past real use: 256 characters, each with 1,000 contracts, in 2,000 corporations, no statistics





corp|t
own|t
own_far|t
projects|t
who|t
WANT

# Times move: an end or expiry reads as a mark.
sed -E 's/\|[0-9]{10}\|([0-9]+)$/|EXPIRES|\1/; s/\|[0-9]{10}$/|ENDS/' "$work/got.txt" > "$work/marked.txt"
if ! diff -u "$work/want.txt" "$work/marked.txt"; then
    echo "The contracts and projects pages' statements show something else than they should." >&2
    exit 1
fi
echo "The contracts and projects pages' statements show what they should, to whom they should."
