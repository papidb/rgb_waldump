#!/bin/bash
# Run from bench.sh with the same disposable training fixture as the other tools.
set -euo pipefail
cd "$(dirname "$0")"
train=$(cd "$1" && pwd)
out="$PWD/.deps/tuned"
mkdir -p "$out"
export GOARM64=v8.7,crypto CGO_ENABLED=0
unset BWALDUMP_PAGES_PER_READ
go version
echo "GOARM64=$GOARM64 CGO_ENABLED=$CGO_ENABLED; training on $train (500 in-memory passes)"
cd go
go test -pgo=off ./...
go build -pgo=off -o "$out/gwaldump" .
GWAL_TRAIN="$train" go test -pgo=off -count=1 -run '^TestTrain$' \
    -o "$out/go-train.test" -cpuprofile "$out/go.pprof"
go tool pprof -top -nodecount=12 "$out/go-train.test" "$out/go.pprof"
go build -pgo="$out/go.pprof" -o "$out/gwaldump-pgo" .
for exe in "$out/gwaldump" "$out/gwaldump-pgo"; do
    go version -m "$exe"
    shasum -a 256 "$exe"
    go tool objdump -s 'hash/crc32.castagnoliUpdate' "$exe" | grep CRC32C
done
