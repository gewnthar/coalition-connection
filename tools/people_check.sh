#!/bin/sh
# The people list on a real Postgres, through the app's own statement (migration 34,
# src/admin/user_reads.zig): random people, some sharing a main's name byte for byte and
# some with no main, read page by page forward and back. Every walk sees each person
# exactly once, in the order the list had when it read a page by its offset (that
# statement is copied here); a search finds the same people as it did, on random names;
# a person added between two pages is seen once or not at all, never twice. Last, the
# first page, a later one and a search are timed with 25,000 people, without statistics.
#
# Usage: zig build groups-sql 2> groups.sql && sh tools/people_check.sh groups.sql
# $1 is what `zig build groups-sql` prints. psql connects as the PG* variables say, to an
# empty database it may change; $PSQL replaces the plain `psql`.
set -eu

sql=$1
psql=${PSQL:-psql}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# shellcheck disable=SC2086 # $PSQL is a command line, split into its words.
grep -v '^PREPARE ' "$sql" | $psql -X -q -v ON_ERROR_STOP=1 > /dev/null

# The statement as a function, so a PL/pgSQL walk can call it with any values.
statement=$(grep '^PREPARE people_list ' "$sql" | sed -e 's/^PREPARE people_list (text, text, text, int8, bool) AS //' -e 's/;$//')
test -n "$statement"

# shellcheck disable=SC2086 # $PSQL is a command line, split into its words.
$psql -X -q -v ON_ERROR_STOP=1 > /dev/null <<SQL
CREATE FUNCTION people_new(text, text, text, int8, bool) RETURNS TABLE (id int8, main text, characters int8, total int8)
LANGUAGE sql AS \$body\$ $statement \$body\$;
-- The list as it read a page by its offset before migration 34.
CREATE FUNCTION people_old(text, int8) RETURNS TABLE (id int8, main text, characters int8, total int8)
LANGUAGE sql AS \$body\$
WITH admin_users AS (SELECT u.id, m.name AS main, count(*) OVER () AS total FROM users u
LEFT JOIN characters m ON m.user_id = u.id AND m.character_id = u.main_character_id
WHERE \$1 = '' OR EXISTS (SELECT 1 FROM characters s WHERE s.user_id = u.id AND starts_with(lower(s.name), lower(\$1)))
ORDER BY m.name COLLATE "C" NULLS LAST, u.id LIMIT 64 OFFSET \$2)
SELECT a.id, a.main, (SELECT count(*) FROM characters k WHERE k.user_id = a.id), a.total
FROM admin_users a ORDER BY a.main COLLATE "C" NULLS LAST, a.id
\$body\$;
-- The range a search reads, as the app makes it (src/admin/user_reads.zig Range).
CREATE FUNCTION upper_of(text) RETURNS text LANGUAGE sql AS \$body\$
SELECT CASE WHEN \$1 = '' THEN '' ELSE left(lower(\$1), -1) || chr(ascii(right(lower(\$1), 1)) + 1) END
\$body\$;
-- Every row the old statement lists for a search, in its order: ID, main and characters.
CREATE FUNCTION walk_old(search text) RETURNS text[] LANGUAGE plpgsql AS \$body\$
DECLARE seen text[] := '{}'; page text[]; offset_at int8 := 0;
BEGIN
    FOR step IN 1..1000 LOOP
        SELECT coalesce(array_agg(format('%s|%s|%s', o.id, o.main, o.characters) ORDER BY o.main COLLATE "C" NULLS LAST, o.id), '{}')
        INTO page FROM people_old(search, offset_at) o;
        seen := seen || page;
        IF cardinality(page) < 64 THEN RETURN seen; END IF;
        offset_at := offset_at + 64;
    END LOOP;
    RAISE EXCEPTION 'the old walk did not end';
