package mp4

import (
	"encoding/binary"
	"testing"
)

func makeBox(kind string, payloadSize uint32) []byte {
	total := 8 + payloadSize
	b := make([]byte, total)
	binary.BigEndian.PutUint32(b[0:4], total)
	copy(b[4:8], kind)
	return b
}

func TestInspectHeader(t *testing.T) {
	fast := append(makeBox("ftyp", 16), makeBox("moov", 32)...)
	fast = append(fast, makeBox("mdat", 64)...)
	if got := InspectHeader(fast); got != LayoutFastStart {
		t.Fatalf("expected LayoutFastStart, got %s", got)
	}

	tail := append(makeBox("ftyp", 16), makeBox("free", 8)...)
	tail = append(tail, makeBox("mdat", 1024)...)
	if got := InspectHeader(tail); got != LayoutTailMoov {
		t.Fatalf("expected LayoutTailMoov, got %s", got)
	}

	mkv := []byte{0x1A, 0x45, 0xDF, 0xA3, 0x9F, 0x42, 0x86, 0x81, 0x01, 0x42, 0xF7, 0x81}
	if got := InspectHeader(mkv); got != LayoutNonMP4 {
		t.Fatalf("expected LayoutNonMP4, got %s", got)
	}
}
