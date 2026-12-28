#!/bin/bash
# Use the exact pair of training segments used by bench-pg.sh.
set -euo pipefail
cd "$(dirname "$0")"
dir="$PWD/.deps/tuned"
train=$1
inputs=("$train/$(cat "$train/full")" "$train/$(cat "$train/switched")")
tmp=$(mktemp -d "$dir/training.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
prof="$(brew --prefix llvm)/bin/llvm-profdata"
export BLOOD_CPU=apple-m4
echo "Blood BLOOD_CPU=$BLOOD_CPU --release --opt 3 --lto full --symbols; --pgo generate then use"
echo "Rust -C target-cpu=native; -C profile-generate then profile-use; vp-counters-per-site=32 during training"
echo "Training on $train"
blood_flags=(--release --opt 3 --lto full --symbols)
blood build "${blood_flags[@]}" --pgo off -o "$dir/blood-native"
blood build "${blood_flags[@]}" --pgo "generate=$tmp" -o "$tmp/blood-gen"
LLVM_PROFILE_FILE="$tmp/blood.profraw" "$tmp/blood-gen" --records "${inputs[@]}" > "$tmp/training.rows"
xcrun llvm-profdata merge "$tmp/blood.profraw" -o "$dir/blood.profdata"
xcrun llvm-profdata show "$dir/blood.profdata"
blood build "${blood_flags[@]}" --pgo "use=$dir/blood.profdata" -o "$dir/blood-pgo"

export CARGO_TARGET_DIR="$tmp/target"
cargo_flags=(--release --locked --manifest-path rust/Cargo.toml)
RUSTFLAGS="-C target-cpu=native -C profile-generate=$tmp -C llvm-args=-vp-counters-per-site=32" \
    cargo build "${cargo_flags[@]}"
LLVM_PROFILE_FILE="$tmp/rust.profraw" "$CARGO_TARGET_DIR/release/rwaldump" --records "${inputs[@]}" | cmp "$tmp/training.rows" -
"$prof" merge "$tmp/rust.profraw" -o "$dir/rust.profdata"
"$prof" show "$dir/rust.profdata"
RUSTFLAGS="-C target-cpu=native -C profile-use=$dir/rust.profdata" cargo build "${cargo_flags[@]}"
cp "$CARGO_TARGET_DIR/release/rwaldump" "$dir/rust-pgo"
for exe in "$dir"/{blood-native,blood-pgo,rust-pgo}; do
    "$exe" --records "${inputs[@]}" | cmp "$tmp/training.rows" -
    shasum -a 256 "$exe"
    otool -tvV "$exe" | awk '/crc32c[bwhx][[:space:]]/{n++} END{print n+0,"ARM CRC32C instructions"}'
done