END \$body\$;
-- Every person the new statement lists, page after page from a cursor: forward, or back
-- (its pages put back in order). A page holds at most 64, and one row more only when more
-- are there.
CREATE FUNCTION walk_from(search text, back bool, start_main text, start_id int8) RETURNS text[] LANGUAGE plpgsql AS \$body\$
DECLARE seen text[] := '{}'; page text[]; ids int8[]; mains text[]; rows int8; cursor_main text := start_main; cursor_id int8 := start_id; total_seen int8;
BEGIN
    FOR step IN 1..1000 LOOP
        SELECT coalesce(array_agg(format('%s|%s|%s', n.id, n.main, n.characters) ORDER BY n.main COLLATE "C" NULLS LAST, n.id), '{}'),
            coalesce(array_agg(n.id ORDER BY n.main COLLATE "C" NULLS LAST, n.id), '{}'),
            coalesce(array_agg(n.main ORDER BY n.main COLLATE "C" NULLS LAST, n.id), '{}'), count(*), max(n.total)
        INTO page, ids, mains, rows, total_seen FROM people_new(lower(search), upper_of(search), cursor_main, cursor_id, back) n;
        IF rows > 65 THEN RAISE EXCEPTION 'a page of % rows', rows; END IF;
        IF search = '' AND total_seen > 1001 THEN RAISE EXCEPTION 'counted % past the cap', total_seen; END IF;
        IF back THEN
            IF rows = 65 THEN
                seen := page[2:65] || seen;
                cursor_main := mains[2];
                cursor_id := ids[2];
            ELSE
                RETURN page || seen;
            END IF;
        ELSE
            IF rows = 65 THEN
                seen := seen || page[1:64];
                cursor_main := mains[64];
                cursor_id := ids[64];
            ELSE
                RETURN seen || page;
            END IF;
        END IF;
    END LOOP;
    RAISE EXCEPTION 'the new walk did not end';
END \$body\$;
-- From the first page forward, or from past the end (no main, the largest ID) back.
CREATE FUNCTION walk_new(search text, back bool) RETURNS text[] LANGUAGE sql AS \$body\$
SELECT CASE WHEN back THEN walk_from(search, true, NULL, 9223372036854775807) ELSE walk_from(search, false, '', 0) END
\$body\$;
SQL

# shellcheck disable=SC2086 # $PSQL is a command line, split into its words.
$psql -X -q -tA -v ON_ERROR_STOP=1 <<'SQL'
SELECT setseed(0.34);
-- 600 people with one to four characters of names from a small alphabet, so names repeat
-- byte for byte and differ only in case; one in eight has no main.
INSERT INTO users DEFAULT VALUES;
INSERT INTO users SELECT FROM generate_series(2, 600);
INSERT INTO characters (character_id, user_id, owner_hash, name)
SELECT 90000000 + row_number() OVER (), u.id, 'owner', (ARRAY['Ab', 'ab', 'Ab C', 'abc', 'B', 'b b', 'Ca', 'Ab-', 'O''Ne'])[1 + floor(random() * 9)::int4]
    || CASE WHEN random() < 0.5 THEN '' ELSE ' ' || floor(random() * 40)::int4 END
FROM users u, generate_series(1, 4) AS k WHERE k <= 1 + (u.id % 4);
UPDATE users u SET main_character_id = (SELECT min(c.character_id) FROM characters c WHERE c.user_id = u.id) WHERE u.id % 8 <> 0;

SELECT '-- everyone, forward and back, each once in the old order';
DO $$
DECLARE old text[] := walk_old(''); forward text[] := walk_new('', false); back text[] := walk_new('', true);
BEGIN
    IF cardinality(old) <> 600 THEN RAISE EXCEPTION 'the old walk saw % people', cardinality(old); END IF;
    IF forward IS DISTINCT FROM old THEN RAISE EXCEPTION 'the forward walk differs from the old order'; END IF;
    IF back IS DISTINCT FROM old THEN RAISE EXCEPTION 'the walk back differs from the old order'; END IF;
END $$;
SELECT 'ok';

