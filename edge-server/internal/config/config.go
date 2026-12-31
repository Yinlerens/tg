package config

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
)

type Config struct {
	ListenAddr           string `json:"listen_addr"`
	PublicBaseURL        string `json:"public_base_url"`
	AuthToken            string `json:"auth_token"`
	CacheDir             string `json:"cache_dir"`
	MaxCacheBytes        int64  `json:"max_cache_bytes"`
	RAMCacheBytes        int64  `json:"ram_cache_bytes"`
	CacheTTLHours        int    `json:"cache_ttl_hours"`
	ChunkSize            int    `json:"chunk_size"`
	WorkersPerVideo      int    `json:"workers_per_video"`
	MaxConcurrentVideos  int    `json:"max_concurrent_videos"`
	LookaheadBytes       int64  `json:"lookahead_bytes"`
	PrefetchHeadBytes    int64  `json:"prefetch_head_bytes"`
	PrefetchFullMaxBytes int64  `json:"prefetch_full_max_bytes"`
	EnableFastStartRemux bool   `json:"enable_faststart_remux"`
	FFmpegPath           string `json:"ffmpeg_path"`

	TelegramAppID   int    `json:"telegram_app_id"`
	TelegramAppHash string `json:"telegram_app_hash"`
	SessionPath     string `json:"session_path"`
}

func Default() *Config {
	return &Config{
		ListenAddr:           "127.0.0.1:18990",
		PublicBaseURL:        "https://your-edge-domain.example.com",
		CacheDir:             "/var/lib/tgmedia-edge/cache",
		MaxCacheBytes:        100 * 1024 * 1024 * 1024, // 100 GiB L3 SSD cache
		RAMCacheBytes:        1024 * 1024 * 1024,       // 1 GiB hot RAM slab
		CacheTTLHours:        72,
		ChunkSize:            512 * 1024, // 512 KiB (optimal MTProto alignment)
		WorkersPerVideo:      6,
		MaxConcurrentVideos:  3,
		LookaheadBytes:       16 * 1024 * 1024, // 16 MiB sequential lookahead
		PrefetchHeadBytes:    8 * 1024 * 1024,  // 8 MiB head prefetch for large videos
		PrefetchFullMaxBytes: 64 * 1024 * 1024, // < 64 MiB prefetch full file into Korea SSD
		EnableFastStartRemux: true,
		FFmpegPath:           "/usr/bin/ffmpeg",
		SessionPath:          "/var/lib/tgmedia-edge/session/session.json",
	}
}

func LoadOrCreate(path string) (*Config, bool, error) {
	cfg := Default()
	data, err := os.ReadFile(path)
	if err != nil {
		if !os.IsNotExist(err) {
			return nil, false, err
		}
		tok, err := generateToken(32)
		if err != nil {
			return nil, false, err
		}
		cfg.AuthToken = tok
		if err := Save(path, cfg); err != nil {
			return nil, false, err
		}
		return cfg, true, nil
	}
	if err := json.Unmarshal(data, cfg); err != nil {
		return nil, false, fmt.Errorf("parse config %s: %w", path, err)
	}
	changed := false
	if cfg.AuthToken == "" {
		tok, err := generateToken(32)
		if err != nil {
			return nil, false, err
		}
		cfg.AuthToken = tok
		changed = true
	}
	if cfg.ChunkSize <= 0 || cfg.ChunkSize%4096 != 0 {
		cfg.ChunkSize = 512 * 1024
	}
	if cfg.WorkersPerVideo <= 0 {
		cfg.WorkersPerVideo = 6
	}
	if cfg.MaxConcurrentVideos <= 0 {
		cfg.MaxConcurrentVideos = 3
	}
	if cfg.LookaheadBytes <= 0 {
		cfg.LookaheadBytes = 16 * 1024 * 1024
	}
	if changed {
		_ = Save(path, cfg)
	}
	return cfg, false, nil
}

func Save(path string, cfg *Config) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	raw, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

func generateToken(numBytes int) (string, error) {
	b := make([]byte, numBytes)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return hex.EncodeToString(b), nil
}
