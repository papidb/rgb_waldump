# Go, Rust, Blood and PostgreSQL 18.6 on Apple M5

## Four-way comparison

On 1 GiB of insert-heavy WAL, Go took 197.00 ms versus 254.48 ms for Rust
and 262.92 ms for Blood. Go used about 2.5 times their peak memory. All
three readers verified CRC32C and emitted identical rows. PostgreSQL's
direct run includes additional decoding and formatting. Its normalized
pipeline took 1181.32 ± 17.20 ms including Perl (4.73 MiB reported peak).

Each cell gives mean ± sample standard deviation in ms, then highest RSS
in MiB. The three ports read 64 KiB per chunk. Hyperfine warned about
shell calibration below 5 ms, so the 16 MiB column uses 30 shell-free
runs after 6 warmups. Larger sizes use 10 runs after 3 warmups, as before.
Warm cache, AC power, Low Power Mode off. No samples were removed.

| Build | 16 MiB | 256 MiB | 1 GiB |
|---|---:|---:|---:|
| Go ARMv8.7 | 4.83 ± 0.12 / 4.59 | 50.68 ± 0.20 / 4.63 | 197.36 ± 0.38 / 4.69 |
| Go ARMv8.7 + PGO | 4.86 ± 0.15 / 4.67 | 50.71 ± 0.17 / 4.61 | 197.00 ± 0.42 / 4.64 |
| Rust native + LTO | 5.37 ± 0.07 / 1.73 | 66.10 ± 0.48 / 1.83 | 254.48 ± 1.46 / 1.89 |
| Blood ARM CRC + PGO | 5.36 ± 0.12 / 1.84 | 66.25 ± 0.30 / 1.86 | 262.92 ± 2.17 / 1.86 |
| PostgreSQL PGO direct | 10.35 ± 0.17 / 1.83 | 134.84 ± 1.57 / 1.83 | 525.14 ± 5.93 / 1.83 |

Go 1.27.3, `GOARM64=v8.7,crypto CGO_ENABLED=0`, default compiler optimizations,
`-pgo=off` versus `-pgo=<CPU profile>`. Go uses `hash/crc32` Castagnoli,
reusable byte slices and direct numeric formatting. The PGO difference was
under 0.2% at 1 GiB. Reducing PGO reads to 8 KiB saved 224 KiB of peak RSS
and increased elapsed time to 280.00 ± 0.85 ms.

The [initial profile](results/go/training.txt) attributed 98% of samples
to system calls. [bench-go.sh](bench-go.sh) now samples 500 in-memory
passes over the separate training pair used by the other builds. All timed
commands still read the actual files and write to `/dev/null`. The
[1 GiB profile](results/go-cpu/profile-go.txt) shows hardware CRC32C
(38 samples), read (21), numeric formatting (14) and memory copies (13).
Idle Go runtime threads also appear, so these counts are not CPU percentages.
See [measurements, parity checks and build logs](results/go-cpu).

## Hardware CRC32C in Blood

On 1 GiB, switching the PGO build from table lookups to ARM CRC32C lowered
mean wall time by 23.5% (30.6% higher throughput). The ARM build took 2.4%
longer than Rust and used 32 KiB less peak RSS. Both printed identical rows.
The direct PostgreSQL run includes extra descriptions.

Mean ± sample standard deviation in ms, then maximum RSS in MiB. Same
AC-powered run, 3 warmups, 10 measurements, 64 KiB reads in both readers.

| Build | 16 MiB | 256 MiB | 1 GiB |
|---|---:|---:|---:|
| Blood software CRC + PGO | 6.64 ± 0.13 / 1.86 | 85.94 ± 0.55 / 1.88 | 340.67 ± 4.69 / 1.88 |
| Blood ARM CRC | 5.69 ± 0.10 / 1.83 | 71.34 ± 0.28 / 1.84 | 280.34 ± 2.72 / 1.84 |
| Blood ARM CRC + PGO | 5.35 ± 0.09 / 1.84 | 66.36 ± 0.26 / 1.86 | 260.77 ± 1.13 / 1.86 |
| Rust native + LTO | 5.41 ± 0.08 / 1.73 | 66.34 ± 0.44 / 1.83 | 254.55 ± 3.04 / 1.89 |
| PostgreSQL PGO direct | 10.17 ± 0.21 / 1.83 | 135.99 ± 3.55 / 1.83 | 520.25 ± 5.24 / 1.83 |
| PostgreSQL PGO + filter | 22.80 ± 0.24 / 4.72 | 291.15 ± 1.69 / 4.72 | 1161.26 ± 8.11 / 4.75 |

