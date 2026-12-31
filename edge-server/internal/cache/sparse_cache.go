package cache

import (
	"container/list"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"tgmedia-edge/internal/mp4"
)

// ChunkFetcher fetches a single aligned chunk [offset, offset+limit) from upstream (Telegram DC).
type ChunkFetcher interface {
	FetchChunk(ctx context.Context, offset int64, limit int) ([]byte, error)
}

type MediaMeta struct {
	Key            string           `json:"key"`
	TotalSize      int64            `json:"total_size"`
	ChunkSize      int              `json:"chunk_size"`
	MimeType       string           `json:"mime_type"`
	FileName       string           `json:"file_name"`
	Layout         mp4.LayoutStatus `json:"layout"`
	FastStartReady bool             `json:"faststart_ready"`
	FastStartSize  int64            `json:"faststart_size"`
	BitmapB64      string           `json:"bitmap_b64"`
	CreatedUnix    int64            `json:"created_unix"`
	LastAccessUnix int64            `json:"last_access_unix"`
}

type Stats struct {
	DiskUsedBytes  int64  `json:"disk_used_bytes"`
	DiskMaxBytes   int64  `json:"disk_max_bytes"`
	RAMUsedBytes   int64  `json:"ram_used_bytes"`
	RAMMaxBytes    int64  `json:"ram_max_bytes"`
	CachedEntries  int    `json:"cached_entries"`
	ActiveEntries  int    `json:"active_entries"`
	RAMHits        uint64 `json:"ram_hits"`
	DiskHits       uint64 `json:"disk_hits"`
	UpstreamMisses uint64 `json:"upstream_misses"`
}

// ramLRU stores hot video chunks in RAM (L3-RAM slab) for zero-syscall reads.
type ramLRU struct {
	mu       sync.Mutex
	maxBytes int64
	curBytes int64
	ll       *list.List
	items    map[string]*list.Element
}

type ramItem struct {
	key  string
	data []byte
}

func newRAMLRU(maxBytes int64) *ramLRU {
	return &ramLRU{
		maxBytes: maxBytes,
		ll:       list.New(),
		items:    make(map[string]*list.Element),
	}
}

