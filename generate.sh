#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p fixtures
run=$(mktemp -d "$PWD/fixtures/run.XXXXXX")
# Only this new container has a cluster. No published ports or host database mounts.
docker run --rm --network none --user postgres --mount "type=bind,src=$run,dst=/out" \
  --entrypoint bash -i postgres:18.6 -seu <<'CONTAINER'
export PGDATA=/tmp/waltest PGHOST=/tmp LC_ALL=C
initdb -A trust --no-locale -D "$PGDATA" >/dev/null
pg_ctl -D "$PGDATA" -o "-k /tmp -c listen_addresses='' -c autovacuum=off -c wal_keep_size=64MB" -l /tmp/log -w start
sql() { psql -XAtq -v ON_ERROR_STOP=1 -d postgres -c "$1"; }
sql 'CREATE TABLE sample(id int, payload text);'
sql 'SELECT pg_switch_wal()' >/dev/null
name=$(sql 'SELECT pg_walfile_name(pg_current_wal_insert_lsn()+1)')
sql "INSERT INTO sample SELECT i, repeat(md5(i::text), 30) FROM generate_series(1,20000) i"
sql "SELECT pg_logical_emit_message(true, 'bwaldump', repeat('m', 40000))" >/dev/null
# Exercise more resource managers and rec/tot differences from full-page images.
sql 'CREATE INDEX sample_id ON sample(id)'
sql 'CHECKPOINT'
sql "INSERT INTO sample VALUES (20001, 'after checkpoint')"
# Create a same-page HOT update, then move tuples from full pages. VACUUM
# sets visibility bits; the next changes can register VM block references.
sql "UPDATE sample SET payload = 'same page' WHERE id = 20001"
sql 'CREATE TABLE changes AS SELECT * FROM sample WHERE id <= 160'
sql 'VACUUM changes'
sql 'CHECKPOINT'
sql "SET wal_compression = pglz; UPDATE changes SET payload = repeat(md5(id::text), 32) WHERE id BETWEEN 1 AND 40"
sql 'DELETE FROM changes WHERE id BETWEEN 101 AND 120'
tail=$(sql 'SELECT pg_walfile_name(pg_switch_wal())')
test "$((16#$tail - 16#$name))" -eq 1 || { echo "expected two adjacent fixture segments" >&2; exit 1; }
pg_ctl -D "$PGDATA" -m fast -w stop
pg_controldata "$PGDATA" > /out/control
for seg in "$name" "$tail"; do
    cp "$PGDATA/pg_wal/$seg" /out/
done
echo "$name" > /out/full
echo "$tail" > /out/switched
CONTAINER
echo "$run"
