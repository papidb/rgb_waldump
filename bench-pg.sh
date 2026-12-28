#!/bin/bash
# Build stock pg_waldump from Git objects in a fresh directory. No working
# tree files, installed PostgreSQL libraries, patches or existing objects.
set -euo pipefail
cd "$(dirname "$0")"
export LC_ALL=C
export PATH="$(brew --prefix bison)/bin:$(brew --prefix flex)/bin:$PATH"
repo=.deps/postgres
commit=724edf9bde9d356724ad384a2e196edc3c9f80f7
if [[ ! -d "$repo/.git" ]]; then
    git clone --branch REL_18_6 --depth 1 https://github.com/postgres/postgres.git "$repo"
fi
test "$(git -C "$repo" rev-parse REL_18_6^{commit})" = "$commit"
out=$1
mkdir -p "$out"
out=$(cd "$out" && pwd)
build=$(mktemp -d "$PWD/.deps/pg-build.XXXXXX")
trap 'rm -rf "$build"' EXIT
git -C "$repo" archive "$commit" | tar -xf - -C "$build"
train=$(bash generate.sh | tail -1)
echo "$train" > "$out/training-dir"
cd "$build"
flags='-O3 -mcpu=native -flto=full -DNDEBUG'
CC=clang CFLAGS="$flags" ./configure --without-icu --without-readline --without-zlib --quiet
make -s -j6 -C src/backend generated-headers
{
    echo "PostgreSQL REL_18_6 git archive $commit"
    echo "CC=clang CFLAGS='$flags' ./configure --without-icu --without-readline --without-zlib"
    echo "Training on $train (separate disposable cluster)"
    echo "PGO: -fprofile-instr-generate then -fprofile-instr-use"
    grep -E '^(CC|CFLAGS|CPPFLAGS|LDFLAGS) *=' src/Makefile.global
    grep '^#define USE_.*CRC32C' src/include/pg_config.h
    clang -mcpu=native -### -x c -c /dev/null 2>&1 | grep -o '"-target-cpu" "[^"]*"'
} > "$out/postgres.txt"
tool=src/bin/pg_waldump
rebuild() {
    for sub in "$tool" src/common src/port; do
        make -s -C "$sub" clean
    done
    # Only frontend archives are used by pg_waldump. Building server copies
    # with the frontend training profile causes mismatched profile warnings.
    make -j6 -C src/port libpgport.a COPT="$1"
    make -j6 -C src/common libpgcommon.a COPT="$1"
    make -j6 -C "$tool" -o submake-libpgport COPT="$1"
}
rebuild ''
cp "$tool/pg_waldump" "$out/pg-native"
rebuild -fprofile-instr-generate
LLVM_PROFILE_FILE="$build/train.profraw" "$tool/pg_waldump" -p "$train" \
    "$(cat "$train/full")" "$(cat "$train/switched")" >/dev/null
xcrun llvm-profdata merge train.profraw -o train.profdata
xcrun llvm-profdata show train.profdata >> "$out/postgres.txt"
rebuild "-fprofile-instr-use=$build/train.profdata"
cp "$tool/pg_waldump" "$out/pg-pgo"
for variant in native pgo; do
    bin="$out/pg-$variant"
    "$bin" --version >> "$out/postgres.txt"
    shasum -a 256 "$bin" >> "$out/postgres.txt"
    otool -tvV "$bin" | awk '/crc32c[bwhx]/{n++} END{print n+0,"ARM CRC32C instructions"; exit !n}' >> "$out/postgres.txt"
done