func (r *ramLRU) Get(key string) ([]byte, bool) {
	if r.maxBytes <= 0 {
		return nil, false
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if el, ok := r.items[key]; ok {
		r.ll.MoveToFront(el)
		return el.Value.(*ramItem).data, true
	}
	return nil, false
}

func (r *ramLRU) Put(key string, data []byte) {
	if r.maxBytes <= 0 || int64(len(data)) > r.maxBytes {
		return
	}
	cp := make([]byte, len(data))
	copy(cp, data)

	r.mu.Lock()
	defer r.mu.Unlock()
	if el, ok := r.items[key]; ok {
		old := el.Value.(*ramItem)
		r.curBytes -= int64(len(old.data))
		old.data = cp
		r.curBytes += int64(len(cp))
		r.ll.MoveToFront(el)
	} else {
		el = r.ll.PushFront(&ramItem{key: key, data: cp})
		r.items[key] = el
		r.curBytes += int64(len(cp))
	}
	for r.curBytes > r.maxBytes && r.ll.Len() > 0 {
		back := r.ll.Back()
		it := back.Value.(*ramItem)
		r.ll.Remove(back)
		delete(r.items, it.key)
		r.curBytes -= int64(len(it.data))
	}
}

func (r *ramLRU) UsedBytes() int64 {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.curBytes
}

// Manager manages all cached sparse video files on SSD + RAM slab + LRU eviction.
type Manager struct {
	rootDir              string
	maxDiskBytes         int64
	ttl                  time.Duration
	defaultChunkSize     int
	workersPerVideo      int
	lookaheadBytes       int64
	enableFastStartRemux bool
	ffmpegPath           string

	ram *ramLRU

	mu      sync.Mutex
	entries map[string]*Entry

	ramHits        atomic.Uint64
	diskHits       atomic.Uint64
	upstreamMisses atomic.Uint64
}

func NewManager(
	rootDir string,
	maxDiskBytes int64,
	ramBytes int64,
	ttl time.Duration,
	chunkSize int,
	workersPerVideo int,
	lookaheadBytes int64,
	enableFastStartRemux bool,
	ffmpegPath string,
) (*Manager, error) {
	if err := os.MkdirAll(rootDir, 0o755); err != nil {
		return nil, err
	}
	m := &Manager{
		rootDir:              rootDir,
		maxDiskBytes:         maxDiskBytes,
		ttl:                  ttl,
		defaultChunkSize:     chunkSize,
		workersPerVideo:      workersPerVideo,
		lookaheadBytes:       lookaheadBytes,
		enableFastStartRemux: enableFastStartRemux,
		ffmpegPath:           ffmpegPath,
		ram:                  newRAMLRU(ramBytes),
		entries:              make(map[string]*Entry),
	}
	return m, nil
}

func KeyHash(key string) string {
	sum := sha256.Sum256([]byte(key))
	return hex.EncodeToString(sum[:16])
}

func (m *Manager) entryDir(key string) string {
	h := KeyHash(key)
	return filepath.Join(m.rootDir, h[:2], h)
}

func (m *Manager) GetOrCreate(key string, totalSize int64, mimeType, fileName string, fetcher ChunkFetcher) (*Entry, error) {
	if totalSize <= 0 {
		return nil, fmt.Errorf("invalid totalSize %d for %s", totalSize, key)
	}
	m.mu.Lock()
	defer m.mu.Unlock()

	if e, ok := m.entries[key]; ok {
		e.UpdateFetcher(fetcher)
		e.Touch()
		return e, nil
	}

	dir := m.entryDir(key)
	e, err := openOrCreateEntry(m, dir, key, totalSize, m.defaultChunkSize, mimeType, fileName, fetcher)
	if err != nil {
		return nil, err
	}
	m.entries[key] = e
	return e, nil
}

func (m *Manager) GetExisting(key string) *Entry {
	m.mu.Lock()
	defer m.mu.Unlock()
	if e, ok := m.entries[key]; ok {
		e.Touch()
		return e
	}
	return nil
}

func (m *Manager) Stats() Stats {
	m.mu.Lock()
	active := len(m.entries)
	m.mu.Unlock()

	diskUsed, count := m.scanDiskUsage()
	return Stats{
		DiskUsedBytes:  diskUsed,
		DiskMaxBytes:   m.maxDiskBytes,
		RAMUsedBytes:   m.ram.UsedBytes(),
		RAMMaxBytes:    m.ram.maxBytes,
		CachedEntries:  count,
		ActiveEntries:  active,
		RAMHits:        m.ramHits.Load(),
		DiskHits:       m.diskHits.Load(),
		UpstreamMisses: m.upstreamMisses.Load(),
	}
}

func (m *Manager) StartEvictionLoop(ctx context.Context) {
	ticker := time.NewTicker(5 * time.Minute)
	go func() {
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				m.EvictIfNeeded()
			}
		}
	}()
}

type diskEntryInfo struct {
	dir        string
	key        string
	size       int64
	lastAccess int64
}

func (m *Manager) scanDiskUsage() (int64, int) {
	entries := m.listDiskEntries()
	var total int64
	for _, it := range entries {
		total += it.size
	}
	return total, len(entries)
}

func (m *Manager) listDiskEntries() []diskEntryInfo {
	var out []diskEntryInfo
	buckets, err := os.ReadDir(m.rootDir)
	if err != nil {
		return out
	}
	for _, b := range buckets {
		if !b.IsDir() {
			continue
		}
		bPath := filepath.Join(m.rootDir, b.Name())
		subs, err := os.ReadDir(bPath)
		if err != nil {
			continue
		}
		for _, sub := range subs {
			if !sub.IsDir() {
				continue
			}
			dir := filepath.Join(bPath, sub.Name())
			metaPath := filepath.Join(dir, "meta.json")
			var meta MediaMeta
			raw, err := os.ReadFile(metaPath)
			if err == nil {
				_ = json.Unmarshal(raw, &meta)
			}
			var sz int64
			if fi, err := os.Stat(filepath.Join(dir, "data.bin")); err == nil {
				if st, ok := fi.Sys().(*syscall.Stat_t); ok && st.Blocks > 0 {
					sz += st.Blocks * 512
				} else {
					sz += fi.Size()
				}
			}
			if fi, err := os.Stat(filepath.Join(dir, "faststart.mp4")); err == nil {
				if st, ok := fi.Sys().(*syscall.Stat_t); ok && st.Blocks > 0 {
					sz += st.Blocks * 512
				} else {
					sz += fi.Size()
				}
			}
			last := meta.LastAccessUnix
			if last == 0 {
				if fi, err := os.Stat(dir); err == nil {
					last = fi.ModTime().Unix()
				}
			}
			out = append(out, diskEntryInfo{
				dir:        dir,
				key:        meta.Key,
				size:       sz,
				lastAccess: last,
			})
		}
	}
	return out
}

