// gwaldump reads closed, little-endian PostgreSQL 18 WAL segments.
package main

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"os"
	"strconv"
)

const (
	pageSize    = 8192
	segmentSize = 16 << 20
	maxRecord   = 1020 << 20
)

var le = binary.LittleEndian

type reader struct {
	verify, printRows                    bool
	base, system                         uint64
	timeline                             uint32
	switched, zeroTail                   bool
	partial, rows                        []byte
	start, previous                      uint64
	remaining                            int
	count, crossed, split, across, multi uint64
}

func main() {
	args := os.Args[1:]
	printRows := len(args) > 0 && args[0] == "--records"
	verify := printRows || (len(args) > 0 && args[0] == "--verify")
	if verify {
		args = args[1:]
	}
	if len(args) == 0 || (!verify && len(args) != 1) {
		fmt.Fprintln(os.Stderr, "usage: gwaldump SEGMENT | gwaldump (--verify | --records) SEGMENT ...")
		os.Exit(2)
	}
	pages := 8
	if value, ok := os.LookupEnv("BWALDUMP_PAGES_PER_READ"); ok {
		pages, _ = strconv.Atoi(value)
		if pages < 1 || pages > segmentSize/pageSize {
			fmt.Fprintln(os.Stderr, "gwaldump: BWALDUMP_PAGES_PER_READ must be 1..2048")
			os.Exit(2)
		}
	}
	if err := run(args, pages, verify, printRows, os.Stdout); err != nil {
		fmt.Fprintln(os.Stderr, "gwaldump:", err)
		os.Exit(1)
	}
}

func run(paths []string, pages int, verify, printRows bool, out io.Writer) error {
	r := reader{verify: verify, printRows: printRows}
	buf := make([]byte, pages*pageSize)
	for _, path := range paths {
		if err := r.segment(path, buf, out); err != nil {
			return fmt.Errorf("%s: %w", path, err)
		}
	}
	if r.remaining != 0 {
		return fmt.Errorf("truncated record at %s: need %d bytes from next segment", appendLSN(nil, r.start), r.remaining)
	}
	if verify && !printRows {
		_, err := fmt.Fprintf(out, "verified=%d cross_page=%d split_header=%d cross_segment=%d multi_page=%d\n", r.count, r.crossed, r.split, r.across, r.multi)
		return err
	}
	return nil
}

func (r *reader) segment(path string, buf []byte, out io.Writer) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	stat, err := f.Stat()
	if err != nil {
		return err
	}
	if stat.Size() < segmentSize {
		return fmt.Errorf("byte %d: truncated segment: expected %d bytes", stat.Size(), segmentSize)
	}
	if stat.Size() > segmentSize {
		return fmt.Errorf("expected one %d-byte segment, got %d bytes", segmentSize, stat.Size())
	}
	r.switched, r.zeroTail = false, false
	for offset := 0; offset < segmentSize; offset += len(buf) {
		chunk := buf[:min(len(buf), segmentSize-offset)]
		if _, err := io.ReadFull(f, chunk); err != nil {
			return fmt.Errorf("byte %d: %w", offset, err)
		}
		r.rows = r.rows[:0]
		for i := 0; i < len(chunk); i += pageSize {
			if err := r.page(chunk[i:i+pageSize], offset+i); err != nil {
				return fmt.Errorf("byte %d: %w", offset+i, err)
			}
		}
		if len(r.rows) > 0 {
			if _, err := out.Write(r.rows); err != nil {
				return err
			}
		}
	}
	return nil
}

// access/xlog_internal.h: 24-byte aligned short header plus the first
// page's system identifier, segment size and page size.
func (r *reader) page(p []byte, at int) error {
	magic := le.Uint16(p)
	if r.zeroTail || (at != 0 && magic == 0) {
		if r.verify && !r.switched {
			return errors.New("zero page before XLOG_SWITCH")
		}
		for i, b := range p {
			if b != 0 {
				return fmt.Errorf("zero magic with nonzero data at byte %d", at+i)
			}
		}
		if !r.verify && !r.zeroTail {
			r.rows = fmt.Appendf(r.rows, "zero_tail_pages=%d\n", (segmentSize-at)/pageSize)
		}
		r.zeroTail = true
		return nil
	}
	if magic != 0xd118 {
		return errors.New("invalid WAL magic: expected 0xD118")
	}
	flags, tli, addr, rem := le.Uint16(p[2:]), le.Uint32(p[4:]), le.Uint64(p[8:]), le.Uint32(p[16:])
	if flags > 15 {
		return fmt.Errorf("unknown WAL page flags %d", flags)
	}
	if (flags&2 != 0) != (at == 0) {
		return errors.New("long header required on first page only")
	}
	if tli == 0 || tli < r.timeline {
		return fmt.Errorf("invalid timeline %d after %d", tli, r.timeline)
	}
	if (flags&1 != 0) != (rem != 0) || rem >= maxRecord {
		return fmt.Errorf("invalid continuation length %d", rem)
	}
	if at == 0 {
		id, size, block := le.Uint64(p[24:]), le.Uint32(p[32:]), le.Uint32(p[36:])
		if addr%segmentSize != 0 {
			return errors.New("unaligned segment start")
		}
		if size != segmentSize {
			return fmt.Errorf("segment size %d, expected %d", size, segmentSize)
		}
		if block != pageSize {
			return fmt.Errorf("WAL block size %d, expected %d", block, pageSize)
		}
		if r.timeline != 0 {
			if id != r.system {
				return errors.New("database system identifier changed")
			}
			if addr/segmentSize != r.base/segmentSize+1 {
				return errors.New("nonconsecutive segment")
			}
		}
		r.base, r.system = addr, id
	}
	if addr != r.base+uint64(at) {
		return errors.New("incorrect page address")
	}
	r.timeline = tli
	if r.verify {
		if flags&8 != 0 {
			return errors.New("overwrite continuation requires recovery history")
		}
		return r.records(p, addr, int(rem))
	}
	r.rows = fmt.Appendf(r.rows, "page=%d addr=%X/%08X magic=D118 flags=%04X tli=%d rem=%d", at/pageSize, addr>>32, uint32(addr), flags, tli, rem)
	if at == 0 {
		r.rows = fmt.Appendf(r.rows, " header=40 sysid=%d segment=%d block=%d\n", r.system, segmentSize, pageSize)
	} else {
		r.rows = append(r.rows, " header=24\n"...)
	}
	return nil
}
