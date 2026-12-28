#!/bin/bash
# macOS arm64: brew install hyperfine bison flex; install Blood 0.0.25.
set -euo pipefail
cd "$(dirname "$0")"
export LC_ALL=C
out=${RESULTS:-results/go-cpu}
mkdir -p "$out"
check_power() {
    pmset -g batt | grep -F "AC Power"
    pmset -g | grep -E 'lowpowermode +0'
}
check_power
mkdir -p .deps
if ! bash bench-pg.sh .deps/tuned >.deps/tuned.log 2>&1; then
    tail -20 .deps/tuned.log >&2
    exit 1
fi
export PG_WALDUMP=.deps/tuned/pg-pgo
native=.deps/tuned/pg-native
export BUFFERED_BIN="$PWD/.deps/bwaldump-buffered"
unset BWALDUMP_PAGES_PER_READ
# Rebuild the stored pre-streaming source on a fresh checkout. On the
# original machine reuse the exact optimized binary measured in results/ac.
if [[ ! -x $BUFFERED_BIN ]] || ! shasum -a 256 "$BUFFERED_BIN" | grep -q '^344432209f08333e71cc863e5929d3d3195b6e5812b7c632e8d89fbf124c3727 '; then
    baseline=$(mktemp -d "$PWD/.deps/buffered.XXXXXX")
    trap 'rm -rf "$baseline"' EXIT
    for f in results/ac/*.blood.txt; do
        name=${f##*/}
        cp "$f" "$baseline/${name%.txt}"
    done
    (cd "$baseline" && blood build --release --opt 3 --symbols -o "$BUFFERED_BIN")
fi
blood build --release --opt 3 --symbols -o bwaldump
export RUST_BIN="$PWD/rust/target/release/rwaldump"
RUSTFLAGS="-C target-cpu=native" cargo build --locked --release --manifest-path rust/Cargo.toml
dir=${1:-$(bash bench-wal.sh)}
files=("$dir"/000*)
test "${#files[@]}" -eq 64
export PGO_DIR="$PWD/.deps/tuned"
train=$(cat "$PGO_DIR/training-dir")
test ! "$train" -ef "$dir"
bash bench-pgo.sh "$train" 2>&1 | tee "$out/training.txt"
export GO_BIN="$PGO_DIR/gwaldump"
bash bench-go.sh "$train" 2>&1 | tee -a "$out/training.txt"
export ARM_BIN="$PGO_DIR/blood-arm"
./build-arm64.sh "$train" 2>&1 | tee -a "$out/training.txt"
for exe in "$ARM_BIN" "$ARM_BIN-pgo"; do
    shasum -a 256 "$exe"
    otool -tvV "$exe" | grep -E 'crc32c[bwhx][[:space:]]'
done | tee -a "$out/training.txt"
{
    date -u
    sw_vers
    sysctl machdep.cpu.brand_string hw.memsize hw.ncpu
    pmset -g batt
    pmset -g | grep lowpowermode || true
    clang --version
    blood --version
    echo 'blood build --release --opt 3 --symbols -o bwaldump'
    shasum -a 256 bwaldump "$BUFFERED_BIN"
    rustc -Vv
    echo 'RUSTFLAGS="-C target-cpu=native" cargo build --locked --release (fat LTO, codegen-units=1)'
    shasum -a 256 "$RUST_BIN" rust/Cargo.lock
    cat .deps/tuned/postgres.txt
    cat "$out/training.txt"
    hyperfine --version
    perl -e 'print "perl $^V\n"'
    echo "$dir"
    cat "$dir/version" "$dir/first" "$dir/last"
} | tee "$out/environment.txt"

# Gate the whole comparison on byte-for-byte parity for all three sizes.
for n in 1 16 64; do
    bash diff.sh "$dir" --bench "$n"
    PG_WALDUMP="$native" bash diff.sh "$dir" --bench "$n"
done | tee "$out/parity.txt"

