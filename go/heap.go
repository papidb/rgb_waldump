package main

import (
	"errors"
	"fmt"
	"strconv"
)

type heapChange struct {
	op         string
	rel        [3]uint32
	block, old uint32
	hasOld     bool
}

func (c *heapChange) appendTo(b []byte) []byte {
	b = append(append(b, " op="...), c.op...)
	b = append(b, " rel="...)
	for i, n := range c.rel {
		if i > 0 {
			b = append(b, '/')
		}
		b = strconv.AppendUint(b, uint64(n), 10)
	}
	b = strconv.AppendUint(append(b, " blk="...), uint64(c.block), 10)
	if c.hasOld {
		b = strconv.AppendUint(append(b, " old_blk="...), uint64(c.old), 10)
	}
	return b
}

var shortHeap = errors.New("truncated heap fragment header")

// XLogRecordBlockImageHeader has no trailing alignment padding.
func imageHeader(p []byte) (size, used int, err error) {
	if len(p) < 5 {
		return 0, 0, shortHeap
	}
	size, offset, flags := int(le.Uint16(p)), int(le.Uint16(p[2:])), p[4]
	used = 5
	codec, hole := flags&0x1c, flags&1 != 0
	if size == 0 || size > pageSize || flags > 31 || (codec != 0 && (codec&(codec-1) != 0 || size == pageSize)) {
		return 0, 0, errors.New("invalid heap image length or flags")
	}
	gap := pageSize - size
	if codec != 0 {
		gap = 0
		if hole {
			if len(p) < 7 {
				return 0, 0, shortHeap
			}
			gap = int(le.Uint16(p[5:]))
			used = 7
		}
	}
	if hole != (offset != 0) || hole != (gap != 0) || offset+gap > pageSize {
		return 0, 0, errors.New("invalid heap image hole")
	}
	return size, used, nil
}

// As in DecodeXLogRecord, the payloads follow all the packed fragment headers.
func (c *heapChange) decode(info byte, p []byte) error {
	switch info & 0xf0 {
	case 0:
		c.op = "INSERT"
	case 0x80:
		c.op = "INSERT+INIT"
	case 0x10:
		c.op = "DELETE"
	case 0x20:
		c.op = "UPDATE"
	case 0xa0:
		c.op = "UPDATE+INIT"
	case 0x40:
		c.op = "HOT_UPDATE"
	case 0xc0:
		c.op = "HOT_UPDATE+INIT"
	default:
		return nil
	}
	update := info&0x70 == 0x20 || info&0x70 == 0x40
	var next byte
	var payload, mainSize uint64
headers:
	for uint64(len(p)) > payload {
		id := p[0]
		p = p[1:]
		switch id {
		case 255:
			if len(p) < 1 {
				return shortHeap
			}
			mainSize = uint64(p[0])
			p = p[1:]
			break headers
		case 254:
			if len(p) < 4 {
				return shortHeap
			}
			mainSize = uint64(le.Uint32(p))
			p = p[4:]
			break headers
		case 253, 252:
			n := 2
			if id == 252 {
				n = 4
			}
			if len(p) < n {
				return shortHeap
			}
			p = p[n:]
			continue
		}
		if id < next || id > 3 || (!update && id > 1) || (next == 0 && id != 0) {
			return fmt.Errorf("unexpected heap block reference #%d", id)
		}
		next = id + 1
		if len(p) < 3 {
			return shortHeap
		}
		flags, data := p[0], le.Uint16(p[1:])
		p = p[3:]
		if (flags&0x20 != 0) != (data != 0) {
			return errors.New("invalid heap block data length")
		}
		payload += uint64(data)
		if flags&0x10 != 0 {
			size, used, err := imageHeader(p)
			if err != nil {
				return err
			}
			p = p[used:]
			payload += uint64(size)
		}
		if flags&0x80 == 0 {
			if len(p) < 12 {
				return shortHeap
			}
			rel := [3]uint32{le.Uint32(p), le.Uint32(p[4:]), le.Uint32(p[8:])}
			if id != 0 && rel != c.rel {
				return errors.New("heap relation changed within record")
			}
			c.rel = rel
			p = p[12:]
		} else if id == 0 {
			return errors.New("heap SAME_REL without previous relation")
		}
		if len(p) < 4 {
			return shortHeap
		}
		block := le.Uint32(p)
		p = p[4:]
		// Block 0 is the destination; UPDATE can also name the source in block 1.
		// Other references belong to the visibility map.
		fork := byte(2)
		if id == 0 || (update && id == 1) {
			fork = 0
		}
		if flags&15 != fork || block == 0xffffffff {
			return errors.New("invalid heap fork or block")
		}
		if id == 0 {
			c.block = block
		}
		if update && id == 1 {
			c.old, c.hasOld = block, true
		}
	}
	minimum := uint64(3)
	if update {
		minimum = 14
	} else if info&0x70 == 0x10 {
		minimum = 8
	}
	if next == 0 || mainSize < minimum || payload+mainSize != uint64(len(p)) {
		return errors.New("missing heap block or invalid heap payload length")
	}
	return nil
}