func (m *Manager) EvictIfNeeded() {
	entries := m.listDiskEntries()
	now := time.Now().Unix()
	ttlSec := int64(m.ttl.Seconds())

	sort.Slice(entries, func(i, j int) bool {
		return entries[i].lastAccess < entries[j].lastAccess
	})

	var total int64
	for _, e := range entries {
		total += e.size
	}

	for _, e := range entries {
		expired := ttlSec > 0 && (now-e.lastAccess) > ttlSec
		overQuota := m.maxDiskBytes > 0 && total > m.maxDiskBytes
		if !expired && !overQuota {
			break
		}
		m.mu.Lock()
		active, isActive := m.entries[e.key]
		if isActive && active.ActiveReaders() > 0 {
			m.mu.Unlock()
			continue
		}
		if isActive {
			active.Close()
			delete(m.entries, e.key)
		}
		m.mu.Unlock()

		_ = os.RemoveAll(e.dir)
		total -= e.size
	}
}

// Entry represents a single video stored as a sparse file + chunk bitmap.
type Entry struct {
	mgr       *Manager
	dir       string
	dataPath  string
	fastPath  string
	metaPath  string
	chunkSize int
	numChunks int

	mu               sync.Mutex
	meta             MediaMeta
	bitmap           []byte
	file             *os.File
	fetcher          ChunkFetcher
	inflight         map[int]*inflightChunk
	dirtyMeta        bool
	remuxing         bool
	tailPrefetched   bool
	closed           bool
	seekCancel       context.CancelFunc
	lookaheadGen     uint64
	lookaheadStart   int64
	lookaheadEnd     int64
	lookaheadRunning bool
	readers          atomic.Int64
	lastPersist      time.Time
}

type inflightChunk struct {
	done chan struct{}
	data []byte
	err  error
}

func openOrCreateEntry(
	mgr *Manager,
	dir, key string,
	totalSize int64,
	chunkSize int,
	mimeType, fileName string,
	fetcher ChunkFetcher,
) (*Entry, error) {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, err
	}
	dataPath := filepath.Join(dir, "data.bin")
	fastPath := filepath.Join(dir, "faststart.mp4")
	metaPath := filepath.Join(dir, "meta.json")

	var meta MediaMeta
	var bitmap []byte

	if raw, err := os.ReadFile(metaPath); err == nil {
		if err := json.Unmarshal(raw, &meta); err == nil && meta.TotalSize == totalSize && meta.ChunkSize > 0 {
			chunkSize = meta.ChunkSize
			if b, err := base64.StdEncoding.DecodeString(meta.BitmapB64); err == nil {
				bitmap = b
			}
		}
	}

	numChunks := int((totalSize + int64(chunkSize) - 1) / int64(chunkSize))
	bitmapBytes := (numChunks + 7) / 8
	if len(bitmap) != bitmapBytes {
		bitmap = make([]byte, bitmapBytes)
		meta = MediaMeta{
			Key:            key,
			TotalSize:      totalSize,
			ChunkSize:      chunkSize,
			MimeType:       mimeType,
			FileName:       fileName,
			Layout:         mp4.LayoutUnknown,
			CreatedUnix:    time.Now().Unix(),
			LastAccessUnix: time.Now().Unix(),
		}
	} else {
		if mimeType != "" && meta.MimeType == "" {
			meta.MimeType = mimeType
		}
		if fileName != "" && meta.FileName == "" {
			meta.FileName = fileName
		}
		meta.LastAccessUnix = time.Now().Unix()
	}

	f, err := os.OpenFile(dataPath, os.O_CREATE|os.O_RDWR, 0o644)
	if err != nil {
		return nil, err
	}
	if fi, err := f.Stat(); err != nil || fi.Size() != totalSize {
		if err := f.Truncate(totalSize); err != nil {
			_ = f.Close()
			return nil, err
		}
	}

	// Verify faststart file still exists if marked ready
	if meta.FastStartReady {
		if fi, err := os.Stat(fastPath); err != nil || fi.Size() == 0 {
			meta.FastStartReady = false
			meta.FastStartSize = 0
		} else {
			meta.FastStartSize = fi.Size()
		}
	}

	e := &Entry{
		mgr:         mgr,
		dir:         dir,
		dataPath:    dataPath,
		fastPath:    fastPath,
		metaPath:    metaPath,
		chunkSize:   chunkSize,
		numChunks:   numChunks,
		meta:        meta,
		bitmap:      bitmap,
		file:        f,
		fetcher:     fetcher,
		inflight:    make(map[int]*inflightChunk),
		lastPersist: time.Now(),
	}
	e.persistMetaLocked()
	return e, nil
}