for n in 1 16 64; do
    size=$((16*n))
    check_power | tee -a "$out/environment.txt"
    inputs=("${files[@]:0:n}")
    cat "${inputs[@]}" >/dev/null
    printf -v bw '%q ' ./bwaldump --records "${inputs[@]}"
    printf -v rust '%q ' "$RUST_BIN" --records "${inputs[@]}"
    printf -v blto '%q ' "$PGO_DIR/blood-native" --records "${inputs[@]}"
    printf -v bpgo '%q ' "$PGO_DIR/blood-pgo" --records "${inputs[@]}"
    printf -v rpgo '%q ' "$PGO_DIR/rust-pgo" --records "${inputs[@]}"
    printf -v arm '%q ' "$ARM_BIN" --records "${inputs[@]}"
    printf -v armpgo '%q ' "$ARM_BIN-pgo" --records "${inputs[@]}"
    printf -v gobin '%q ' "$GO_BIN" --records "${inputs[@]}"
    printf -v gopgo '%q ' "$GO_BIN-pgo" --records "${inputs[@]}"
    printf -v pg '%q ' "$PG_WALDUMP" -p "$dir" "${files[0]##*/}" "${files[n-1]##*/}"
    printf -v stock '%q ' "$native" -p "$dir" "${files[0]##*/}" "${files[n-1]##*/}"
    # Use the same shell for each. exec avoids an extra resident shell on
    # the single-process commands. pipefail propagates pg_waldump errors.
    hyperfine --shell '/bin/bash -o pipefail' --style basic --output null \
        --metrics time_wall_clock:ms,memory_peak_resident:MiB \
        --warmup 3 --runs 10 --export-json "$out/$size.json" \
        -n 'bwaldump 64 KiB' "exec $bw" \
        -n 'Blood CPU + LTO' "exec $blto" \
        -n 'Blood CPU + LTO + PGO' "exec $bpgo" \
        -n 'Blood ARM CRC' "exec $arm" \
        -n 'Blood ARM CRC PGO' "exec $armpgo" \
        -n 'Blood ARM CRC PGO 8 KiB' "BWALDUMP_PAGES_PER_READ=1 exec $armpgo" \
        -n 'rwaldump 64 KiB' "exec $rust" \
        -n 'Rust CPU + LTO + PGO' "exec $rpgo" \
        -n 'Go 64 KiB' "exec $gobin" \
        -n 'Go PGO 64 KiB' "exec $gopgo" \
        -n 'Go 8 KiB' "BWALDUMP_PAGES_PER_READ=1 exec $gobin" \
        -n 'Go PGO 8 KiB' "BWALDUMP_PAGES_PER_READ=1 exec $gopgo" \
        -n 'Blood PGO 8 KiB' "BWALDUMP_PAGES_PER_READ=1 exec $bpgo" \
        -n 'Rust PGO 8 KiB' "BWALDUMP_PAGES_PER_READ=1 exec $rpgo" \
        -n 'pg_waldump PGO raw' "exec $pg" \
        -n 'pg_waldump native raw' "exec $stock" \
        -n 'pg_waldump PGO + normalize' "$pg | perl normalize.pl" | tee "$out/$size.txt"
    check_power | tee -a "$out/environment.txt"
done

# Sub-5 ms commands can fall below hyperfine's shell calibration accuracy.
# Measure the direct commands again without a shell or a filter.
check_power | tee -a "$out/environment.txt"
cat "${files[0]}" >/dev/null
hyperfine -N --style basic --output null --warmup 6 --runs 30 \
    --metrics time_wall_clock:ms,memory_peak_resident:MiB \
    --export-json "$out/16-direct.json" \
    -n 'Go' "\"$GO_BIN\" --records \"${files[0]}\"" \
    -n 'Go PGO' "\"$GO_BIN-pgo\" --records \"${files[0]}\"" \
    -n 'Blood ARM CRC PGO' "\"$ARM_BIN-pgo\" --records \"${files[0]}\"" \
    -n 'Rust' "\"$RUST_BIN\" --records \"${files[0]}\"" \
    -n 'PostgreSQL PGO' "\"$PG_WALDUMP\" -p \"$dir\" ${files[0]##*/} ${files[0]##*/}" \
    | tee "$out/16-direct.txt"
check_power | tee -a "$out/environment.txt"

# Sample the same optimized executable with its output discarded.
"$GO_BIN-pgo" --records "${files[@]}" >/dev/null &
pid=$!
sample "$pid" 30 1 -mayDie -file "$out/profile-go.txt"
wait "$pid"
"$ARM_BIN-pgo" --records "${files[@]}" >/dev/null &
pid=$!
sample "$pid" 30 1 -mayDie -file "$out/profile-arm.txt"
wait "$pid"
"$PGO_DIR/blood-pgo" --records "${files[@]}" >/dev/null &
pid=$!
sample "$pid" 30 1 -mayDie -file "$out/profile.txt"
wait "$pid"
"$PGO_DIR/rust-pgo" --records "${files[@]}" >/dev/null &
pid=$!
sample "$pid" 30 1 -mayDie -file "$out/profile-rust.txt"
wait "$pid"
"$PG_WALDUMP" -p "$dir" "${files[0]##*/}" "${files[63]##*/}" >/dev/null &
pid=$!
sample "$pid" 30 1 -mayDie -file "$out/profile-pg.txt"
wait "$pid"
pmset -g batt >> "$out/environment.txt"
pmset -g | grep lowpowermode >> "$out/environment.txt" || true
