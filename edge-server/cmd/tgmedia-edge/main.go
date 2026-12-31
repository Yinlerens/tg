package main

import (
	"bufio"
	"context"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"

	"tgmedia-edge/internal/cache"
	"tgmedia-edge/internal/config"
	"tgmedia-edge/internal/server"
	"tgmedia-edge/internal/telegram"
)

func main() {
	defaultCfgPath := "/etc/tgmedia-edge/config.json"
	if env := os.Getenv("TGMEDIA_CONFIG"); env != "" {
		defaultCfgPath = env
	}

	mode := "serve"
	args := os.Args[1:]
	if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
		mode = args[0]
		args = args[1:]
	}

	fs := flag.NewFlagSet(mode, flag.ExitOnError)
	cfgPath := fs.String("config", defaultCfgPath, "Path to config.json")
	_ = fs.Parse(args)

	cfg, created, err := config.LoadOrCreate(*cfgPath)
	if err != nil {
		log.Fatalf("load config: %v", err)
	}
	if created {
		log.Printf("Created new config at %s (auth token generated)", *cfgPath)
	}

	switch mode {
	case "login":
		runLogin(*cfgPath, cfg)
	case "serve":
		runServe(cfg)
	case "print-token":
		fmt.Println(cfg.AuthToken)
	default:
		fmt.Fprintf(os.Stderr, "Usage: tgmedia-edge [serve|login|print-token] [-config path]\n")
		os.Exit(2)
	}
}

func runLogin(cfgPath string, cfg *config.Config) {
	reader := bufio.NewReader(os.Stdin)
	if cfg.TelegramAppID <= 0 {
		fmt.Print("Enter Telegram API ID (from https://my.telegram.org): ")
		line, _ := reader.ReadString('\n')
		id, err := strconv.Atoi(strings.TrimSpace(line))
		if err != nil || id <= 0 {
			log.Fatalf("invalid API ID")
		}
		cfg.TelegramAppID = id
	}
	if strings.TrimSpace(cfg.TelegramAppHash) == "" {
		fmt.Print("Enter Telegram API Hash: ")
		line, _ := reader.ReadString('\n')
		hash := strings.TrimSpace(line)
		if hash == "" {
			log.Fatalf("invalid API Hash")
		}
		cfg.TelegramAppHash = hash
	}
	if err := config.Save(cfgPath, cfg); err != nil {
		log.Fatalf("save config: %v", err)
	}

	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	if err := telegram.InteractiveLogin(ctx, cfg.TelegramAppID, cfg.TelegramAppHash, cfg.SessionPath); err != nil {
		log.Fatalf("login failed: %v", err)
	}
	fmt.Println("Now restart the service: sudo systemctl restart tgmedia-edge")
}

func runServe(cfg *config.Config) {
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()

	cacheMgr, err := cache.NewManager(
		cfg.CacheDir,
		cfg.MaxCacheBytes,
		cfg.RAMCacheBytes,
		time.Duration(cfg.CacheTTLHours)*time.Hour,
		cfg.ChunkSize,
		cfg.WorkersPerVideo,
		cfg.LookaheadBytes,
		cfg.EnableFastStartRemux,
		cfg.FFmpegPath,
	)
	if err != nil {
		log.Fatalf("init cache manager: %v", err)
	}
	cacheMgr.StartEvictionLoop(ctx)

	tgSvc := telegram.NewService(cfg.TelegramAppID, cfg.TelegramAppHash, cfg.SessionPath, cfg.WorkersPerVideo)
	tgSvc.StartBackground(ctx)

	srv := server.New(cfg, cacheMgr, tgSvc)
	httpSrv := &http.Server{
		Addr:              cfg.ListenAddr,
		Handler:           srv.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       120 * time.Second,
	}

	go func() {
		<-ctx.Done()
		shutCtx, shutCancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer shutCancel()
		_ = httpSrv.Shutdown(shutCtx)
	}()

	log.Printf("[tgmedia-edge] listening on %s (cache=%s, max=%d GiB, ram=%d MiB, workers=%d)",
		cfg.ListenAddr,
		cfg.CacheDir,
		cfg.MaxCacheBytes/(1024*1024*1024),
		cfg.RAMCacheBytes/(1024*1024),
		cfg.WorkersPerVideo,
	)
	if err := httpSrv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		log.Fatalf("http server error: %v", err)
	}
}
