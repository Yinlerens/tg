package server

import (
	"context"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"tgmedia-edge/internal/cache"
	"tgmedia-edge/internal/config"
	"tgmedia-edge/internal/mp4"
	"tgmedia-edge/internal/telegram"
)

type Server struct {
	cfg       *config.Config
	cacheMgr  *cache.Manager
	tgSvc     *telegram.Service
	startTime time.Time

	prefetchMu         sync.Mutex
	prefetchCancel     context.CancelFunc
	prefetchSem        chan struct{}
	activeStreams       atomic.Int64
	lastStreamUnixNano atomic.Int64

	benchMu   sync.Mutex
	benchPath string
	benchSize int64
}

func New(cfg *config.Config, cacheMgr *cache.Manager, tgSvc *telegram.Service) *Server {
	maxConc := cfg.MaxConcurrentVideos
	if maxConc <= 0 {
		maxConc = 3
	}
	return &Server{
		cfg:         cfg,
		cacheMgr:    cacheMgr,
		tgSvc:       tgSvc,
		startTime:   time.Now(),
		prefetchSem: make(chan struct{}, maxConc),
	}
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", s.handleHealth)
	mux.HandleFunc("/api/v1/status", s.requireAuth(s.handleStatus))
	mux.HandleFunc("/api/v1/prefetch", s.requireAuth(s.handlePrefetch))
	mux.HandleFunc("/api/v1/seek", s.requireAuth(s.handleSeek))
	mux.HandleFunc("/api/v1/stream/doc/", s.requireAuth(s.handleStreamDoc))
	mux.HandleFunc("/api/v1/stream/msg/", s.requireAuth(s.handleStreamMsg))
	mux.HandleFunc("/api/v1/bench/video.mp4", s.requireAuth(s.handleBenchVideo))
	return mux
}

func (s *Server) requireAuth(next http.HandlerFunc) http.HandlerFunc {
	expected := []byte(s.cfg.AuthToken)
	return func(w http.ResponseWriter, r *http.Request) {
		token := ""
		if authHdr := r.Header.Get("Authorization"); strings.HasPrefix(authHdr, "Bearer ") {
			token = strings.TrimPrefix(authHdr, "Bearer ")
		} else if q := r.URL.Query().Get("token"); q != "" {
			token = q
		}
		if len(token) == 0 || subtle.ConstantTimeCompare([]byte(token), expected) != 1 {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		next(w, r)
	}
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"status":         "ok",
		"version":        "1.0.0",
		"uptime_seconds": int64(time.Since(s.startTime).Seconds()),
	})
}

func (s *Server) handleStatus(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"status":         "ok",
		"version":        "1.0.0",
		"uptime_seconds": int64(time.Since(s.startTime).Seconds()),
		"telegram":       s.tgSvc.Status(),
		"cache":          s.cacheMgr.Stats(),
		"config": map[string]any{
			"chunk_size":              s.cfg.ChunkSize,
			"workers_per_video":       s.cfg.WorkersPerVideo,
			"max_concurrent_videos":   s.cfg.MaxConcurrentVideos,
			"lookahead_bytes":         s.cfg.LookaheadBytes,
			"prefetch_head_bytes":     s.cfg.PrefetchHeadBytes,
			"prefetch_full_max_bytes": s.cfg.PrefetchFullMaxBytes,
			"faststart_remux":         s.cfg.EnableFastStartRemux,
		},
	})
}