SELECT '-- 200 random searches find the same people in the same order as before';
DO $$
DECLARE search text; old text[]; forward text[]; old_total int8; new_total int8;
BEGIN
    FOR step IN 1..200 LOOP
        search := left((ARRAY['ab', 'AB', 'a', 'Ab ', 'b', 'B B', 'c', 'o''', '1', 'ab c', 'x', '~', 'Ab-'])[1 + floor(random() * 13)::int4]
            || CASE WHEN random() < 0.3 THEN floor(random() * 4)::text ELSE '' END, 64);
        search := trim(search);
        old := walk_old(search);
        forward := walk_new(search, false);
        IF forward IS DISTINCT FROM old THEN RAISE EXCEPTION 'search "%" differs: % against %', search, cardinality(forward), cardinality(old); END IF;
        IF walk_new(search, true) IS DISTINCT FROM old THEN RAISE EXCEPTION 'search "%" back differs', search; END IF;
        -- The count: the same with a search, capped past 1,000 without one.
        SELECT coalesce(max(o.total), 0) INTO old_total FROM people_old(search, 0) o;
        SELECT coalesce(max(n.total), 0) INTO new_total FROM people_new(lower(search), upper_of(search), '', 0, false) n;
        IF new_total <> (CASE WHEN search = '' THEN least(old_total, 1001) ELSE old_total END) THEN
            RAISE EXCEPTION 'search "%" counts % against %', search, new_total, old_total;
        END IF;
    END LOOP;
END $$;
SELECT 'ok';

SELECT '-- a person added between two pages, before or after the cursor, is never seen twice';
DO $$
DECLARE first_page int8[]; mains text[]; rest int8[]; added int8; seen int8[];
BEGIN
    FOR step IN 1..2 LOOP
        SELECT array_agg(n.id ORDER BY n.main COLLATE "C" NULLS LAST, n.id), array_agg(n.main ORDER BY n.main COLLATE "C" NULLS LAST, n.id)
        INTO first_page, mains FROM people_new('', '', '', 0, false) n;
        INSERT INTO users DEFAULT VALUES RETURNING id INTO added;
        INSERT INTO characters (character_id, user_id, owner_hash, name)
        VALUES (91000000 + added, added, 'owner', CASE WHEN step = 1 THEN 'A' ELSE 'Zz' END);
        UPDATE users SET main_character_id = 91000000 + added WHERE id = added;
        rest := (SELECT array_agg(split_part(r, '|', 1)::int8) FROM unnest(walk_from('', false, mains[64], first_page[64])) r);
        seen := first_page[1:64] || rest;
        IF (SELECT count(*) FROM unnest(seen) s GROUP BY s ORDER BY 1 DESC LIMIT 1) > 1 THEN RAISE EXCEPTION 'someone seen twice'; END IF;
        IF step = 1 AND added = ANY (seen) THEN RAISE EXCEPTION 'a person added before the cursor shows after it'; END IF;
        IF step = 2 AND NOT added = ANY (rest) THEN RAISE EXCEPTION 'a person added after the cursor is missing'; END IF;
    END LOOP;
END $$;
SELECT 'ok';
SQL

# Timing: 25,000 people with three characters each, read without statistics.
# shellcheck disable=SC2086 # $PSQL is a command line, split into its words.
{
    grep '^PREPARE people_list ' "$sql"
    cat <<'SQL'
SET client_min_messages = warning;
TRUNCATE users, characters CASCADE;
INSERT INTO users SELECT FROM generate_series(1, 25000);
INSERT INTO characters (character_id, user_id, owner_hash, name)
SELECT 90000000 + c, (SELECT min(id) FROM users) + (c - 1) % 25000, 'owner', 'Pilot ' || c FROM generate_series(1, 75000) AS c;
UPDATE users u SET main_character_id = (SELECT min(c.character_id) FROM characters c WHERE c.user_id = u.id);
\timing on
EXECUTE people_list('', '', '', 0, false);
EXECUTE people_list('', '', 'Pilot 5', 1, false);
EXECUTE people_list('', '', 'Pilot 5', 1, true);
EXECUTE people_list('pilot 12', 'pilot 13', '', 0, false);
SQL
} | $psql -X -q -tA -v ON_ERROR_STOP=1 > "$work/timing.txt"
grep '^Time: ' "$work/timing.txt"
awk '/^Time: / { if ($2 + 0 > 200) bad = 1 } END { exit bad }' "$work/timing.txt"
echo "The people list pages through everyone once, in its order."