func (e *Entry) UpdateFetcher(f ChunkFetcher) {
	if f == nil {
		return
	}
	e.mu.Lock()
	e.fetcher = f
	e.mu.Unlock()
}

func (e *Entry) Touch() {
	e.mu.Lock()
	e.meta.LastAccessUnix = time.Now().Unix()
	e.mu.Unlock()
}

func (e *Entry) ActiveReaders() int64 {
	return e.readers.Load()
}

func (e *Entry) BeginRead() { e.readers.Add(1) }
func (e *Entry) EndRead()   { e.readers.Add(-1) }

func (e *Entry) Meta() MediaMeta {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.meta
}

func (e *Entry) FastStartPath() (string, int64, bool) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.meta.FastStartReady && e.meta.FastStartSize > 0 {
		return e.fastPath, e.meta.FastStartSize, true
	}
	return "", 0, false
}

func (e *Entry) hasChunkLocked(idx int) bool {
	if idx < 0 || idx >= e.numChunks {
		return false
	}
	return (e.bitmap[idx/8] & (1 << uint(idx%8))) != 0
}

func (e *Entry) setChunkLocked(idx int) {
	e.bitmap[idx/8] |= 1 << uint(idx%8)
	e.dirtyMeta = true
}

func (e *Entry) IsComplete() bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.isCompleteLocked()
}

func (e *Entry) isCompleteLocked() bool {
	for i := 0; i < e.numChunks; i++ {
		if !e.hasChunkLocked(i) {
			return false
		}
	}
	return true
}

func (e *Entry) CachedPercent() float64 {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.numChunks == 0 {
		return 0
	}
	done := 0
	for i := 0; i < e.numChunks; i++ {
		if e.hasChunkLocked(i) {
			done++
		}
	}
	return float64(done) * 100.0 / float64(e.numChunks)
}

func (e *Entry) chunkBounds(idx int) (int64, int) {
	off := int64(idx) * int64(e.chunkSize)
	rem := e.meta.TotalSize - off
	if rem > int64(e.chunkSize) {
		rem = int64(e.chunkSize)
	}
	return off, int(rem)
}

func (e *Entry) ramKey(idx int) string {
	return fmt.Sprintf("%s#%d", e.meta.Key, idx)
}

// PreemptSeek cancels background lookahead from an old playhead immediately.
// If targetOffset >= 0, launches a single bounded cancellable lookahead from targetOffset.
func (e *Entry) PreemptSeek(targetOffset int64) {
	e.mu.Lock()
	if e.seekCancel != nil {
		e.seekCancel()
		e.seekCancel = nil
	}
	e.lookaheadRunning = false
	if targetOffset < 0 || targetOffset >= e.meta.TotalSize {
		e.lookaheadStart = 0
		e.lookaheadEnd = 0
		e.mu.Unlock()
		return
	}
	e.lookaheadGen++
	gen := e.lookaheadGen
	ctx, cancel := context.WithCancel(context.Background())
	e.seekCancel = cancel
	e.lookaheadStart = targetOffset
	e.lookaheadEnd = targetOffset + e.mgr.lookaheadBytes
	e.lookaheadRunning = true
	e.mu.Unlock()

	go func() {
		defer e.markLookaheadDone(gen)
		e.prefetchRangeInternal(ctx, targetOffset, e.mgr.lookaheadBytes, 3)
	}()
}

