#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
unset BWALDUMP_PAGES_PER_READ
cargo test --locked --manifest-path rust/Cargo.toml
RUSTFLAGS="-C target-cpu=native" cargo build --locked --release --manifest-path rust/Cargo.toml
blood build --release --opt 3 --symbols -o bwaldump
bin=rust/target/release/rwaldump
dir=${1:-$(bash generate.sh | tail -1)}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
full=$dir/$(cat "$dir/full")
tailseg=$dir/$(cat "$dir/switched")
for file in "$full" "$tailseg"; do
    "$bin" "$file" > "$tmp/pages"
    ./bwaldump "$file" | cmp "$tmp/pages" -
    echo "Matched $(wc -l < "$tmp/pages") lines for ${file##*/}"
done
# Independently check the page coverage inferred from PostgreSQL record lengths.
WAL_BIN="$bin" bash test.sh "$dir"

for offset in 8 65544; do
    cp "$full" "$tmp/bad"
    printf '\001' | dd of="$tmp/bad" bs=1 seek="$offset" conv=notrunc 2>/dev/null
    rc=0
    "$bin" "$tmp/bad" > "$tmp/out" 2> "$tmp/err" || rc=$?
    test "$rc" -eq 1
    grep -E 'unaligned segment start|incorrect page address' "$tmp/err"
done