// /api/v1/stream/doc/{dcID}/{docID}?access_hash=...&file_ref=<b64url>&size=...&mime=...&name=...
func (s *Server) handleStreamDoc(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/api/v1/stream/doc/"), "/")
	if len(parts) < 2 {
		http.Error(w, "expected /api/v1/stream/doc/{dcID}/{docID}", http.StatusBadRequest)
		return
	}
	dcID, err := strconv.Atoi(parts[0])
	if err != nil {
		http.Error(w, "invalid dcID", http.StatusBadRequest)
		return
	}
	docID, err := strconv.ParseInt(parts[1], 10, 64)
	if err != nil {
		http.Error(w, "invalid docID", http.StatusBadRequest)
		return
	}

	q := r.URL.Query()
	accessHash, _ := strconv.ParseInt(q.Get("access_hash"), 10, 64)
	size, _ := strconv.ParseInt(q.Get("size"), 10, 64)
	mimeType := q.Get("mime")
	if mimeType == "" {
		mimeType = "video/mp4"
	}
	fileName := q.Get("name")
	if fileName == "" {
		fileName = fmt.Sprintf("doc_%d_%d.mp4", dcID, docID)
	}
	var fileRef []byte
	if refB64 := q.Get("file_ref"); refB64 != "" {
		if b, err := base64.RawURLEncoding.DecodeString(refB64); err == nil {
			fileRef = b
		} else if b, err := base64.StdEncoding.DecodeString(refB64); err == nil {
			fileRef = b
		}
	}

	mediaKey := fmt.Sprintf("doc:%d:%d", dcID, docID)

	// Optional fallback resolution via chat_id + msg_id if size is missing or file_ref empty
	var desc telegram.DocumentDescriptor
	if size > 0 && accessHash != 0 {
		desc = telegram.DocumentDescriptor{
			DCID:          dcID,
			DocumentID:    docID,
			AccessHash:    accessHash,
			FileReference: fileRef,
			ThumbSize:     q.Get("thumb"),
			TotalSize:     size,
			MimeType:      mimeType,
			FileName:      fileName,
		}
	} else if existing := s.cacheMgr.GetExisting(mediaKey); existing != nil {
		meta := existing.Meta()
		desc = telegram.DocumentDescriptor{
			DCID:       dcID,
			DocumentID: docID,
			TotalSize:  meta.TotalSize,
			MimeType:   meta.MimeType,
			FileName:   meta.FileName,
		}
	} else {
		http.Error(w, "missing size/access_hash for uncached document", http.StatusBadRequest)
		return
	}

	fetcher := s.tgSvc.NewDocumentFetcher(desc)
	entry, err := s.cacheMgr.GetOrCreate(mediaKey, desc.TotalSize, desc.MimeType, desc.FileName, fetcher)
	if err != nil {
		http.Error(w, fmt.Sprintf("cache error: %v", err), http.StatusInternalServerError)
		return
	}

	s.serveEntryStream(w, r, entry, desc.MimeType)
}

// /api/v1/stream/msg/{chatID}/{msgID}
func (s *Server) handleStreamMsg(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/api/v1/stream/msg/"), "/")
	if len(parts) < 2 {
		http.Error(w, "expected /api/v1/stream/msg/{chatID}/{msgID}", http.StatusBadRequest)
		return
	}
	chatID, err := strconv.ParseInt(parts[0], 10, 64)
	if err != nil {
		http.Error(w, "invalid chatID", http.StatusBadRequest)
		return
	}
	msgID, err := strconv.Atoi(parts[1])
	if err != nil {
		http.Error(w, "invalid msgID", http.StatusBadRequest)
		return
	}

	desc, err := s.tgSvc.ResolveMessageDocument(r.Context(), chatID, msgID)
	if err != nil {
		http.Error(w, fmt.Sprintf("resolve message failed: %v", err), http.StatusBadGateway)
		return
	}
	mediaKey := fmt.Sprintf("doc:%d:%d", desc.DCID, desc.DocumentID)
	fetcher := s.tgSvc.NewDocumentFetcher(desc)
	entry, err := s.cacheMgr.GetOrCreate(mediaKey, desc.TotalSize, desc.MimeType, desc.FileName, fetcher)
	if err != nil {
		http.Error(w, fmt.Sprintf("cache error: %v", err), http.StatusInternalServerError)
		return
	}
	s.serveEntryStream(w, r, entry, desc.MimeType)
}

type PrefetchItem struct {
	ChatID     int64  `json:"chat_id,omitempty"`
	MsgID      int    `json:"msg_id,omitempty"`
	DCID       int    `json:"dc_id,omitempty"`
	DocID      int64  `json:"doc_id,omitempty"`
	AccessHash int64  `json:"access_hash,omitempty"`
	FileRefB64 string `json:"file_ref,omitempty"`
	Size       int64  `json:"size,omitempty"`
	MimeType   string `json:"mime,omitempty"`
	FileName   string `json:"name,omitempty"`
	Priority   int    `json:"priority,omitempty"`
}

type PrefetchRequest struct {
	ReplaceExisting bool           `json:"replace_existing"`
	Items           []PrefetchItem `json:"items"`
}

func (s *Server) cancelBackgroundPrefetch() {
	s.prefetchMu.Lock()
	if s.prefetchCancel != nil {
		s.prefetchCancel()
		s.prefetchCancel = nil
	}
	s.prefetchMu.Unlock()
}