func (e *Entry) markLookaheadDone(gen uint64) {
	e.mu.Lock()
	if e.lookaheadGen == gen {
		e.lookaheadRunning = false
	}
	e.mu.Unlock()
}

// ReadAt ensures all bytes in [offset, offset+len(p)) are fetched (using RAM -> Disk -> MTProto)
// and triggers bounded, cancellable lookahead ahead of the playhead without starving demand reads.
func (e *Entry) ReadAt(ctx context.Context, p []byte, offset int64) (int, error) {
	if offset >= e.meta.TotalSize {
		return 0, io.EOF
	}
	maxRead := int64(len(p))
	if offset+maxRead > e.meta.TotalSize {
		maxRead = e.meta.TotalSize - offset
	}
	if maxRead <= 0 {
		return 0, io.EOF
	}

	written := 0
	cur := offset
	end := offset + maxRead

	for cur < end {
		idx := int(cur / int64(e.chunkSize))
		chunkOff := int(cur % int64(e.chunkSize))
		chunkData, err := e.getChunk(ctx, idx, false)
		if err != nil {
			if written > 0 {
				return written, nil
			}
			return 0, err
		}
		if chunkOff >= len(chunkData) {
			break
		}
		n := copy(p[written:], chunkData[chunkOff:])
		written += n
		cur += int64(n)
	}

	// Only schedule bounded lookahead AFTER serving the demand slice (never starve the current read!)
	// Skip lookahead for tiny 2-byte AVPlayer range probes.
	if maxRead > 4096 {
		e.triggerLookahead(end)
	}

	if written == 0 {
		return 0, io.EOF
	}
	return written, nil
}

func (e *Entry) triggerLookahead(fromOffset int64) {
	if fromOffset >= e.meta.TotalSize {
		return
	}
	window := e.mgr.lookaheadBytes
	if window < int64(e.chunkSize)*4 {
		window = int64(e.chunkSize) * 4
	}
	margin := int64(e.chunkSize) * 6 // 3 MiB

	e.mu.Lock()
	// Already have an active lookahead comfortably covering fromOffset -> do NOT spawn redundant goroutines!
	if e.lookaheadRunning && fromOffset >= e.lookaheadStart-margin && fromOffset+margin <= e.lookaheadEnd {
		e.mu.Unlock()
		return
	}
	// If playhead jumped far away (seek!) or old lookahead finished, cancel old and start ONE bounded session
	if e.seekCancel != nil {
		e.seekCancel()
		e.seekCancel = nil
	}
	e.lookaheadGen++
	gen := e.lookaheadGen
	ctx, cancel := context.WithCancel(context.Background())
	e.seekCancel = cancel
	e.lookaheadStart = fromOffset
	e.lookaheadEnd = fromOffset + window
	e.lookaheadRunning = true
	e.mu.Unlock()

	// Use at most 3 workers for background lookahead so foreground demand reads always have free pool connections!
	go func() {
		defer e.markLookaheadDone(gen)
		e.prefetchRangeInternal(ctx, fromOffset, window, 3)
	}()
}

// PrefetchRange fetches [offset, offset+length) concurrently using up to WorkersPerVideo workers.
func (e *Entry) PrefetchRange(ctx context.Context, offset, length int64) {
	e.prefetchRangeInternal(ctx, offset, length, e.mgr.workersPerVideo)
}