`./bench.sh` builds and tests the ARM variant, checks disassembly, and compares
8 and 64 KiB reads against both PostgreSQL builds before timing. See
[results/armcrc](results/armcrc) for raw measurements and profiles. Blood
reported 215 unprofiled functions and zero stale functions in both variants.
The ARM profile had 78/175 samples in `accept` including inlined work,
25 in `pread` and 20 in `str_push_grow`. Earlier sections used software CRC.

## CPU tuning, full LTO and profile-guided optimization

`./bench.sh` now trains all three tools on the same separate 20,436-record
fixture and tests against the original insert-heavy WAL. Install Homebrew
`llvm` matching rustc's LLVM major (23 here) for Rust profile merging.
Blood and PostgreSQL use `xcrun llvm-profdata`. All six reference diffs
passed for both read sizes. PostgreSQL prints extra descriptions; the last
row includes Perl normalization to exactly the fields Blood and Rust print.

Mean ± sample standard deviation (ms), then highest RSS (MiB):

| Build | 16 MiB | 256 MiB | 1 GiB repeat |
|---|---:|---:|---:|
| Blood previous release | 7.22 ± 0.08 / 1.88 | 95.25 ± 0.57 / 1.89 | 380.5 ± 11.8 / 1.91 |
| Blood CPU + LTO | 7.02 ± 0.14 / 1.84 | 94.20 ± 5.05 / 1.95 | 365.2 ± 3.4 / 1.88 |
| Blood CPU + LTO + PGO | 6.61 ± 0.11 / 1.86 | 87.78 ± 2.52 / 1.97 | 339.1 ± 1.0 / 1.88 |
| Rust CPU + LTO | 5.40 ± 0.08 / 1.73 | 67.33 ± 1.25 / 1.83 | 254.9 ± 2.9 / 1.89 |
| Rust CPU + LTO + PGO | 5.62 ± 0.12 / 1.72 | 70.13 ± 0.52 / 1.81 | 267.1 ± 1.6 / 1.88 |
| PostgreSQL CPU + LTO | 11.22 ± 0.37 / 1.81 | 151.67 ± 0.77 / 1.81 | 622.8 ± 7.3 / 1.81 |
| PostgreSQL CPU + LTO + PGO | 10.25 ± 0.27 / 1.83 | 136.47 ± 2.05 / 1.83 | 525.1 ± 17.1 / 1.83 |
| PostgreSQL PGO + filter | 22.76 ± 0.18 / 4.70 | 298.21 ± 6.46 / 4.72 | 1422.2 ± 20.1 / 4.73 |

Blood and Rust use 64 KiB reads here. See [all measurements](results/pgo)
for 8 KiB results, compiler versions, logs, parity and profiles. The first
run used 3 warmups and 10 measurements. Hyperfine flagged a 1,233 ms
PostgreSQL PGO sample (613.10 ± 223.19 ms overall), so the 1 GiB column
uses a [full repeat](results/pgo/repeat) with the same binaries, 6 warmups
and 15 measurements. No individual samples were removed.

Blood used `BLOOD_CPU=apple-m4`, matching Apple Clang's native target;
Rust detected `apple-m5`. Blood reported 215 unprofiled live functions
and zero stale functions. The profile included 20,436 record acceptances.
See NOTES.md. Blood still uses software CRC32C. In the first PGO profiles,
Blood spent 159/302 samples in `accept` including inlined work, and Rust
spent 64/224 in hardware CRC32C. These samples do not establish why Rust
slowed down with this profile. The previous results below predate this run.

## Three-way comparison

The Rust port took 257.19 ms on 1 GiB, 32.2% less elapsed time than Blood
with the same 64 KiB reads. Peak RSS differed by one 16 KiB page. Both
produced identical rows and verified every CRC. PostgreSQL's direct output
includes more fields. The normalized pipeline includes Perl's work.

Each cell shows mean ± sample standard deviation in ms, then peak RSS in MiB.
All figures in this table come from [the same run](results/rust), with 3
warmups and 10 measured runs per cell, warm cache, AC power and Low Power
Mode off. See [parity checks](results/rust/parity.txt) and
[versions and flags](results/rust/environment.txt).