func (s *Server) handlePrefetch(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	// Never let background channel scrolling prefetch steal Telegram DC bandwidth while a video is actively streaming!
	if s.activeStreams.Load() > 0 || time.Since(time.Unix(0, s.lastStreamUnixNano.Load())) < 3*time.Second {
		writeJSON(w, http.StatusAccepted, map[string]any{
			"status": "deferred_for_active_stream",
			"queued": 0,
		})
		return
	}
	var req PrefetchRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, 1<<20)).Decode(&req); err != nil {
		http.Error(w, "invalid json", http.StatusBadRequest)
		return
	}
	if len(req.Items) > 4 {
		req.Items = req.Items[:4] // keep channel prefetch focused on top upcoming videos
	}

	s.prefetchMu.Lock()
	if req.ReplaceExisting && s.prefetchCancel != nil {
		s.prefetchCancel()
	}
	ctx, cancel := context.WithCancel(context.Background())
	s.prefetchCancel = cancel
	s.prefetchMu.Unlock()

	queued := 0
	for _, it := range req.Items {
		item := it
		queued++
		go func() {
			select {
			case s.prefetchSem <- struct{}{}:
				defer func() { <-s.prefetchSem }()
			case <-ctx.Done():
				return
			}
			s.runPrefetchItem(ctx, item)
		}()
	}

	writeJSON(w, http.StatusAccepted, map[string]any{
		"status": "queued",
		"queued": queued,
	})
}

func (s *Server) runPrefetchItem(ctx context.Context, item PrefetchItem) {
	var desc telegram.DocumentDescriptor
	if item.DCID > 0 && item.DocID != 0 && item.AccessHash != 0 && item.Size > 0 {
		var ref []byte
		if item.FileRefB64 != "" {
			if b, err := base64.RawURLEncoding.DecodeString(item.FileRefB64); err == nil {
				ref = b
			} else if b, err := base64.StdEncoding.DecodeString(item.FileRefB64); err == nil {
				ref = b
			}
		}
		desc = telegram.DocumentDescriptor{
			DCID:          item.DCID,
			DocumentID:    item.DocID,
			AccessHash:    item.AccessHash,
			FileReference: ref,
			TotalSize:     item.Size,
			MimeType:      item.MimeType,
			FileName:      item.FileName,
		}
	} else if item.ChatID != 0 && item.MsgID > 0 {
		resolved, err := s.tgSvc.ResolveMessageDocument(ctx, item.ChatID, item.MsgID)
		if err != nil {
			log.Printf("[prefetch] resolve %d/%d failed: %v", item.ChatID, item.MsgID, err)
			return
		}
		desc = resolved
	} else {
		return
	}

	mediaKey := fmt.Sprintf("doc:%d:%d", desc.DCID, desc.DocumentID)
	entry, err := s.cacheMgr.GetOrCreate(mediaKey, desc.TotalSize, desc.MimeType, desc.FileName, s.tgSvc.NewDocumentFetcher(desc))
	if err != nil {
		return
	}
	entry.PrefetchSmartHead(ctx, s.cfg.PrefetchHeadBytes, s.cfg.PrefetchFullMaxBytes)
}

type SeekRequest struct {
	MediaKey   string `json:"media_key"`
	DCID       int    `json:"dc_id,omitempty"`
	DocID      int64  `json:"doc_id,omitempty"`
	ByteOffset int64  `json:"byte_offset"`
}

func (s *Server) handleSeek(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var req SeekRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, 64<<10)).Decode(&req); err != nil {
		http.Error(w, "invalid json", http.StatusBadRequest)
		return
	}
	key := req.MediaKey
	if key == "" && req.DCID > 0 && req.DocID != 0 {
		key = fmt.Sprintf("doc:%d:%d", req.DCID, req.DocID)
	}
	entry := s.cacheMgr.GetExisting(key)
	if entry == nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"status": "not_found"})
		return
	}
	s.cancelBackgroundPrefetch()
	s.lastStreamUnixNano.Store(time.Now().UnixNano())
	entry.PreemptSeek(req.ByteOffset)
	writeJSON(w, http.StatusOK, map[string]any{
		"status":      "preempted",
		"media_key":   key,
		"byte_offset": req.ByteOffset,
	})
}

// handleBenchVideo serves a real 1080p60 MP4 generated via ffmpeg through the
// exact SparseCache + FastStart Remux + HTTP Range pipeline for live E2E benchmarking.
func (s *Server) handleBenchVideo(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	srcPath, totalSize, err := s.ensureBenchVideo()
	if err != nil {
		http.Error(w, fmt.Sprintf("bench video generation failed: %v", err), http.StatusInternalServerError)
		return
	}

	mediaKey := "bench:1080p60_tailmoov_v1"
	if r.URL.Query().Get("reset") == "1" {
		mediaKey = fmt.Sprintf("bench:cold_%d", time.Now().UnixNano())
	}

	// Simulate an upstream chunk source reading from the generated tail-moov MP4 file
	fetcher := &localFileChunkFetcher{path: srcPath}
	entry, err := s.cacheMgr.GetOrCreate(mediaKey, totalSize, "video/mp4", "bench_1080p60.mp4", fetcher)
	if err != nil {
		http.Error(w, fmt.Sprintf("cache error: %v", err), http.StatusInternalServerError)
		return
	}

	s.serveEntryStream(w, r, entry, "video/mp4")
}