func (e *Entry) prefetchRangeInternal(ctx context.Context, offset, length int64, maxWorkers int) {
	if length <= 0 || offset >= e.meta.TotalSize {
		return
	}
	if offset < 0 {
		offset = 0
	}
	end := offset + length
	if end > e.meta.TotalSize {
		end = e.meta.TotalSize
	}

	startIdx := int(offset / int64(e.chunkSize))
	endIdx := int((end - 1) / int64(e.chunkSize))

	var missing []int
	e.mu.Lock()
	for idx := startIdx; idx <= endIdx && idx < e.numChunks; idx++ {
		if !e.hasChunkLocked(idx) && e.inflight[idx] == nil {
			missing = append(missing, idx)
		}
	}
	e.mu.Unlock()
	if len(missing) == 0 {
		return
	}

	workers := maxWorkers
	if workers > len(missing) {
		workers = len(missing)
	}
	if workers < 1 {
		workers = 1
	}

	jobs := make(chan int, len(missing))
	for _, idx := range missing {
		jobs <- idx
	}
	close(jobs)

	var wg sync.WaitGroup
	wg.Add(workers)
	for w := 0; w < workers; w++ {
		go func() {
			defer wg.Done()
			for idx := range jobs {
				if ctx.Err() != nil {
					return
				}
				_, _ = e.getChunk(ctx, idx, true)
			}
		}()
	}
	wg.Wait()
}

// PrefetchSmartHead fetches the first headBytes, inspects MP4 layout, and if moov is at the tail,
// immediately fetches the tail 4 MiB too so AVPlayer can parse metadata without stalling.
func (e *Entry) PrefetchSmartHead(ctx context.Context, headBytes, fullMaxBytes int64) {
	if e.meta.TotalSize <= fullMaxBytes {
		e.prefetchRangeInternal(ctx, 0, e.meta.TotalSize, 3)
		return
	}
	if _, err := e.getChunk(ctx, 0, true); err != nil {
		return
	}
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		e.prefetchRangeInternal(ctx, int64(e.chunkSize), headBytes-int64(e.chunkSize), 2)
	}()
	if e.Meta().Layout == mp4.LayoutTailMoov {
		tailBytes := int64(4 * 1024 * 1024)
		tailStart := e.meta.TotalSize - tailBytes
		if tailStart < 0 {
			tailStart = 0
		}
		wg.Add(1)
		go func() {
			defer wg.Done()
			e.prefetchRangeInternal(ctx, tailStart, tailBytes, 2)
		}()
	}
	wg.Wait()
}

