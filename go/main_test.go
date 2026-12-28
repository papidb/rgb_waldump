package main

import (
	"os"
	"strings"
	"testing"
)

func TestLSN(t *testing.T) {
	for n, want := range map[uint64]string{0: "0/00000000", 0xab00000001: "AB/00000001", ^uint64(0): "FFFFFFFF/FFFFFFFF"} {
		if got := string(appendLSN(nil, n)); got != want {
			t.Fatalf("%s != %s", got, want)
		}
	}
}

func TestImage(t *testing.T) {
	b := []byte{0, 0x10, 0, 0, 2, 0, 24, 0, 5, 8, 0}
	for _, n := range []uint32{1663, 5, 12, 123} {
		b = le.AppendUint32(b, n)
	}
	b = append(b, 255, 3, 0, 0, 0, 0, 0)
	var change heapChange
	if err := change.decode(0, b); err != nil || change.block != 123 {
		t.Fatalf("%v %v", change, err)
	}
	for n := 0; n < len(b); n++ {
		if new(heapChange).decode(0, b[:n]) == nil {
			t.Fatalf("accepted prefix %d", n)
		}
	}
	b[8] = 13
	if new(heapChange).decode(0, b) == nil {
		t.Fatal("accepted multiple compression flags")
	}
}

// A single scan of the small training fixture is too short for CPU sampling.
// Repeat it in the test binary so the CLI never links the profiler.
func TestTrain(t *testing.T) {
	dir := os.Getenv("GWAL_TRAIN")
	if dir == "" {
		t.Skip("PGO training only")
	}
	var segments [][]byte
	for _, key := range []string{"full", "switched"} {
		name, err := os.ReadFile(dir + "/" + key)
		if err != nil {
			t.Fatal(err)
		}
		data, err := os.ReadFile(dir + "/" + strings.TrimSpace(string(name)))
		if err != nil || len(data) != segmentSize {
			t.Fatalf("training segment %s: %d bytes, error %v", key, len(data), err)
		}
		segments = append(segments, data)
	}
	// Profile decoding and formatting without macOS syscall sampling bias.
	for range 500 {
		r := reader{verify: true, printRows: true}
		for _, data := range segments {
			r.switched, r.zeroTail = false, false
			for at := 0; at < segmentSize; at += pageSize {
				if at%(8*pageSize) == 0 {
					r.rows = r.rows[:0]
				}
				if err := r.page(data[at:at+pageSize], at); err != nil {
					t.Fatal(err)
				}
			}
		}
		if r.remaining != 0 || r.count == 0 {
			t.Fatal("incomplete training records")
		}
	}
}