| Command | 16 MiB | 256 MiB | 1 GiB |
|---|---:|---:|---:|
| Rust 64 KiB | 5.40 ± 0.06 / 1.73 | 66.46 ± 0.44 / 1.83 | 257.19 ± 2.95 / 1.89 |
| Rust 8 KiB | 6.54 ± 0.08 / 1.56 | 86.97 ± 0.46 / 1.63 | 338.53 ± 3.09 / 1.70 |
| Blood 64 KiB | 7.19 ± 0.09 / 1.88 | 96.10 ± 1.21 / 1.89 | 379.45 ± 3.23 / 1.91 |
| Blood 8 KiB | 8.29 ± 0.13 / 1.67 | 115.97 ± 2.94 / 1.67 | 452.48 ± 1.40 / 1.69 |
| PostgreSQL PGO direct | 10.40 ± 0.28 / 1.83 | 135.11 ± 2.37 / 1.83 | 530.66 ± 13.24 / 1.83 |
| PostgreSQL PGO + filter | 22.82 ± 0.14 / 4.72 | 294.37 ± 2.62 / 4.72 | 1220.47 ± 43.66 / 4.75 |

Rust 1.101.0 used Cargo release, native CPU, fat LTO and one codegen unit.
The [Rust profile](results/rust/profile-rust.txt) sampled the 64 KiB build
before any tuning. Of 191 top-of-stack samples, 56 were in listed formatting
and output adapter functions (29%), 39 in `read` (20%), 34 in ARM CRC32C
functions (18%) and 30 in `memmove` (16%). Rust's `crc32c` 0.6.9 uses ARM
instructions here; Blood uses lookup tables. These samples cannot isolate
how much of the speed difference comes from checksum implementation.

## Streaming comparison

We retimed the saved original executable alongside two read sizes on the
same WAL, on AC power with Low Power Mode off. The optimized PostgreSQL
binary matched the original SHA-256. All three Blood configurations matched
both PostgreSQL builds after normalization at each size. Times below use
direct output to `/dev/null`, with 3 warmups and 10 timed runs per cell.
Each cell gives mean ± sample standard deviation (ms) and peak RSS (MiB).

| WAL | Buffered Blood | 8 KiB Blood | 64 KiB Blood (default) | PostgreSQL PGO |
|---|---:|---:|---:|---:|
| 16 MiB | 8.7 ± 0.1 / 21.36 | 8.3 ± 0.2 / 1.67 | 7.3 ± 0.1 / 1.88 | 10.5 ± 0.5 / 1.83 |
| 256 MiB | 102.3 ± 1.6 / 21.38 | 120.7 ± 9.6 / 1.67 | 97.2 ± 0.9 / 1.89 | 133.7 ± 1.3 / 1.83 |
| 1 GiB | 385.2 ± 1.2 / 21.42 | 457.9 ± 3.3 / 1.69 | 382.5 ± 8.4 / 1.91 | 527.1 ± 4.1 / 1.83 |

At 1 GiB the default cut peak RSS by 91% with a time difference smaller
than the run-to-run variation. It took 27% less time than PostgreSQL and
used 80 KiB more peak RSS. Single-page reads used 144 KiB less than PostgreSQL
and took 13% less time. These insert-heavy results include output formatting;
PostgreSQL describes more fields. Large spanning records can increase RSS.
See [streaming measurements and profiles](results/stream). The commands below
now run this comparison, using the original executable or rebuilding its
source snapshot from `results/ac/*.blood.txt`.

## Original buffered baseline

On 1 GiB of insert-heavy WAL, bwaldump took **388.3 ms**, versus **521.6 ms**
for the fastest unmodified pg_waldump build writing its usual output directly
to `/dev/null`. The narrower Blood output took 25.6% less elapsed time and
used 11.7 times the peak RSS. Matching output with an external filter took
1,152.2 ms for the PostgreSQL pipeline. These are end-to-end measurements;
they cannot establish which parser alone is faster.

## Results

AC power, Low Power Mode off, macOS 26.5.1 (25F80), Apple M5, 10 CPU cores,
24 GiB RAM. Hyperfine 2.0.0, input pre-read into the page cache, 3 warmups
and 10 measured runs **per command and size**. Wall times are mean ± sample
standard deviation in milliseconds. RSS is the highest `memory_peak_resident`
value in the 10 measurements, in MiB.

| WAL | Records | bwaldump | pg_waldump PGO + filter (same fields) | pg_waldump PGO direct | pg_waldump native direct |
|---|---:|---:|---:|---:|---:|
| 16 MiB | 17,226 | 8.67 ± 0.08 | 23.49 ± 0.28 | 10.39 ± 0.32 | 11.60 ± 0.44 |
| 256 MiB | 263,423 | 98.79 ± 0.83 | 295.24 ± 4.51 | 134.28 ± 2.96 | 151.08 ± 1.53 |
| 1 GiB | 1,049,077 | 388.29 ± 1.87 | 1,152.25 ± 6.24 | 521.61 ± 5.85 | 590.44 ± 7.16 |

