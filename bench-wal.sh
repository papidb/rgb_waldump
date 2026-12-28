#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p fixtures
run=$(mktemp -d "$PWD/fixtures/bench.XXXXXX")
docker run --rm --network none --user postgres --mount "type=bind,src=$run,dst=/out" \
    --entrypoint bash -i postgres:18.6 -seu <<'CONTAINER'
export PGDATA=/tmp/bench PGHOST=/tmp LC_ALL=C
initdb -A trust --no-locale -D "$PGDATA" >/dev/null
pg_ctl -D "$PGDATA" -o "-k /tmp -c listen_addresses='' -c autovacuum=off -c wal_keep_size=1536MB -c max_wal_size=4GB -c checkpoint_timeout=30min" -l /tmp/log -w start >&2
psql -Xq -v ON_ERROR_STOP=1 -d postgres >&2 <<'SQL'
CREATE TABLE sample(id int, payload text);
CREATE TABLE changes(id int, payload text);
CREATE PROCEDURE fill_wal(n int) LANGUAGE plpgsql AS $$
DECLARE
    target pg_lsn := pg_current_wal_insert_lsn() + (n * 16777216);
    batch int;
    i int := 0;
BEGIN
    INSERT INTO changes SELECT x, repeat('a', 400) FROM generate_series(1,500) x;
    UPDATE changes SET payload=repeat('b', 500) WHERE id <= 200;
    DELETE FROM changes;
    LOOP
        EXIT WHEN target - pg_current_wal_insert_lsn() < 150000;
        batch := CASE WHEN target - pg_current_wal_insert_lsn() > 1300000 THEN 1000 ELSE 100 END;
        INSERT INTO sample SELECT i+x, repeat(md5((i+x)::text),30) FROM generate_series(1,batch) x;
        i := i+batch;
        COMMIT;
    END LOOP;
END $$;
SELECT pg_switch_wal();
\copy (SELECT pg_walfile_name(pg_current_wal_insert_lsn()+1)) TO '/out/first'
CALL fill_wal(1);
SELECT pg_switch_wal();
CALL fill_wal(15);
SELECT pg_switch_wal();
CALL fill_wal(48);
\copy (SELECT pg_walfile_name(pg_switch_wal())) TO '/out/last'
SQL
pg_ctl -D "$PGDATA" -m fast -w stop >&2
pg_controldata "$PGDATA" > /out/control
postgres --version > /out/version
first=$(cat /out/first)
last=$(cat /out/last)
for file in "$PGDATA"/pg_wal/00000001????????????????; do
    name=${file##*/}
    if [[ $name < $first || $name > $last ]]; then continue; fi
    cp "$file" /out/
done
CONTAINER
files=("$run"/000*)
test "${#files[@]}" -eq 64
echo "$run"
