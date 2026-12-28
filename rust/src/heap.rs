use super::{PAGE, invalid};
use std::io::{self, Read};

pub struct Change {
    pub op: &'static str,
    pub relation: [u32; 3],
    pub block: u32,
    pub old: Option<u32>,
}

// XLogRecord fragments are packed without alignment. Never read a field
// until its complete byte range is available.
struct Cursor<'a>(&'a [u8]);
impl Cursor<'_> {
    fn take<const N: usize>(&mut self) -> io::Result<[u8; N]> {
        let mut bytes = [0; N];
        self.0
            .read_exact(&mut bytes)
            .map_err(|_| invalid("truncated heap fragment header"))?;
        Ok(bytes)
    }
    fn byte(&mut self) -> io::Result<u8> {
        Ok(self.take::<1>()?[0])
    }
    fn short(&mut self) -> io::Result<usize> {
        Ok(u16::from_le_bytes(self.take()?) as usize)
    }
    fn word(&mut self) -> io::Result<u32> {
        Ok(u32::from_le_bytes(self.take()?))
    }

    fn image(&mut self) -> io::Result<usize> {
        let len = self.short()?;
        let offset = self.short()?;
        let flags = self.byte()?;
        let codec = flags & 0x1c;
        let hole = flags & 1 != 0;
        if !(1..=PAGE).contains(&len)
            || flags > 31
            || codec.count_ones() > 1
            || (codec != 0 && len == PAGE)
        {
            return Err(invalid("invalid heap image length or flags"));
        }
        let gap = if codec == 0 {
            PAGE - len
        } else if hole {
            self.short()?
        } else {
            0
        };
        if hole != (offset != 0) || hole != (gap != 0) || offset + gap > PAGE {
            return Err(invalid("invalid heap image hole"));
        }
        Ok(len)
    }
}

pub fn decode(info: u8, body: &[u8]) -> io::Result<Option<Change>> {
    let op = match info & 0xf0 {
        0 => "INSERT",
        0x80 => "INSERT+INIT",
        0x10 => "DELETE",
        0x20 => "UPDATE",
        0xa0 => "UPDATE+INIT",
        0x40 => "HOT_UPDATE",
        0xc0 => "HOT_UPDATE+INIT",
        _ => return Ok(None),
    };
    let update = matches!(info & 0x70, 0x20 | 0x40);
    let mut result = Change {
        op,
        relation: [0; 3],
        block: 0,
        old: None,
    };
    let mut src = Cursor(body);
    let mut next = 0;
    let mut payload = 0;
    let mut main = 0;
    // DecodeXLogRecord stores all payloads after the fragment headers.
    while src.0.len() > payload {
        let id = src.byte()?;
        match id {
            255 | 254 => {
                main = if id == 255 {
                    src.byte()? as usize
                } else {
                    src.word()? as usize
                };
                payload += main;
                break;
            }
            253 => {
                src.short()?;
                continue;
            }
            252 => {
                src.word()?;
                continue;
            }
            _ => {}
        }
        if id < next || id > 3 || (!update && id > 1) || (next == 0 && id != 0) {
            return Err(invalid(format!("unexpected heap block reference #{id}")));
        }
        next = id + 1;
        let flags = src.byte()?;
        let len = src.short()?;
        if (flags & 0x20 != 0) != (len != 0) {
            return Err(invalid("invalid heap block data length"));
        }
        payload += len;
        if flags & 0x10 != 0 {
            payload += src.image()?;
        }
        if flags & 0x80 == 0 {
            let rel = [src.word()?, src.word()?, src.word()?];
            if id != 0 && rel != result.relation {
                return Err(invalid("heap relation changed within record"));
            }
            result.relation = rel;
        } else if id == 0 {
            return Err(invalid("heap SAME_REL without previous relation"));
        }
        let block = src.word()?;
        // UPDATE references the new page first, then optionally the old one.
        // Remaining references point at the visibility map (fork 2).
        let fork = if id == 0 || (update && id == 1) { 0 } else { 2 };
        if flags & 15 != fork || block == u32::MAX {
            return Err(invalid("invalid heap fork or block"));
        }
        if id == 0 {
            result.block = block;
        }
        if update && id == 1 {
            result.old = Some(block);
        }
    }
    let minimum = if update {
        14
    } else if info & 0x70 == 0x10 {
        8
    } else {
        3
    };
    if next == 0 || main < minimum || payload != src.0.len() {
        return Err(invalid("missing heap block or invalid heap payload length"));
    }
    Ok(Some(result))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn compressed_image_with_hole_and_short_inputs() {
        let mut bytes = vec![0, 0x10, 0, 0, 2, 0, 24, 0, 5, 8, 0];
        for field in [1663u32, 5, 12, 123] {
            bytes.extend(field.to_le_bytes());
        }
        bytes.extend([255, 3, 0, 0, 0, 0, 0]);
        assert_eq!(decode(0, &bytes).unwrap().unwrap().block, 123);
        for n in 0..bytes.len() {
            assert!(decode(0, &bytes[..n]).is_err());
        }
        bytes[8] = 13;
        assert!(decode(0, &bytes).is_err());
    }
}