| Peak RSS (MiB) | bwaldump | PGO + filter | PGO direct | Native direct |
|---|---:|---:|---:|---:|
| 16 MiB | 21.36 | 4.72 | 1.83 | 1.81 |
| 256 MiB | 21.38 | 4.64 | 1.83 | 1.81 |
| 1 GiB | 21.42 | 4.75 | 1.83 | 1.81 |

Pipeline RSS is hyperfine's reported peak, not the simultaneous sum of the
shell, PostgreSQL and Perl processes. Compare direct columns for individual
processes. Blood reads a 16 MiB segment and buffers its output before writing.

## What was measured

* A network-isolated, disposable OrbStack container running PostgreSQL 18.6
  generated 64 consecutive 16 MiB segments. The smaller inputs are prefixes
  ending at intentional WAL switches. Counts overlap. Of the 1,049,077 records,
  1,045,200 were heap inserts, including page initialization. Results may differ
  with smaller records, different operations, compression or cold storage.
* Both tools ran natively on the same files. `diff.sh` checked every line
  from both PostgreSQL builds before timing. All six comparisons passed:
  LSN, previous LSN, XID, manager, total length and applicable heap operation,
  relation, block and old block. Both tools verified CRC32C. Flipping one
  bit at offset 8216 of a copy of the first segment caused all three binaries
  to reject record `0/02001EF8`.
* Stock pg_waldump formats additional descriptions, block details and lengths.
  `normalize.pl` projects these onto the Blood fields. The matched pipeline
  includes the pipe and Perl 5.34.1 processing; the direct runs omit both.
  All final output went to `/dev/null`. PostgreSQL does more general record
  decoding. Blood limits detailed decoding to selected heap operations,
  checks segment continuity and scans zero padding after switches.

## Builds and profiles

* Blood 0.0.25 (store vintage `#e480e909`):
  `blood build --release --opt 3 --symbols -o bwaldump`.
* Unmodified [PostgreSQL REL_18_6](https://github.com/postgres/postgres/tree/724edf9bde9d356724ad384a2e196edc3c9f80f7).
  Verified the tag with `git ls-remote`; `bench-pg.sh` extracts a fresh
  `git archive` from that commit. Apple Clang 21.0.0, `-O3 -mcpu=native
  -flto=full -DNDEBUG`, `--without-icu --without-readline --without-zlib`.
  Clang selected `apple-m4`, its newest supported Apple M-series target.
  Both builds use ARM CRC32C instructions. The PGO build also used
  `-fprofile-instr-generate`, `llvm-profdata merge`, then a clean rebuild with
  `-fprofile-instr-use` from a separate disposable training cluster. PGO
  reduced direct wall time by 11.7% at 1 GiB. Full flags, binary hashes and
  power checks are in [environment.txt](results/ac/environment.txt).
* macOS `sample`, 1 ms interval on separate 1 GiB runs. Of 265 Blood samples,
  106 (40%) were in table-based `crc32c_long`, 53 (20%) in `read`, 38 (14%)
  in the listed string push, join and free routines, 20 (8%) in decimal/hex
  formatting and 17 (6%) in `memmove`. PostgreSQL's PGO profile had 107 of
  427 samples (25%) in `dopr`, 66 (15%) in `XLogReadRecord`, 59 (14%) in
  `memmove` and 57 (13%) in `pread`. These are approximate top-of-stack
  shares. No bwaldump optimization was applied after profiling.

## Reproduce

Install Blood 0.0.25, Rust with Cargo (tested with 1.101.0), Xcode command-line tools, OrbStack and Homebrew
`hyperfine` (2.0), `bison`, `flex`. Connect AC power with Low Power Mode off.

```sh
RESULTS=results/rerun ./bench.sh
# Or reuse this machine's exact benchmark inputs:
RESULTS=results/replay ./bench.sh fixtures/bench.5LrCih
```

The scripts build only the PostgreSQL tool and its dependencies. Generation,
training, diffs, compilation and sampling are outside the timed commands.
See [results/rust](results/rust) for the latest run and [results/ac](results/ac) for the original JSON measurements, parity logs,
profiles and text summaries. Earlier results at the top of `results/` used
basic `-O3 -g`; `results/tuned/` crossed a battery-to-AC transition. Neither
was pooled with the AC run.
