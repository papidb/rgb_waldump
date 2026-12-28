# Blood notes

macOS arm64, `blood --version`: 0.0.25 (store vintage #e480e909).
Pinned in package.blood. Source and skill: anomalyco/blood v0.0.25,
427981f4d5a53da52eaa1f70b75170bd23c2de46.

## Concurrent commands can cancel each other

In a single package, run `blood lint & blood check; wait` while a build
is also running. Timing dependent. Here lint exited 2 with
`error: source was superseded by a newer owner (pid 9112, check)`.
Running lint separately succeeded. Run compiler commands sequentially.

## Default build needs a manifest entry

With `Package { name: "bwaldump" }` and a public `bwaldump.main`,
`blood build -o bwaldump` reports `package.blood has no entry: field`.
Add `entry: "bwaldump.main"` or name the entry on the command line.
This is CLI behavior, not a confirmed bug.

## File metadata

`std.sys.Fs.stat(path)?.len` on a symbolic link reports the length of
the link text. Reproduce with `ln -s file link` where file is 16 MiB:
stat on `link` gives 4. This is documented lstat behavior. Use
`stat_follow_os(std.path.OsPath.from_str(path))` for the target size.

## CRC32C implementation on Apple Silicon

With Blood 0.0.25 on this M5, `std.hash.crc32c_from` uses the table-based
code in `std/hash.blood`. The optimized executable contains no ARM CRC32C
instructions. Reproduce with `blood build --release --opt 3 --symbols -o bwaldump`
then `otool -tvV bwaldump | grep -E 'crc32c[bwhx][[:space:]]'` (no matches).
The same check finds 28 instructions in `.deps/tuned/pg-pgo`. On the 1 GiB
run, `crc32c_long` accounted for 106 of 265 top-of-stack samples. This is
a performance observation; all record checksums agreed.

## Native CPU and PGO diagnostics (Blood 0.0.25, M5)

`BLOOD_CPU=native blood build --release --opt 3 --lto full --symbols --pgo generate="$PWD/.deps/tuned" -o .deps/tuned/blood-gen`
emitted `is not a recognized feature for this target (ignoring feature)`
for a combined `+v8.7a+aes+bf16+...` feature string. The build succeeded.
`BLOOD_CPU=apple-m4` avoided this warning and matches Apple's Clang native
CPU selection on this machine.

After `./bench.sh`, reproduce the separate profile coverage warning with
`bash bench-pgo.sh "$(cat .deps/tuned/training-dir)"`. The freshly generated
profile reported zero stale functions but 215 live functions unprofiled
across 24/36 units. `xcrun llvm-profdata show --all-functions --counts .deps/tuned/blood.profdata | grep -A3 'bwaldump.*accept'`
shows 20,436 hits. Partial coverage is a limitation of this measurement;
its cause is unconfirmed.

## ARM CRC32C through the LLVM backend

Blood 0.0.25 accepts LLVM intrinsic names in an `extern service`. On Apple
Silicon, `./build-arm64.sh` and `otool -tvV .deps/tuned/blood-arm | grep -E 'crc32c[bwhx][[:space:]]'`
show the four instruction widths. See `arm64/package.blood` for the symbol
allowlist and `arm64/crc.blood` for signatures. This depends on the LLVM
backend and is outside Blood's documented portable API.

Moving `provide { ArmCrc }` into an ordinary `priv fn record_crc` produces
`rejected service_wiring`. Provide it at main/test roots and propagate
`needs { ArmCrc }` through callers. The ARM build does this in a temporary
copy so the portable package requires no FFI grant.
