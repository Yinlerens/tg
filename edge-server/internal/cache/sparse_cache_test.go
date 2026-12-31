package cache

import (
	"bytes"
	"context"
	"sync/atomic"
	"testing"
	"time"
)

type memUpstream struct {
	data  []byte
	calls atomic.Int64
	delay time.Duration
}

func (u *memUpstream) FetchChunk(ctx context.Context, offset int64, limit int) ([]byte, error) {
	u.calls.Add(1)
	if u.delay > 0 {
		select {
		case <-time.After(u.delay):
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	end := offset + int64(limit)
	if end > int64(len(u.data)) {
		end = int64(len(u.data))
	}
	out := make([]byte, end-offset)
	copy(out, u.data[offset:end])
	return out, nil
}

func TestSparseCacheCoalescingAndPersistence(t *testing.T) {
	dir := t.TempDir()
	const size = 2 * 1024 * 1024 // 2 MiB
	payload := make([]byte, size)
	for i := range payload {
		payload[i] = byte((i*31 + 7) & 0xff)
	}

	mgr, err := NewManager(dir, 100<<20, 4<<20, time.Hour, 256*1024, 4, 512*1024, false, "")
	if err != nil {
		t.Fatalf("NewManager: %v", err)
	}
	up := &memUpstream{data: payload, delay: 15 * time.Millisecond}
	entry, err := mgr.GetOrCreate("doc:5:999", size, "video/mp4", "test.mp4", up)
	if err != nil {
		t.Fatalf("GetOrCreate: %v", err)
	}

	// Verify tail read (e.g. moov seek) works out-of-order without fetching middle chunks
	tailBuf := make([]byte, 4096)
	n, err := entry.ReadAt(context.Background(), tailBuf, size-4096)
	if err != nil || n != 4096 {
		t.Fatalf("tail read failed: n=%d err=%v", n, err)
	}
	if !bytes.Equal(tailBuf, payload[size-4096:]) {
		t.Fatalf("tail bytes mismatch")
	}

	// Second read of exact same tail must hit RAM cache (0 extra upstream calls)
	callsBefore := up.calls.Load()
	n, err = entry.ReadAt(context.Background(), tailBuf, size-4096)
	if err != nil || n != 4096 {
		t.Fatalf("cached tail read failed: n=%d err=%v", n, err)
	}
	if up.calls.Load() != callsBefore {
		t.Fatalf("expected RAM cache hit without upstream fetch")
	}
	if mgr.Stats().RAMHits == 0 {
		t.Fatalf("expected RAMHits > 0")
	}

	// Read full file and verify integrity
	full := make([]byte, size)
	off := int64(0)
	for off < size {
		r, err := entry.ReadAt(context.Background(), full[off:minInt64(size, off+131072)], off)
		if err != nil {
			t.Fatalf("read at %d: %v", off, err)
		}
		off += int64(r)
	}
	if !bytes.Equal(full, payload) {
		t.Fatalf("full payload mismatch")
	}
	if !entry.IsComplete() {
		t.Fatalf("expected entry to be complete")
	}
	entry.Close()

	// Reopen manager from disk with nil fetcher -> must serve 100% from SSD cache!
	mgr2, err := NewManager(dir, 100<<20, 4<<20, time.Hour, 256*1024, 4, 512*1024, false, "")
	if err != nil {
		t.Fatalf("NewManager2: %v", err)
	}
	entry2, err := mgr2.GetOrCreate("doc:5:999", size, "video/mp4", "test.mp4", nil)
	if err != nil {
		t.Fatalf("reopen: %v", err)
	}
	if !entry2.IsComplete() {
		t.Fatalf("expected persisted entry to be complete")
	}
	checkBuf := make([]byte, 8192)
	if _, err := entry2.ReadAt(context.Background(), checkBuf, 100000); err != nil {
		t.Fatalf("disk hit read failed: %v", err)
	}
	if !bytes.Equal(checkBuf, payload[100000:108192]) {
		t.Fatalf("disk hit bytes mismatch")
	}
	if mgr2.Stats().DiskHits == 0 {
		t.Fatalf("expected DiskHits > 0")
	}
}

func minInt64(a, b int64) int64 {
	if a < b {
		return a
	}
	return b
}