func (e *Entry) getChunk(ctx context.Context, idx int, isBackground bool) ([]byte, error) {
	if idx < 0 || idx >= e.numChunks {
		return nil, io.EOF
	}
	rKey := e.ramKey(idx)

	for retries := 0; retries < 3; retries++ {
		// 1. Check L3-RAM hot slab first (0 disk syscall)
		if data, ok := e.mgr.ram.Get(rKey); ok {
			e.mgr.ramHits.Add(1)
			return data, nil
		}

		e.mu.Lock()
		if e.closed {
			e.mu.Unlock()
			return nil, errors.New("cache entry closed")
		}

		// 2. Check SSD sparse file bitmap
		if e.hasChunkLocked(idx) {
			off, sz := e.chunkBounds(idx)
			f := e.file
			e.mu.Unlock()

			buf := make([]byte, sz)
			n, err := f.ReadAt(buf, off)
			if err != nil && !errors.Is(err, io.EOF) {
				return nil, err
			}
			buf = buf[:n]
			e.mgr.ram.Put(rKey, buf)
			e.mgr.diskHits.Add(1)
			return buf, nil
		}

		// 3. Coalesce concurrent requests for the same chunk
		if inf, ok := e.inflight[idx]; ok {
			e.mu.Unlock()
			select {
			case <-inf.done:
				// If a coalesced background prefetch was canceled by a seek, foreground demand readers retry immediately!
				if !isBackground && errors.Is(inf.err, context.Canceled) && ctx.Err() == nil {
					continue
				}
				return inf.data, inf.err
			case <-ctx.Done():
				return nil, ctx.Err()
			}
		}

		fetcher := e.fetcher
		if fetcher == nil {
			e.mu.Unlock()
			return nil, errors.New("no upstream fetcher configured for missing chunk")
		}

		inf := &inflightChunk{done: make(chan struct{})}
		e.inflight[idx] = inf
		e.mu.Unlock()

		e.mgr.upstreamMisses.Add(1)
		off, sz := e.chunkBounds(idx)

		// Background prefetch/lookahead respects caller ctx immediately so seeks cancel stale RPCs;
		// foreground demand reads get a focused 20s timeout.
		var fetchCtx context.Context
		var cancel context.CancelFunc
		if isBackground {
			fetchCtx, cancel = context.WithTimeout(ctx, 20*time.Second)
		} else {
			fetchCtx, cancel = context.WithTimeout(context.Background(), 20*time.Second)
		}
		data, err := fetcher.FetchChunk(fetchCtx, off, sz)
		cancel()

		if err == nil && len(data) > sz {
			data = data[:sz]
		}

		e.mu.Lock()
		delete(e.inflight, idx)
		if err == nil && !e.closed {
			if _, werr := e.file.WriteAt(data, off); werr != nil {
				err = werr
			} else {
				e.setChunkLocked(idx)
				e.meta.LastAccessUnix = time.Now().Unix()
				if idx == 0 && e.meta.Layout == mp4.LayoutUnknown {
					e.meta.Layout = mp4.InspectHeader(data)
				}
				// Zero-delay tail_moov speculative push: the instant chunk 0 reveals mdat-before-moov,
				// pull the tail 2-6 MiB into VPS RAM in parallel so AVPlayer's tail probe hits RAM in 0ms!
				if idx == 0 && e.meta.Layout == mp4.LayoutTailMoov && !e.tailPrefetched {
					e.tailPrefetched = true
					tailBytes := int64(2 * 1024 * 1024)
					if e.meta.TotalSize > 256*1024*1024 {
						tailBytes = 6 * 1024 * 1024
					}
					tailStart := e.meta.TotalSize - tailBytes
					if tailStart < int64(e.chunkSize) {
						tailStart = int64(e.chunkSize)
					}
					if tailStart < e.meta.TotalSize {
						go func(start, length int64) {
							tCtx, tCancel := context.WithTimeout(context.Background(), 25*time.Second)
							defer tCancel()
							e.prefetchRangeInternal(tCtx, start, length, 3)
						}(tailStart, e.meta.TotalSize-tailStart)
					}
				}
				complete := e.isCompleteLocked()
				if complete || time.Since(e.lastPersist) > 2*time.Second {
					e.persistMetaLocked()
				}
				if complete && e.mgr.enableFastStartRemux && !e.meta.FastStartReady && !e.remuxing &&
					mp4.NeedsRemuxForAVPlayer(e.meta.MimeType, e.meta.FileName, e.meta.Layout) {
					e.remuxing = true
					go e.runBackgroundRemux()
				}
			}
		}
		inf.data = data
		inf.err = err
		close(inf.done)
		e.mu.Unlock()

		if err == nil {
			e.mgr.ram.Put(rKey, data)
		}
		return data, err
	}
	return nil, errors.New("chunk fetch retry exhausted")
}

func (e *Entry) runBackgroundRemux() {
	ctx, cancel := context.WithTimeout(context.Background(), 120*time.Second)
	defer cancel()

	// Ensure all writes are flushed before ffmpeg reads data.bin
	e.mu.Lock()
	if e.file != nil {
		_ = e.file.Sync()
	}
	e.mu.Unlock()

	err := mp4.RemuxFastStart(ctx, e.mgr.ffmpegPath, e.dataPath, e.fastPath)

	e.mu.Lock()
	defer e.mu.Unlock()
	e.remuxing = false
	if err == nil {
		if fi, serr := os.Stat(e.fastPath); serr == nil && fi.Size() > 0 {
			e.meta.FastStartReady = true
			e.meta.FastStartSize = fi.Size()
			e.meta.Layout = mp4.LayoutFastStart
			e.persistMetaLocked()
		}
	}
}

func (e *Entry) persistMetaLocked() {
	e.meta.BitmapB64 = base64.StdEncoding.EncodeToString(e.bitmap)
	raw, err := json.Marshal(e.meta)
	if err != nil {
		return
	}
	tmp := e.metaPath + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o644); err == nil {
		_ = os.Rename(tmp, e.metaPath)
	}
	e.dirtyMeta = false
	e.lastPersist = time.Now()
}

func (e *Entry) Close() {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.closed {
		return
	}
	e.closed = true
	if e.seekCancel != nil {
		e.seekCancel()
	}
	if e.dirtyMeta {
		e.persistMetaLocked()
	}
	if e.file != nil {
		_ = e.file.Close()
		e.file = nil
	}
}