func (s *Server) ensureBenchVideo() (string, int64, error) {
	s.benchMu.Lock()
	defer s.benchMu.Unlock()
	if s.benchPath != "" {
		if fi, err := os.Stat(s.benchPath); err == nil && fi.Size() > 0 {
			return s.benchPath, fi.Size(), nil
		}
	}
	benchDir := filepath.Join(s.cfg.CacheDir, "_bench")
	if err := os.MkdirAll(benchDir, 0o755); err != nil {
		return "", 0, err
	}
	outPath := filepath.Join(benchDir, "tailmoov_1080p60_15s.mp4")
	if fi, err := os.Stat(outPath); err == nil && fi.Size() > 1024*1024 {
		s.benchPath = outPath
		s.benchSize = fi.Size()
		return outPath, fi.Size(), nil
	}

	// Generate a realistic ~16MB high-bitrate 1080p60 MP4 WITHOUT faststart (moov at tail)
	// so we can verify both streaming throughput AND automatic zero-transcode FastStart remux!
	ffmpeg := s.cfg.FFmpegPath
	if ffmpeg == "" {
		ffmpeg = "ffmpeg"
	}
	tmp := outPath + ".tmp.mp4"
	cmd := exec.Command(ffmpeg,
		"-hide_banner", "-loglevel", "error", "-y",
		"-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=60:duration=12",
		"-f", "lavfi", "-i", "sine=frequency=440:duration=12",
		"-c:v", "libx264", "-preset", "ultrafast", "-b:v", "10M", "-maxrate", "12M", "-bufsize", "20M",
		"-pix_fmt", "yuv420p",
		"-c:a", "aac", "-b:a", "128k",
		tmp,
	)
	out, err := cmd.CombinedOutput()
	if err != nil {
		_ = os.Remove(tmp)
		return "", 0, fmt.Errorf("ffmpeg bench gen failed: %w: %s", err, string(out))
	}
	if err := os.Rename(tmp, outPath); err != nil {
		return "", 0, err
	}
	fi, err := os.Stat(outPath)
	if err != nil {
		return "", 0, err
	}
	s.benchPath = outPath
	s.benchSize = fi.Size()
	return outPath, fi.Size(), nil
}

type localFileChunkFetcher struct {
	path string
}

func (f *localFileChunkFetcher) FetchChunk(_ context.Context, offset int64, limit int) ([]byte, error) {
	file, err := os.Open(f.path)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	buf := make([]byte, limit)
	n, err := file.ReadAt(buf, offset)
	if err != nil && !errors.Is(err, io.EOF) {
		return nil, err
	}
	return buf[:n], nil
}

