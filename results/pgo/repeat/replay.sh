#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
out=results/pgo/repeat
export LC_ALL=C
dir=fixtures/bench.5LrCih
files=("$dir"/000*)
export PGO_DIR="$PWD/.deps/tuned" PG_WALDUMP=.deps/tuned/pg-pgo RUST_BIN="$PWD/rust/target/release/rwaldump" BUFFERED_BIN="$PWD/.deps/bwaldump-buffered"
native=.deps/tuned/pg-native
unset BWALDUMP_PAGES_PER_READ
check_power() {
    pmset -g batt | grep -F "AC Power"
    pmset -g | grep -E 'lowpowermode +0'
}
for pg_bin in "$PG_WALDUMP" "$native"; do
    PG_WALDUMP=$pg_bin bash diff.sh "$dir" --bench 64
done | tee "$out/parity.txt"
shasum -a 256 ./bwaldump "$RUST_BIN" "$PGO_DIR"/{blood-native,blood-pgo,rust-pgo,pg-native,pg-pgo} > "$out/environment.txt"
for n in 64; do
    size=$((16*n))
    check_power | tee -a "$out/environment.txt"
    inputs=("${files[@]:0:n}")
    cat "${inputs[@]}" >/dev/null
    printf -v bw '%q ' ./bwaldump --records "${inputs[@]}"
    printf -v rust '%q ' "$RUST_BIN" --records "${inputs[@]}"
    printf -v blto '%q ' "$PGO_DIR/blood-native" --records "${inputs[@]}"
    printf -v bpgo '%q ' "$PGO_DIR/blood-pgo" --records "${inputs[@]}"
    printf -v rpgo '%q ' "$PGO_DIR/rust-pgo" --records "${inputs[@]}"
    printf -v buffered '%q ' "$BUFFERED_BIN" --records "${inputs[@]}"
    printf -v pg '%q ' "$PG_WALDUMP" -p "$dir" "${files[0]##*/}" "${files[n-1]##*/}"
    printf -v stock '%q ' "$native" -p "$dir" "${files[0]##*/}" "${files[n-1]##*/}"
    # Use the same shell for each. exec avoids an extra resident shell on
    # the single-process commands. pipefail propagates pg_waldump errors.
    hyperfine --shell '/bin/bash -o pipefail' --style basic --output null \
        --metrics time_wall_clock:ms,memory_peak_resident:MiB \
        --warmup 6 --runs 15 --export-json "$out/$size.json" \
        -n 'bwaldump 64 KiB' "exec $bw" \
        -n 'Blood CPU + LTO' "exec $blto" \
        -n 'Blood CPU + LTO + PGO' "exec $bpgo" \
        -n 'rwaldump 64 KiB' "exec $rust" \
        -n 'Rust CPU + LTO + PGO' "exec $rpgo" \
        -n 'Blood PGO 8 KiB' "BWALDUMP_PAGES_PER_READ=1 exec $bpgo" \
        -n 'Rust PGO 8 KiB' "BWALDUMP_PAGES_PER_READ=1 exec $rpgo" \
        -n 'pg_waldump PGO raw' "exec $pg" \
        -n 'pg_waldump native raw' "exec $stock" \
        -n 'pg_waldump PGO + normalize' "$pg | perl normalize.pl" | tee "$out/$size.txt"
    check_power | tee -a "$out/environment.txt"
done
