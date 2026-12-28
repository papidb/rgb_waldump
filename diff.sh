#!/bin/bash
# Compare every record in order, plus populated pages and verification counts.
set -euo pipefail
cd "$(dirname "$0")"
dir=$(cd "$1" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
if [[ ${2:-} == --bench ]]; then
    # Compare only the output fields, for an exact prefix of the benchmark WAL.
    count=$3
    files=("$dir"/000*)
    test "${#files[@]}" -ge "$count"
    first=${files[0]##*/}
    last=${files[count-1]##*/}
    "$PG_WALDUMP" -p "$dir" "$first" "$last" | perl normalize.pl > "$tmp/pg.records"
    test -s "$tmp/pg.records"
    ./bwaldump --records "${files[@]:0:count}" > "$tmp/blood.records"
    diff -u "$tmp/pg.records" "$tmp/blood.records"
    if [[ -n ${BUFFERED_BIN:-} ]]; then
        "$BUFFERED_BIN" --records "${files[@]:0:count}" | cmp "$tmp/pg.records" -
        BWALDUMP_PAGES_PER_READ=1 ./bwaldump --records "${files[@]:0:count}" | cmp "$tmp/pg.records" -
        echo "Buffered, 8 KiB and 64 KiB output identical"
    fi
    if [[ -n ${RUST_BIN:-} ]]; then
        for pages in 1 8; do
            BWALDUMP_PAGES_PER_READ=$pages "$RUST_BIN" --records "${files[@]:0:count}" | cmp "$tmp/pg.records" -
        done
        echo "Rust 8 KiB and 64 KiB output identical to normalized PostgreSQL"
    fi
    if [[ -n ${GO_BIN:-} ]]; then
        for exe in "$GO_BIN" "$GO_BIN-pgo"; do
            for pages in 1 8; do
                BWALDUMP_PAGES_PER_READ=$pages "$exe" --records "${files[@]:0:count}" | cmp "$tmp/pg.records" -
            done
        done
        echo "Both Go builds match normalized PostgreSQL at 8 and 64 KiB"
    fi
    if [[ -n ${ARM_BIN:-} ]]; then
        for exe in "$ARM_BIN" "$ARM_BIN-pgo"; do
            for pages in 1 8; do
                BWALDUMP_PAGES_PER_READ=$pages "$exe" --records "${files[@]:0:count}" | cmp "$tmp/pg.records" -
            done
        done
        echo "Both ARM CRC builds match normalized PostgreSQL at 8 and 64 KiB"
    fi
    if [[ -n ${PGO_DIR:-} ]]; then
        for exe in "$PGO_DIR"/{blood-native,blood-pgo,rust-pgo}; do
            for pages in 1 8; do
                BWALDUMP_PAGES_PER_READ=$pages "$exe" --records "${files[@]:0:count}" | cmp "$tmp/pg.records" -
            done
        done
        echo "Blood CPU/LTO and both PGO builds match normalized PostgreSQL at 8 and 64 KiB"
    fi
    echo "${PG_WALDUMP##*/} $count segment(s): $(wc -l < "$tmp/pg.records" | tr -d ' ') matching records"
    exit 0
fi
first=$(cat "$dir/full")
last=$(cat "$dir/switched")
for segment in "$first" "$last"; do
    "${WAL_BIN:-./bwaldump}" "$dir/$segment" | sed -n 's/^page=[0-9]* addr=\([^ ]*\) .*/\1/p'
done > "$tmp/actual"
# Infer occupied pages from pg_waldump starts and total lengths. A continuation
# page may have no record start, so include page headers when walking the length.
docker run --rm --network none -v "$dir:/wal:ro" postgres:18.6 \
    pg_waldump -p /wal "$first" "$last" > "$tmp/reference"
perl normalize.pl "$tmp/reference" > "$tmp/pg.records"
test -s "$tmp/pg.records"
"${WAL_BIN:-./bwaldump}" --records "$dir/$first" "$dir/$last" > "$tmp/blood.records"
diff -u "$tmp/pg.records" "$tmp/blood.records"
echo "Matched $(wc -l < "$tmp/pg.records" | tr -d ' ') records including heap operations and blocks"
awk '/ op=/ {n[$6]++} / old_blk=/ {m++} END {for (op in n) print op, n[op]; print "moved", m+0}' "$tmp/pg.records" | sort
perl -ne '
    /len \(rec\/tot\):\s*\d+\/\s*(\d+),.* lsn: ([A-F0-9]+)\/([A-F0-9]+),/ or die "unexpected pg_waldump line $.";
    $len = $1;
    $start = hex($2)*4294967296 + hex($3);
    $page = $start - $start%8192;
    $space = 8192 - $start%8192;
    $cross += $len > $space;
    $split += $space < 24;
    $n++;
    $pages{$page} = 1;
    while ($len > $space) {
        $len -= $space;
        $page += 8192;
        $pages{$page} = 1;
        $space = 8192 - ($page%16777216 ? 24 : 40);
    }
    $across += int($page/16777216) != int($start/16777216);
    $multi += $page > $start + 8192;
    END {
        for (sort {$a <=> $b} keys %pages) {
            printf "%X/%08X\n", int($_/4294967296), $_%4294967296;
        }
        printf "verified=%d cross_page=%d split_header=%d cross_segment=%d multi_page=%d\n",
            $n, $cross, $split, $across, $multi;
    }' "$tmp/reference" > "$tmp/expected"
"${WAL_BIN:-./bwaldump}" --verify "$dir/$first" "$dir/$last" >> "$tmp/actual"
test -s "$tmp/expected"
diff -u "$tmp/expected" "$tmp/actual"
echo "Matched $(grep -c '/' "$tmp/actual") page addresses"
tail -1 "$tmp/actual"