func (s *Server) serveEntryStream(w http.ResponseWriter, r *http.Request, entry *cache.Entry, contentType string) {
	// Foreground stream immediately preempts background channel prefetch so 100% of DC bandwidth goes to playback/seek!
	s.cancelBackgroundPrefetch()
	s.activeStreams.Add(1)
	s.lastStreamUnixNano.Store(time.Now().UnixNano())
	defer func() {
		s.activeStreams.Add(-1)
		s.lastStreamUnixNano.Store(time.Now().UnixNano())
	}()

	entry.BeginRead()
	defer entry.EndRead()

	// If a zero-transcode FastStart version is already ready on SSD, serve it at raw SSD speed!
	if r.URL.Query().Get("raw") != "1" {
		if fastPath, fastSize, ok := entry.FastStartPath(); ok {
			w.Header().Set("X-TGMedia-FastStart", "remuxed")
			w.Header().Set("X-TGMedia-Cache-Pct", "100.0")
			w.Header().Set("Content-Type", "video/mp4")
			w.Header().Set("Cache-Control", "private, max-age=86400")
			f, err := os.Open(fastPath)
			if err == nil {
				defer f.Close()
				http.ServeContent(w, r, "video.mp4", time.Unix(entry.Meta().LastAccessUnix, 0), f)
				_ = fastSize
				return
			}
		}
	}

	meta := entry.Meta()
	totalSize := meta.TotalSize
	if contentType == "" {
		contentType = "video/mp4"
	}

	start, end, isPartial, ok := parseByteRange(r.Header.Get("Range"), totalSize)
	if !ok {
		w.Header().Set("Content-Range", fmt.Sprintf("bytes */%d", totalSize))
		http.Error(w, "range not satisfiable", http.StatusRequestedRangeNotSatisfiable)
		return
	}

	// Bounded lookahead is handled inside entry.ReadAt() (and cancellable on seek),
	// avoiding uncancellable 64MB background storms that starve seek requests.

	contentLength := end - start + 1
	flusher, canFlush := w.(http.Flusher)
	buf := make([]byte, 256*1024)
	cur := start
	remaining := contentLength

	// Pre-fetch the first slice BEFORE writing HTTP 200/206 headers so any upstream error
	// returns a clean HTTP 502 instead of truncating mid-stream.
	var firstChunk []byte
	if r.Method != http.MethodHead && remaining > 0 {
		firstLen := int64(len(buf))
		if firstLen > remaining {
			firstLen = remaining
		}
		n, err := entry.ReadAt(r.Context(), buf[:firstLen], cur)
		if err != nil && !errors.Is(err, io.EOF) && n == 0 {
			log.Printf("[stream] first-slice read error at offset %d: %v", cur, err)
			http.Error(w, fmt.Sprintf("upstream read error: %v", err), http.StatusBadGateway)
			return
		}
		if n > 0 {
			firstChunk = buf[:n]
		}
	}

	w.Header().Set("Content-Type", contentType)
	w.Header().Set("Accept-Ranges", "bytes")
	w.Header().Set("Content-Length", strconv.FormatInt(contentLength, 10))
	w.Header().Set("Cache-Control", "private, no-transform")
	w.Header().Set("X-TGMedia-Layout", string(meta.Layout))
	w.Header().Set("X-TGMedia-Cache-Pct", fmt.Sprintf("%.1f", entry.CachedPercent()))
	w.Header().Set("X-TGMedia-FastStart", fmt.Sprintf("%v", meta.Layout == mp4.LayoutFastStart))

	if isPartial {
		w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", start, end, totalSize))
		w.WriteHeader(http.StatusPartialContent)
	} else {
		w.WriteHeader(http.StatusOK)
	}

	if r.Method == http.MethodHead {
		return
	}

	if len(firstChunk) > 0 {
		if _, werr := w.Write(firstChunk); werr != nil {
			return
		}
		if canFlush {
			flusher.Flush()
		}
		cur += int64(len(firstChunk))
		remaining -= int64(len(firstChunk))
	}

	for remaining > 0 {
		if r.Context().Err() != nil {
			return
		}
		toRead := int64(len(buf))
		if toRead > remaining {
			toRead = remaining
		}
		n, err := entry.ReadAt(r.Context(), buf[:toRead], cur)
		if n > 0 {
			if _, werr := w.Write(buf[:n]); werr != nil {
				return
			}
			if canFlush {
				flusher.Flush()
			}
			cur += int64(n)
			remaining -= int64(n)
		}
		if err != nil {
			if errors.Is(err, io.EOF) {
				return
			}
			log.Printf("[stream] read error at offset %d: %v", cur, err)
			return
		}
	}
}

func parseByteRange(hdr string, totalSize int64) (start, end int64, isPartial, valid bool) {
	if hdr == "" {
		return 0, totalSize - 1, false, true
	}
	if !strings.HasPrefix(hdr, "bytes=") {
		return 0, 0, false, false
	}
	spec := strings.TrimPrefix(hdr, "bytes=")
	if comma := strings.IndexByte(spec, ','); comma >= 0 {
		spec = spec[:comma]
	}
	dash := strings.IndexByte(spec, '-')
	if dash < 0 {
		return 0, 0, false, false
	}
	left := strings.TrimSpace(spec[:dash])
	right := strings.TrimSpace(spec[dash+1:])

	if left == "" {
		// Suffix byte range: bytes=-N
		suffix, err := strconv.ParseInt(right, 10, 64)
		if err != nil || suffix <= 0 {
			return 0, 0, false, false
		}
		if suffix >= totalSize {
			return 0, totalSize - 1, true, true
		}
		return totalSize - suffix, totalSize - 1, true, true
	}

	s, err := strconv.ParseInt(left, 10, 64)
	if err != nil || s < 0 || s >= totalSize {
		return 0, 0, false, false
	}
	if right == "" {
		return s, totalSize - 1, true, true
	}
	e, err := strconv.ParseInt(right, 10, 64)
	if err != nil || e < s {
		return 0, 0, false, false
	}
	if e >= totalSize {
		e = totalSize - 1
	}
	return s, e, true, true
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}
