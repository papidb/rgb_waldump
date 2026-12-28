#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
unset BWALDUMP_PAGES_PER_READ
if [[ -z ${WAL_BIN:-} ]]; then
    blood test
    blood build -o bwaldump
fi
bin=${WAL_BIN:-./bwaldump}
dir=${1:-$(bash generate.sh | tail -1)}
full=$dir/$(cat "$dir/full")
tailseg=$dir/$(cat "$dir/switched")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$bin" "$full" > "$tmp/pages"
test "$(wc -l < "$tmp/pages")" -eq 2048
sysid=$(awk '/Database system identifier:/ {print $NF}' "$dir/control")
grep -F "header=40 sysid=$sysid segment=16777216 block=8192" "$tmp/pages"
grep -E '^page=1 .* rem=[1-9][0-9]* header=24$' "$tmp/pages"
"$bin" "$tailseg" > "$tmp/tail"
grep '^zero_tail_pages=' "$tmp/tail"
"$bin" --records "$full" "$tailseg" > "$tmp/rows"
"$bin" --verify "$full" "$tailseg" > "$tmp/summary"
# One page stresses split headers and long continuations. Three leaves a
# smaller last read and tests that the zero suffix is counted just once.
for pages in 1 3; do
    BWALDUMP_PAGES_PER_READ=$pages "$bin" "$tailseg" | cmp "$tmp/tail" -
    BWALDUMP_PAGES_PER_READ=$pages "$bin" --records "$full" "$tailseg" | cmp "$tmp/rows" -
    BWALDUMP_PAGES_PER_READ=$pages "$bin" --verify "$full" "$tailseg" | cmp "$tmp/summary" -
done
for pages in 0 2049 invalid; do
    rc=0
    BWALDUMP_PAGES_PER_READ=$pages "$bin" "$full" > "$tmp/out" 2> "$tmp/err" || rc=$?
    test "$rc" -eq 2
    grep -q BWALDUMP_PAGES_PER_READ "$tmp/err"
done

reject() {
    local rc=0 expected=$1
    shift
    if [ "$#" -eq 0 ]; then set -- "$tmp/bad"; fi
    "$bin" "$@" > "$tmp/out" 2> "$tmp/err" || rc=$?
    test "$rc" -eq 1
    test ! -s "$tmp/out"
    grep -F "$expected" "$tmp/err"
}
: > "$tmp/bad"
reject "byte 0: truncated segment"
for n in 39 16777215; do
    head -c "$n" "$full" > "$tmp/bad"
    reject "byte $n: truncated segment"
done
corrupt() {
    cp "$full" "$tmp/bad"
    printf '%b' "$2" | dd of="$tmp/bad" bs=1 seek="$1" conv=notrunc 2>/dev/null
    reject "$3"
}
corrupt 0 '\377' 'invalid WAL magic'
corrupt 2 '\004' 'long header required'
corrupt 32 '\001' 'segment size'
corrupt 36 '\001' 'WAL block size'
corrupt 8195 '\200' 'unknown WAL page flags'
corrupt 8196 '\000' 'invalid timeline'
corrupt 8200 '\001' 'page address'
corrupt 8208 '\000\000\000\000' 'invalid continuation length'
corrupt 8192 '\000\000' 'zero magic with nonzero data'

reject "truncated record" --verify "$full"
reject "missing previous segment" --verify "$tailseg"
reject "nonconsecutive segment" --verify "$full" "$full"
flip() {
    cp "$1" "$tmp/bad"
    perl -e '
        open my $f, "+<", $ARGV[0] or die $!;
        seek $f, $ARGV[1], 0 or die $!;
        read($f, my $b, 1) == 1 or die "short read";
        seek $f, $ARGV[1], 0 or die $!;
        print $f chr(ord($b) ^ 1) or die $!;
    ' "$tmp/bad" "$2"
}
# First record: xid, stored CRC, body. Then a continued body on page 1.
for offset in 44 60 64 8216; do
    flip "$full" "$offset"
    reject "CRC32C mismatch" --verify "$tmp/bad" "$tailseg"
    reject "CRC32C mismatch" --records "$tmp/bad" "$tailseg"
done
flip "$full" 8208
reject "continuation length" --verify "$tmp/bad" "$tailseg"
for length in '\000\000\000\000' '\377\377\377\377'; do
    cp "$full" "$tmp/bad"
    printf '%b' "$length" | dd of="$tmp/bad" bs=1 seek=40 conv=notrunc 2>/dev/null
    reject "invalid record length" --verify "$tmp/bad" "$tailseg"
done
flip "$tailseg" 24
reject "system identifier changed" --verify "$full" "$tmp/bad"
flip "$tailseg" 16777215
reject "zero magic with nonzero data at byte 16777215" --verify "$full" "$tmp/bad"
# Earlier verified rows may already have been written when a late CRC fails.
flip "$full" 65560
rc=0
"$bin" --records "$tmp/bad" "$tailseg" > "$tmp/out" 2> "$tmp/err" || rc=$?
test "$rc" -eq 1
grep -F 'CRC32C mismatch' "$tmp/err"
test -s "$tmp/out"
head -n "$(wc -l < "$tmp/out" | tr -d ' ')" "$tmp/rows" | cmp "$tmp/out" -
flip "$tailseg" 40
reject "CRC32C mismatch" --verify "$full" "$tmp/bad"
# Ask PostgreSQL to check the identical damaged continuation and failing LSN.
mkdir "$tmp/wal"
cp "$full" "$tmp/wal/"
cp "$tmp/bad" "$tmp/wal/$(basename "$tailseg")"
rc=0
docker run --rm --network none -v "$tmp/wal:/wal:ro" postgres:18.6 \
    pg_waldump -p /wal "$(basename "$full")" "$(basename "$tailseg")" \
    >/dev/null 2>"$tmp/pgerr" || rc=$?
test "$rc" -eq 1
bad_lsn=$(sed -n 's/.*CRC32C mismatch at \([A-F0-9]*\)\/0*\([A-F0-9]*\):.*/\1\/\2/p' "$tmp/err")
test -n "$bad_lsn"
grep -F "incorrect resource manager data checksum in record at $bad_lsn" "$tmp/pgerr"
# Corrupt a middle fragment of the large logical message when present.
middle=$(awk '$6 ~ /^rem=/ && substr($6,5)+0 > 16384 {print substr($1,6)*8192+24; exit}' "$tmp/tail")
if [ -n "$middle" ]; then
    flip "$tailseg" "$middle"
    reject "CRC32C mismatch" --verify "$full" "$tmp/bad"
fi
bash diff.sh "$dir"
if [ "$#" -eq 0 ]; then
    # Fresh fixtures must exercise every operation, even if the generator changes.
    for op in INSERT INSERT+INIT UPDATE UPDATE+INIT HOT_UPDATE DELETE; do
        grep -Fq " op=$op rel=" "$tmp/rows"
    done
    grep -Eq ' op=UPDATE[^ ]* .* blk=[0-9]+ old_blk=[0-9]+$' "$tmp/rows"
fi
