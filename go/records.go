package main

import (
	"errors"
	"fmt"
	"hash/crc32"
	"strconv"
)

var castagnoli = crc32.MakeTable(crc32.Castagnoli)

// PostgreSQL 18 access/rmgrlist.h.
var managers = [...]string{"XLOG", "Transaction", "Storage", "CLOG", "Database", "Tablespace", "MultiXact", "RelMap", "Standby", "Heap2", "Heap", "Btree", "Hash", "Gin", "Gist", "Sequence", "SPGist", "BRIN", "CommitTs", "ReplicationOrigin", "Generic", "LogicalMessage"}

func appendLSN(dst []byte, n uint64) []byte {
	const digits = "0123456789ABCDEF"
	var buf [17]byte
	for i := 16; i > 8; i-- {
		buf[i] = digits[n&15]
		n >>= 4
	}
	buf[8] = '/'
	i := 8
	for {
		i--
		buf[i] = digits[n&15]
		n >>= 4
		if n == 0 {
			break
		}
	}
	return append(dst, buf[i:]...)
}

func (r *reader) records(p []byte, addr uint64, rem int) error {
	if r.switched {
		return errors.New("populated page after XLOG_SWITCH")
	}
	pos := 24
	if addr%segmentSize == 0 {
		pos = 40
	}
	if rem != r.remaining {
		if r.count == 0 && r.remaining == 0 {
			return errors.New("missing previous segment")
		}
		return fmt.Errorf("continuation length %d, expected %d", rem, r.remaining)
	}
	if rem != 0 {
		n := min(rem, pageSize-pos)
		r.partial = append(r.partial, p[pos:pos+n]...)
		r.remaining -= n
		if r.remaining != 0 {
			return nil
		}
		if err := r.accept(r.partial, r.start); err != nil {
			return err
		}
		r.partial = r.partial[:0]
		if addr/segmentSize != r.start/segmentSize {
			r.across++
		}
		if addr/pageSize > r.start/pageSize+1 {
			r.multi++
		}
		pos += (n + 7) &^ 7
	}
	for pos < pageSize {
		if r.switched {
			for _, b := range p[pos:] {
				if b != 0 {
					return errors.New("data after XLOG_SWITCH")
				}
			}
			return nil
		}
		// MAXALIGN leaves at least eight bytes even for a split header.
		start := addr + uint64(pos)
		length := le.Uint32(p[pos:])
		if length < 24 || length > maxRecord {
			return fmt.Errorf("invalid record length %d at %s", length, appendLSN(nil, start))
		}
		n := int(length)
		if n > pageSize-pos {
			// Allocate only for bytes actually read, never an untrusted record length.
			r.partial = append(r.partial, p[pos:]...)
			r.start, r.remaining = start, n-(pageSize-pos)
			r.crossed++
			if pageSize-pos < 24 {
				r.split++
			}
			return nil
		}
		if err := r.accept(p[pos:pos+n], start); err != nil {
			return err
		}
		pos += (n + 7) &^ 7
	}
	return nil
}

func (r *reader) accept(raw []byte, start uint64) error {
	// ValidXLogRecord checks data first, then header up to xl_crc.
	crc := crc32.Update(crc32.Checksum(raw[24:], castagnoli), castagnoli, raw[:20])
	if stored := le.Uint32(raw[20:]); crc != stored {
		return fmt.Errorf("CRC32C mismatch at %s: stored %08X, computed %08X", appendLSN(nil, start), stored, crc)
	}
	prev := le.Uint64(raw[8:])
	if prev >= start || (r.count > 0 && prev != r.previous) {
		return fmt.Errorf("invalid previous LSN at %s", appendLSN(nil, start))
	}
	info, id := raw[16], raw[17]
	if int(id) >= len(managers) && id < 128 {
		return fmt.Errorf("invalid resource manager %d", id)
	}
	var change heapChange
	if id == 10 {
		if err := change.decode(info, raw[24:]); err != nil {
			return fmt.Errorf("%w at %s", err, appendLSN(nil, start))
		}
	}
	if r.printRows {
		b := appendLSN(append(r.rows, "lsn="...), start)
		b = appendLSN(append(b, " prev="...), prev)
		b = strconv.AppendUint(append(b, " xid="...), uint64(le.Uint32(raw[4:])), 10)
		b = append(b, " rmgr="...)
		if id >= 128 {
			b = strconv.AppendUint(append(b, "custom"...), uint64(id), 10)
		} else {
			b = append(b, managers[id]...)
		}
		b = strconv.AppendUint(append(b, " len="...), uint64(len(raw)), 10)
		if change.op != "" {
			b = change.appendTo(b)
		}
		r.rows = append(b, '\n')
	}
	r.previous = start
	r.count++
	r.switched = id == 0 && info&0xf0 == 0x40
	return nil
}
