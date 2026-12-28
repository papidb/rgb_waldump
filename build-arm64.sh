#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ $(uname -sm) != 'Darwin arm64' || $(sysctl -n hw.optional.armv8_crc32) != 1 ]]; then
    echo 'Requires Apple Silicon with ARM CRC32C; use blood build for the portable version.' >&2
    exit 1
fi
mkdir -p .deps/tuned
out="$PWD/.deps/tuned"
if [[ $# -gt 0 ]]; then train=$(cd "$1" && pwd); fi
tmp=$(mktemp -d "$PWD/.deps/arm-build.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
cp main.blood records.blood heap.blood main_tests.blood heap_tests.blood arm64/*.blood "$tmp/"
export BLOOD_CPU=apple-m4
unset BWALDUMP_PAGES_PER_READ
flags=(--release --opt 3 --lto full --symbols)
cd "$tmp"
# Blood requires external services to be provided at the main/test roots.
# Add the capability only to the temporary ARM package's call chain.
sed -i '' -E \
    -e '/^priv fn (decode|accept|read_page|scan)\(/s/ fails / needs { ArmCrc } fails /' \
    -e '/^priv fn dump\(/s/needs \{ /needs { ArmCrc, /' \
    -e 's/provide \{ std.sys.Host \}/provide { std.sys.Host, ArmCrc }/' \
    main.blood records.blood
sed -i '' -E '/^test .* \{$/s/$/ provide { ArmCrc } {/; /^}$/s/^/} /' *_tests.blood
blood test --release --engine native
blood build "${flags[@]}" --pgo off -o "$out/blood-arm"
if [[ $# -gt 0 ]]; then
    blood build "${flags[@]}" --pgo "generate=$tmp" -o "$tmp/gen"
    LLVM_PROFILE_FILE="$tmp/arm.profraw" "$tmp/gen" --records \
        "$train/$(cat "$train/full")" "$train/$(cat "$train/switched")" >/dev/null
    xcrun llvm-profdata merge arm.profraw -o "$out/arm.profdata"
    xcrun llvm-profdata show "$out/arm.profdata"
    blood build "${flags[@]}" --pgo "use=$out/arm.profdata" -o "$out/blood-arm-pgo"
fi
