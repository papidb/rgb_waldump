# bwaldump

Read page headers, verify records or print one line per record across consecutive little-endian
PostgreSQL 18 WAL segments (16 MiB, 8 KiB pages, 8-byte alignment).
Requires Blood 0.0.25; tests use Bash,
Perl and Docker with the local OrbStack context.

```sh
blood build -o bwaldump
./test.sh                     # generate fresh WAL and run all checks
dir=$(./generate.sh | tail -1)
./bwaldump "$dir/$(cat "$dir/full")"
./bwaldump --verify "$dir/$(cat "$dir/full")" "$dir/$(cat "$dir/switched")"
./bwaldump --records "$dir/$(cat "$dir/full")" "$dir/$(cat "$dir/switched")"
./diff.sh "$dir"
```

The generator initializes a fresh cluster inside a network-disabled
`postgres:18.6` container. Only a new fixture directory is mounted.
The container is removed after copying the closed WAL and control metadata.

Addresses come from the first header, independent of filename. `rem` is
the number of bytes still needed for a continuing record. A completely
zero suffix after a populated page is reported separately in page mode.

`--records` prints verified records in WAL order:

```text
lsn=0/02000028 prev=0/0178DB50 xid=753 rmgr=Heap len=1023 op=INSERT+INIT rel=1663/5/16384 blk=0
lsn=0/0346E080 prev=0/0346E048 xid=760 rmgr=Heap len=1106 op=UPDATE rel=1663/5/16390 blk=20 old_blk=0
lsn=0/03479DE0 prev=0/03479D98 xid=761 rmgr=Heap len=8059 op=DELETE rel=1663/5/16390 blk=12
```

For Heap INSERT, UPDATE, HOT_UPDATE and DELETE, `rel` is the physical
tablespace/database/relfilenumber and `blk` is the heap block. Updates
show the destination in `blk` and add `old_blk` when the source page
differs. `+INIT` marks a newly initialized page. Visibility-map references
are parsed separately and omitted from output. Other records, including
Heap2 MULTI_INSERT, retain the five header fields.

`len` is `xl_tot_len` in bytes, including full-page images and excluding
WAL page headers and alignment padding. This is `tot` in pg_waldump's
`rec/tot`. All modes read 64 KiB at a time by default. Set
`BWALDUMP_PAGES_PER_READ=1` for 8 KiB reads (valid range: 1–2048 pages).
Page and record output flush after each successful chunk. Check the exit
status: a late error can leave a valid prefix on stdout. Verification prints
only a final summary. A record spanning pages needs separate reassembly
space proportional to its length.

`--verify` and `--records` require complete records at both ends of the input range.
Supply adjacent segments in order when a record crosses a file boundary.
It checks continuation lengths, previous links, resource manager IDs and
CRC32C (payload, then first 20 header bytes). A zero suffix requires an
XLOG_SWITCH. Recovery overwrite continuations are explicitly unsupported.
`cross_page` counts records spanning at least two pages; `multi_page`
counts those spanning at least three. The summary counts overlap.

`diff.sh` uses `normalize.pl` to compare the five record fields and all
applicable heap fields in order against pg_waldump,
then derives occupied pages and all five summary counts from
pg_waldump LSNs and total lengths. `test.sh` also checks that both tools
identify the same bad record after a bit flip in the second segment.

Source: PostgreSQL REL_18_6, `src/include/access/{xlog_internal,xlogrecord,heapam_xlog}.h`,
`src/include/storage/relfilelocator.h`, `src/backend/access/heap/heapam.c`,
`src/backend/access/transam/{xlogreader,xlog}.c` and
`src/bin/pg_waldump/pg_waldump.c`.

## Apple Silicon hardware CRC32C

`./build-arm64.sh` tests and builds `.deps/tuned/blood-arm`. Pass a training
fixture directory from `generate.sh` to also build `.deps/tuned/blood-arm-pgo`.
Both take the same arguments as `bwaldump`. The script checks the build
host for ARM CRC support. Only run these binaries on compatible CPUs.

The build copies the shared reader to a temporary package, substitutes
`arm64/crc.blood` for `crc.blood`, and adds Blood's required service
declarations to the calling functions and test roots. LLVM lowers the
intrinsics to CPU instructions. Ordinary `blood build` retains the portable
standard-library implementation.

## Rust port

`rust/` contains `rwaldump` with the same CLI, page size, read-size setting,
output fields and recovery limitations. Tested with Rust 1.101.0.

```sh
RUSTFLAGS="-C target-cpu=native" cargo build --manifest-path rust/Cargo.toml --locked --release
rust/test.sh                     # Rust tests, shared corruption tests and reference diffs
rust/target/release/rwaldump --records "$dir/$(cat "$dir/full")" "$dir/$(cat "$dir/switched")"
```

## Go port

`go/` contains `gwaldump` (Go 1.24+, tested with 1.27.3). It uses only the
standard library and accepts the same arguments and `BWALDUMP_PAGES_PER_READ`.

```sh
mkdir -p .deps
go -C go build -o ../.deps/gwaldump .
go -C go test ./...
WAL_BIN=.deps/gwaldump ./test.sh
```

For the benchmark's Apple M5 builds, `bash bench-go.sh "$dir"` uses the
disposable training fixture generated above and creates `.deps/tuned/gwaldump`
and `.deps/tuned/gwaldump-pgo`. The tuned binaries require ARMv8.7 with
the crypto extensions. Use the ordinary build on other hardware.

## Benchmarks

See [BENCHMARK.md](BENCHMARK.md) for the AC-power measurements, profiles,
build flags and reproduction commands. `./bench.sh` builds unmodified
PostgreSQL from a pinned upstream commit, creates disposable WAL, compares
every printed field, and runs hyperfine only after all comparisons pass.
It builds CPU-tuned versions with and without profile-guided optimization
for all four tools. `bench-pgo.sh` uses Homebrew LLVM matching Rust's LLVM
version. The tuned binaries are in `.deps/tuned/`.
