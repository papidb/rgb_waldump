use super::{MAX_RECORD, PAGE, SEGMENT, invalid};
use std::io::{self, Write};

// PostgreSQL 18 access/rmgrlist.h, in RmgrId order.
const MANAGERS: [&str; 22] = [
    "XLOG",
    "Transaction",
    "Storage",
    "CLOG",
    "Database",
    "Tablespace",
    "MultiXact",
    "RelMap",
    "Standby",
    "Heap2",
    "Heap",
    "Btree",
    "Hash",
    "Gin",
    "Gist",
    "Sequence",
    "SPGist",
    "BRIN",
    "CommitTs",
    "ReplicationOrigin",
    "Generic",
    "LogicalMessage",
];

#[derive(Default)]
pub struct Records {
    print: bool,
    pub switched: bool,
    last_segment: Option<(u64, u64)>,
    previous: u64,
    start: u64,
    remaining: usize,
    partial: Vec<u8>,
    count: u64,
    crossed: u64,
    split: u64,
    across: u64,
    multi: u64,
}

fn lsn(addr: u64) -> impl std::fmt::Display {
    struct Lsn(u64);
    impl std::fmt::Display for Lsn {
        fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
            write!(f, "{:X}/{:08X}", self.0 >> 32, self.0 as u32)
        }
    }
    Lsn(addr)
}

impl Records {
    pub fn new(print: bool) -> Self {
        Self {
            print,
            ..Self::default()
        }
    }
    pub fn begin(&mut self, addr: u64, system: u64) -> io::Result<()> {
        if let Some((last, id)) = self.last_segment {
            if system != id {
                return Err(invalid("database system identifier changed"));
            }
            if last.checked_add(SEGMENT as u64) != Some(addr) {
                return Err(invalid("nonconsecutive segment"));
            }
        }
        self.last_segment = Some((addr, system));
        self.switched = false;
        Ok(())
    }

    pub fn finish(&self, out: &mut impl Write) -> io::Result<()> {
        if self.remaining != 0 {
            return Err(invalid(format!(
                "truncated record at {}: need {} bytes from next segment",
                lsn(self.start),
                self.remaining
            )));
        }
        if self.print {
            return Ok(());
        }
        writeln!(
            out,
            "verified={} cross_page={} split_header={} cross_segment={} multi_page={}",
            self.count, self.crossed, self.split, self.across, self.multi
        )
    }

    pub fn page(
        &mut self,
        page: &[u8; PAGE],
        addr: u64,
        rem: usize,
        out: &mut impl Write,
    ) -> io::Result<()> {
        if self.switched {
            return Err(invalid("populated page after XLOG_SWITCH"));
        }
        let mut pos = if addr.is_multiple_of(SEGMENT as u64) {
            40
        } else {
            24
        };
        if rem != self.remaining {
            if self.count == 0 && self.remaining == 0 {
                return Err(invalid("missing previous segment"));
            }
            return Err(invalid(format!(
                "continuation length {rem}, expected {}",
                self.remaining
            )));
        }
        if rem != 0 {
            let take = rem.min(PAGE - pos);
            self.partial.extend_from_slice(&page[pos..pos + take]);
            self.remaining -= take;
            if self.remaining != 0 {
                return Ok(());
            }
            let mut raw = std::mem::take(&mut self.partial);
            self.accept(&raw, self.start, out)?;
            raw.clear();
            self.partial = raw;
            self.across += u64::from(self.start / SEGMENT as u64 != addr / SEGMENT as u64);
            self.multi += u64::from(self.start / PAGE as u64 + 1 < addr / PAGE as u64);
            pos += take.next_multiple_of(8);
        }
        while pos < PAGE {
            if self.switched {
                if page[pos..].iter().any(|&b| b != 0) {
                    return Err(invalid("data after XLOG_SWITCH"));
                }
                break;
            }
            // MAXALIGN leaves at least eight bytes for a split header.
            let len = u32::from_le_bytes(page[pos..pos + 4].try_into().unwrap());
            let start = addr + pos as u64;
            if !(24..=MAX_RECORD).contains(&len) {
                return Err(invalid(format!(
                    "invalid record length {len} at {}",
                    lsn(start)
                )));
            }
            let len = len as usize;
            if len > PAGE - pos {
                self.partial.extend_from_slice(&page[pos..]);
                self.start = start;
                self.remaining = len - (PAGE - pos);
                self.crossed += 1;
                self.split += u64::from(PAGE - pos < 24);
                break;
            }
            self.accept(&page[pos..pos + len], start, out)?;
            pos += len.next_multiple_of(8);
        }
        Ok(())
    }

    fn accept(&mut self, raw: &[u8], start: u64, out: &mut impl Write) -> io::Result<()> {
        // ValidXLogRecord: payload, then the header including its two padding bytes.
        let crc = crc32c::crc32c_append(crc32c::crc32c(&raw[24..]), &raw[..20]);
        let stored = u32::from_le_bytes(raw[20..24].try_into().unwrap());
        if crc != stored {
            return Err(invalid(format!(
                "CRC32C mismatch at {}: stored {stored:08X}, computed {crc:08X}",
                lsn(start)
            )));
        }
        let prev = u64::from_le_bytes(raw[8..16].try_into().unwrap());
        if prev >= start || (self.count > 0 && prev != self.previous) {
            return Err(invalid(format!("invalid previous LSN at {}", lsn(start))));
        }
        let rmgr = raw[17];
        let custom;
        let name = if let Some(name) = MANAGERS.get(rmgr as usize) {
            *name
        } else if rmgr >= 128 {
            custom = format!("custom{rmgr}");
            &custom
        } else {
            return Err(invalid(format!("invalid resource manager {rmgr}")));
        };
        let change = if rmgr == 10 {
            crate::heap::decode(raw[16], &raw[24..])
                .map_err(|e| invalid(format!("{e} at {}", lsn(start))))?
        } else {
            None
        };
        if self.print {
            let xid = u32::from_le_bytes(raw[4..8].try_into().unwrap());
            write!(
                out,
                "lsn={} prev={} xid={xid} rmgr={name} len={}",
                lsn(start),
                lsn(prev),
                raw.len()
            )?;
            if let Some(c) = change {
                let [space, db, file] = c.relation;
                write!(out, " op={} rel={space}/{db}/{file} blk={}", c.op, c.block)?;
                if let Some(old) = c.old {
                    write!(out, " old_blk={old}")?;
                }
            }
            writeln!(out)?;
        }
        self.switched = rmgr == 0 && raw[16] & 0xf0 == 0x40;
        self.previous = start;
        self.count += 1;
        Ok(())
    }
}
