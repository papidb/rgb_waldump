use std::fs::File;
use std::io::{self, Read, Write};
use std::process::ExitCode;
mod heap;
mod records;
use records::Records;

const PAGE: usize = 8192;
const SEGMENT: usize = 16 * 1024 * 1024;
const MAX_RECORD: u32 = 1020 * 1024 * 1024;

fn invalid(message: impl Into<String>) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message.into())
}

#[derive(Default)]
struct Segment {
    base: u64,
    timeline: u32,
    zero_tail: bool,
    records: Option<Records>,
}

impl Segment {
    // PostgreSQL 18 access/xlog_internal.h: short header aligned to 24 bytes,
    // followed by the long header fields on the segment's first page only.
    fn page(&mut self, page: &[u8; PAGE], at: usize, out: &mut impl Write) -> io::Result<()> {
        let u16_at = |i: usize| u16::from_le_bytes(page[i..i + 2].try_into().unwrap());
        let u32_at = |i: usize| u32::from_le_bytes(page[i..i + 4].try_into().unwrap());
        let u64_at = |i: usize| u64::from_le_bytes(page[i..i + 8].try_into().unwrap());
        let magic = u16_at(0);
        if self.zero_tail || (at != 0 && magic == 0) {
            if self.records.as_ref().is_some_and(|r| !r.switched) {
                return Err(invalid("zero page before XLOG_SWITCH"));
            }
            if let Some(i) = page.iter().position(|&b| b != 0) {
                return Err(invalid(format!(
                    "zero magic with nonzero data at byte {}",
                    at + i
                )));
            }
            if !self.zero_tail {
                if self.records.is_none() {
                    writeln!(out, "zero_tail_pages={}", (SEGMENT - at) / PAGE)?;
                }
                self.zero_tail = true;
            }
            return Ok(());
        }
        if magic != 0xD118 {
            return Err(invalid("invalid WAL magic: expected 0xD118"));
        }
        let flags = u16_at(2);
        let tli = u32_at(4);
        let addr = u64_at(8);
        let rem = u32_at(16);
        if flags & !0x0f != 0 {
            return Err(invalid(format!("unknown WAL page flags {flags}")));
        }
        if (flags & 2 != 0) != (at == 0) {
            return Err(invalid("long header required on first page only"));
        }
        if tli == 0 || tli < self.timeline {
            return Err(invalid(format!(
                "invalid timeline {tli} after {}",
                self.timeline
            )));
        }
        if at == 0 {
            if addr % SEGMENT as u64 != 0 {
                return Err(invalid("unaligned segment start"));
            }
            self.base = addr;
        }
        if addr != self.base + at as u64 {
            return Err(invalid("incorrect page address"));
        }
        if (flags & 1 != 0) != (rem != 0) || rem >= MAX_RECORD {
            return Err(invalid(format!(
                "invalid continuation length {rem} for flags {flags}"
            )));
        }
        self.timeline = tli;
        if at == 0 {
            let sysid = u64_at(24);
            let size = u32_at(32);
            let block = u32_at(36);
            if size as usize != SEGMENT {
                return Err(invalid(format!("segment size {size}, expected {SEGMENT}")));
            }
            if block as usize != PAGE {
                return Err(invalid(format!("WAL block size {block}, expected {PAGE}")));
            }
            if let Some(r) = &mut self.records {
                r.begin(addr, sysid)?;
            }
        }
        if let Some(r) = &mut self.records {
            if flags & 8 != 0 {
                return Err(invalid("overwrite continuation requires recovery history"));
            }
            return r.page(page, addr, rem as usize, out);
        }
        write!(
            out,
            "page={} addr={:X}/{:08X} magic={magic:X} flags={flags:04X} tli={tli} rem={rem}",
            at / PAGE,
            addr >> 32,
            addr as u32
        )?;
        if at == 0 {
            writeln!(
                out,
                " header=40 sysid={} segment={SEGMENT} block={PAGE}",
                u64_at(24)
            )
        } else {
            writeln!(out, " header=24")
        }
    }
}

fn dump(
    mut file: File,
    mut out: impl Write,
    segment: &mut Segment,
    buf: &mut [u8],
) -> io::Result<()> {
    let len = file.metadata()?.len();
    if len < SEGMENT as u64 {
        return Err(invalid(format!(
            "byte {len}: truncated segment: expected {SEGMENT} bytes"
        )));
    }
    if len > SEGMENT as u64 {
        return Err(invalid(format!(
            "expected one {SEGMENT}-byte segment, got {len} bytes"
        )));
    }
    segment.zero_tail = false;
    let mut rows = Vec::new();
    for start in (0..SEGMENT).step_by(buf.len()) {
        let size = (SEGMENT - start).min(buf.len());
        let chunk = &mut buf[..size];
        file.read_exact(chunk)?;
        rows.clear();
        for (i, page) in chunk.as_chunks::<PAGE>().0.iter().enumerate() {
            let at = start + i * PAGE;
            segment
                .page(page, at, &mut rows)
                .map_err(|e| invalid(format!("byte {at}: {e}")))?;
        }
        out.write_all(&rows)?;
    }
    out.flush()
}

fn run(paths: &[std::ffi::OsString], records: Option<Records>, pages: usize) -> io::Result<()> {
    let mut segment = Segment {
        records,
        ..Segment::default()
    };
    let mut buf = vec![0; PAGE * pages];
    let mut out = io::stdout().lock();
    for path in paths {
        File::open(path)
            .and_then(|file| dump(file, &mut out, &mut segment, &mut buf))
            .map_err(|e| invalid(format!("{}: {e}", path.display())))?;
    }
    if let Some(r) = segment.records {
        r.finish(&mut out)?;
    }
    out.flush()
}

fn main() -> ExitCode {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let print = args.first().is_some_and(|a| a == "--records");
    let verify = print || args.first().is_some_and(|a| a == "--verify");
    let paths = &args[verify as usize..];
    if paths.is_empty() || (!verify && paths.len() != 1) {
        eprintln!("usage: rwaldump SEGMENT | rwaldump (--verify | --records) SEGMENT ...");
        return ExitCode::from(2);
    }
    let pages = std::env::var("BWALDUMP_PAGES_PER_READ")
        .unwrap_or_else(|_| "8".into())
        .parse()
        .unwrap_or(0);
    if !(1..=SEGMENT / PAGE).contains(&pages) {
        eprintln!("rwaldump: BWALDUMP_PAGES_PER_READ must be 1..2048");
        return ExitCode::from(2);
    }
    match run(paths, verify.then(|| Records::new(print)), pages) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("rwaldump: {e}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn highest_aligned_segment_and_decreasing_timeline() {
        let mut page = [0; PAGE];
        page[..2].copy_from_slice(&0xd118u16.to_le_bytes());
        page[2] = 2;
        page[4] = 2;
        let base = u64::MAX - SEGMENT as u64 + 1;
        page[8..16].copy_from_slice(&base.to_le_bytes());
        page[32..36].copy_from_slice(&(SEGMENT as u32).to_le_bytes());
        page[36..40].copy_from_slice(&(PAGE as u32).to_le_bytes());
        let mut segment = Segment::default();
        let mut out = Vec::new();
        segment.page(&page, 0, &mut out).unwrap();
        assert!(out.starts_with(b"page=0 addr=FFFFFFFF/FF000000 "));
        page[2] = 0;
        page[4] = 1;
        page[8..16].copy_from_slice(&(base + PAGE as u64).to_le_bytes());
        assert!(segment.page(&page, PAGE, &mut out).is_err());
    }
}
