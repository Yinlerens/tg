package telegram

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/gotd/td/session"
	"github.com/gotd/td/telegram"
	"github.com/gotd/td/telegram/auth"
	"github.com/gotd/td/tg"
	"github.com/gotd/td/tgerr"
	"golang.org/x/term"

	"tgmedia-edge/internal/cache"
)

type DocumentDescriptor struct {
	DCID          int
	DocumentID    int64
	AccessHash    int64
	FileReference []byte
	ThumbSize     string
	TotalSize     int64
	MimeType      string
	FileName      string
}

type Status struct {
	Configured    bool   `json:"configured"`
	Connected     bool   `json:"connected"`
	Authenticated bool   `json:"authenticated"`
	UserDisplay   string `json:"user_display,omitempty"`
	ActiveDCs     []int  `json:"active_dcs,omitempty"`
	LastError     string `json:"last_error,omitempty"`
}

// Service manages a long-lived secondary-device MTProto connection + per-DC download pools.
type Service struct {
	appID           int
	appHash         string
	sessionPath     string
	workersPerVideo int

	mu            sync.Mutex
	client        *telegram.Client
	api           *tg.Client
	homeDC        int
	dcPool        map[int]telegram.CloseInvoker
	dcConnecting  map[int]*dcConnectCall
	connected     bool
	authenticated bool
	userDisplay   string
	lastError     string
	readyCh       chan struct{}
	readyOnce     sync.Once
	floodUntil    atomic.Int64 // unix nanos for global backoff on FLOOD_WAIT
}

type dcConnectCall struct {
	done chan struct{}
	inv  telegram.CloseInvoker
	err  error
}

func NewService(appID int, appHash, sessionPath string, workersPerVideo int) *Service {
	if workersPerVideo <= 0 {
		workersPerVideo = 6
	}
	return &Service{
		appID:           appID,
		appHash:         appHash,
		sessionPath:     sessionPath,
		workersPerVideo: workersPerVideo,
		dcPool:          make(map[int]telegram.CloseInvoker),
		dcConnecting:    make(map[int]*dcConnectCall),
		readyCh:         make(chan struct{}),
	}
}

func (s *Service) Configured() bool {
	return s.appID > 0 && strings.TrimSpace(s.appHash) != ""
}

func (s *Service) Status() Status {
	s.mu.Lock()
	defer s.mu.Unlock()
	dcsList := make([]int, 0, len(s.dcPool))
	for id := range s.dcPool {
		dcsList = append(dcsList, id)
	}
	return Status{
		Configured:    s.Configured(),
		Connected:     s.connected,
		Authenticated: s.authenticated,
		UserDisplay:   s.userDisplay,
		ActiveDCs:     dcsList,
		LastError:     s.lastError,
	}
}

func (s *Service) StartBackground(ctx context.Context) {
	if !s.Configured() {
		s.setError("telegram_app_id / telegram_app_hash not configured yet; run 'tgmedia-edge login'")
		return
	}
	if _, err := os.Stat(s.sessionPath); os.IsNotExist(err) {
		s.setError("session file missing; run 'tgmedia-edge login' once on VPS")
		return
	}
	go s.runLoop(ctx)
}

func (s *Service) runLoop(ctx context.Context) {
	for {
		if ctx.Err() != nil {
			return
		}
		if err := s.runOnce(ctx); err != nil && ctx.Err() == nil {
			log.Printf("[telegram] connection loop exited: %v (retrying in 5s)", err)
			s.setError(err.Error())
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(5 * time.Second):
		}
	}
}

func (s *Service) runOnce(ctx context.Context) error {
	if err := os.MkdirAll(filepath.Dir(s.sessionPath), 0o700); err != nil {
		return err
	}
	client := telegram.NewClient(s.appID, s.appHash, telegram.Options{
		SessionStorage: &session.FileStorage{Path: s.sessionPath},
		Device: telegram.DeviceConfig{
			DeviceModel:    "TurboMediaEdge",
			SystemVersion:  "Linux ARM64",
			AppVersion:     "1.0.0",
			SystemLangCode: "en",
			LangCode:       "en",
		},
	})

	return client.Run(ctx, func(ctx context.Context) error {
		st, err := client.Auth().Status(ctx)
		if err != nil {
			return fmt.Errorf("auth status: %w", err)
		}
		if !st.Authorized {
			s.setState(client, nil, 0, true, false, "", "session not authorized; run 'tgmedia-edge login'")
			<-ctx.Done()
			return ctx.Err()
		}
		display := "authenticated"
		if st.User != nil {
			if st.User.Username != "" {
				display = "@" + st.User.Username
			} else {
				display = strings.TrimSpace(st.User.FirstName + " " + st.User.LastName)
			}
		}
		s.setState(client, client.API(), client.Config().ThisDC, true, true, display, "")
		log.Printf("[telegram] connected and authorized as %s (home DC %d)", display, client.Config().ThisDC)
		go s.prewarmDCs(ctx, client.Config().ThisDC)
		defer s.closeDCPools()
		<-ctx.Done()
		return ctx.Err()
	})
}

// prewarmDCs establishes Home DC and primary remote media DC pools right at startup
// so the user's very first video on DC 5 or DC 4 never pays a 5-6s cold handshake penalty.
func (s *Service) prewarmDCs(ctx context.Context, homeDC int) {
	if homeDC > 0 {
		if _, _, err := s.getDCAPI(ctx, homeDC); err != nil {
			log.Printf("[telegram] prewarm home DC %d skipped: %v", homeDC, err)
		}
	}
	// Stagger remote DC 4 auth export cleanly to avoid any burst
	if homeDC != 4 {
		select {
		case <-ctx.Done():
			return
		case <-time.After(1500 * time.Millisecond):
		}
		if _, _, err := s.getDCAPI(ctx, 4); err != nil {
			log.Printf("[telegram] prewarm DC 4 skipped: %v", err)
		}
	}
}

func (s *Service) setState(c *telegram.Client, api *tg.Client, homeDC int, conn, authed bool, display, errMsg string) {
	s.mu.Lock()
	s.client = c
	s.api = api
	s.homeDC = homeDC
	s.connected = conn
	s.authenticated = authed
	s.userDisplay = display
	s.lastError = errMsg
	s.mu.Unlock()
	if authed {
		s.readyOnce.Do(func() { close(s.readyCh) })
	}
}

func (s *Service) setError(msg string) {
	s.mu.Lock()
	s.lastError = msg
	s.mu.Unlock()
}

func (s *Service) closeDCPools() {
	s.mu.Lock()
	defer s.mu.Unlock()
	for id, inv := range s.dcPool {
		_ = inv.Close()
		delete(s.dcPool, id)
	}
	s.connected = false
}

func (s *Service) getDCAPI(ctx context.Context, dcID int) (*tg.Client, telegram.CloseInvoker, error) {
	s.mu.Lock()
	client := s.client
	mainAPI := s.api
	authed := s.authenticated
	if !authed || client == nil || mainAPI == nil {
		lastErr := s.lastError
		s.mu.Unlock()
		if lastErr == "" {
			lastErr = "telegram client not authenticated"
		}
		return nil, nil, errors.New(lastErr)
	}
	if dcID <= 0 {
		dcID = s.homeDC
	}
	if inv, ok := s.dcPool[dcID]; ok {
		s.mu.Unlock()
		return tg.NewClient(inv), inv, nil
	}
	// Singleflight per DC: NEVER let 6 concurrent workers call auth.exportAuthorization simultaneously
	// (causes Telegram 400 AUTH_BYTES_INVALID and 420 FLOOD_WAIT)!
	if call, ok := s.dcConnecting[dcID]; ok {
		s.mu.Unlock()
		select {
		case <-call.done:
			if call.err != nil {
				return nil, nil, call.err
			}
			if call.inv == nil {
				return mainAPI, nil, nil
			}
			return tg.NewClient(call.inv), call.inv, nil
		case <-ctx.Done():
			return nil, nil, ctx.Err()
		}
	}

	isHomeDC := (s.homeDC > 0 && dcID == s.homeDC)
	call := &dcConnectCall{done: make(chan struct{})}
	s.dcConnecting[dcID] = call
	s.mu.Unlock()

	var inv telegram.CloseInvoker
	var err error
	if isHomeDC {
		// Home DC: open dedicated multi-connection data pool (6 parallel TCP sockets, no exportAuthorization needed)
		inv, err = client.Pool(int64(s.workersPerVideo))
		if err != nil {
			log.Printf("[telegram] Home DC %d Pool() failed (%v), falling back to mainAPI", dcID, err)
			inv = nil
			err = nil
		}
	} else {
		for attempt := 0; attempt < 3; attempt++ {
			connCtx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
			inv, err = client.DC(connCtx, dcID, int64(s.workersPerVideo))
			cancel()
			if err == nil {
				break
			}
			if strings.Contains(err.Error(), "DC_ID_INVALID") {
				inv, err = client.Pool(int64(s.workersPerVideo))
				if err != nil {
					inv = nil
					err = nil
				}
				break
			}
			if d, ok := tgerr.AsFloodWait(err); ok && d <= 15*time.Second {
				log.Printf("[telegram] DC %d auth export FLOOD_WAIT %v, sleeping...", dcID, d)
				time.Sleep(d + 250*time.Millisecond)
				continue
			}
			if strings.Contains(err.Error(), "AUTH_BYTES_INVALID") {
				log.Printf("[telegram] DC %d transient AUTH_BYTES_INVALID, retrying (%d/3)...", dcID, attempt+1)
				time.Sleep(600 * time.Millisecond)
				continue
			}
			break
		}
	}

	s.mu.Lock()
	delete(s.dcConnecting, dcID)
	if err == nil {
		if inv != nil {
			s.dcPool[dcID] = inv
			call.inv = inv
			log.Printf("[telegram] DC %d pool established cleanly (%d workers)", dcID, s.workersPerVideo)
		}
	} else {
		call.err = fmt.Errorf("connect DC %d: %w", dcID, err)
	}
	close(call.done)
	s.mu.Unlock()

	if err != nil {
		return nil, nil, call.err
	}
	if inv == nil {
		return mainAPI, nil, nil
	}
	return tg.NewClient(inv), inv, nil
}

func (s *Service) evictDCPoolIfMatch(dcID int, target telegram.CloseInvoker) {
	if target == nil {
		return
	}
	s.mu.Lock()
	if cur, ok := s.dcPool[dcID]; ok && cur == target {
		delete(s.dcPool, dcID)
		go func() { _ = cur.Close() }()
	}
	s.mu.Unlock()
}

// NewDocumentFetcher creates a ChunkFetcher backed by MTProto upload.getFile on the target DC.
func (s *Service) NewDocumentFetcher(desc DocumentDescriptor) cache.ChunkFetcher {
	return &docChunkFetcher{
		svc:  s,
		desc: desc,
	}
}

type docChunkFetcher struct {
	svc  *Service
	desc DocumentDescriptor
	mu   sync.Mutex
}

func (f *docChunkFetcher) FetchChunk(ctx context.Context, offset int64, limit int) ([]byte, error) {
	// Telegram requires limit to be a multiple of 4096 and <= 1024*1024,
	// and offset to be divisible by limit (or 4096 for precise=true).
	reqLimit := alignLimit(limit)

	for attempt := 0; attempt < 4; attempt++ {
		// Respect global FLOOD_WAIT backoff if active
		if until := f.svc.floodUntil.Load(); until > 0 {
			wait := time.Until(time.Unix(0, until))
			if wait > 0 {
				if wait > 15*time.Second {
					return nil, fmt.Errorf("telegram FLOOD_WAIT active (%v)", wait.Round(time.Second))
				}
				select {
				case <-ctx.Done():
					return nil, ctx.Err()
				case <-time.After(wait):
				}
			}
		}

		f.mu.Lock()
		dcID := f.desc.DCID
		loc := &tg.InputDocumentFileLocation{
			ID:            f.desc.DocumentID,
			AccessHash:    f.desc.AccessHash,
			FileReference: f.desc.FileReference,
			ThumbSize:     f.desc.ThumbSize,
		}
		f.mu.Unlock()

		api, poolInv, err := f.svc.getDCAPI(ctx, dcID)
		if err != nil {
			return nil, err
		}

		res, err := api.UploadGetFile(ctx, &tg.UploadGetFileRequest{
			Precise:      true,
			CDNSupported: false,
			Location:     loc,
			Offset:       offset,
			Limit:        reqLimit,
		})
		if err != nil {
			if ctx.Err() != nil {
				return nil, ctx.Err()
			}
			// Handle FILE_MIGRATE_X automatically
			if rpcErr, ok := tgerr.As(err); ok {
				if rpcErr.Type == "FILE_MIGRATE" && rpcErr.Argument > 0 {
					f.mu.Lock()
					f.desc.DCID = rpcErr.Argument
					f.mu.Unlock()
					continue
				}
				if d, ok := tgerr.AsFloodWait(err); ok {
					f.svc.floodUntil.Store(time.Now().Add(d).UnixNano())
					continue
				}
			}
			errStr := err.Error()
			// Only evict the pool if the pool itself is permanently closed;
			// transient per-connection EOF/engine errors are self-healed by gotd pool.DC on retry!
			if strings.Contains(errStr, "DC is closed") || strings.Contains(errStr, "DC closed") {
				f.svc.evictDCPoolIfMatch(dcID, poolInv)
				time.Sleep(150 * time.Millisecond)
				continue
			}
			if strings.Contains(errStr, "engine was closed") ||
				strings.Contains(errStr, "engine forcibly closed") ||
				strings.Contains(errStr, "connection dead") ||
				strings.Contains(errStr, "EOF") {
				time.Sleep(120 * time.Millisecond)
				continue
			}
			return nil, err
		}

		switch v := res.(type) {
		case *tg.UploadFile:
			return v.Bytes, nil
		case *tg.UploadFileCDNRedirect:
			return nil, fmt.Errorf("CDN redirect to DC %d not enabled", v.DCID)
		default:
			return nil, fmt.Errorf("unexpected upload.File type %T", res)
		}
	}
	return nil, errors.New("upload.getFile exceeded retry budget")
}

func alignLimit(n int) int {
	// Telegram upload.getFile allows powers of 2 / multiples of 4096 up to 1048576 (1 MiB)
	const maxLimit = 1024 * 1024
	if n <= 0 {
		return 512 * 1024
	}
	if n > maxLimit {
		return maxLimit
	}
	rem := n % 4096
	if rem != 0 {
		n += 4096 - rem
	}
	// Ensure 1048576 % n == 0 when possible (512 KiB is always clean)
	for _, valid := range []int{4096, 8192, 16384, 32768, 65536, 131072, 262144, 524288, 1048576} {
		if n <= valid {
			return valid
		}
	}
	return maxLimit
}

// ResolveMessageDocument resolves a Telegram (chatID, messageID) into a downloadable DocumentDescriptor.
// Supports positive user/basic-group IDs and Telegram -100xxxxxxxxxx supergroup/channel IDs.
func (s *Service) ResolveMessageDocument(ctx context.Context, chatID int64, msgID int) (DocumentDescriptor, error) {
	s.mu.Lock()
	api := s.api
	authed := s.authenticated
	s.mu.Unlock()
	if !authed || api == nil {
		return DocumentDescriptor{}, errors.New("telegram client not authenticated")
	}

	var msg tg.MessageClass
	if chatID <= -1000000000000 {
		channelID := -chatID - 1000000000000
		accessHash, err := s.lookupChannelAccessHash(ctx, api, channelID)
		if err != nil {
			return DocumentDescriptor{}, err
		}
		res, err := api.ChannelsGetMessages(ctx, &tg.ChannelsGetMessagesRequest{
			Channel: &tg.InputChannel{ChannelID: channelID, AccessHash: accessHash},
			ID:      []tg.InputMessageClass{&tg.InputMessageID{ID: msgID}},
		})
		if err != nil {
			return DocumentDescriptor{}, fmt.Errorf("channels.getMessages: %w", err)
		}
		msg = extractFirstMessage(res)
	} else {
		res, err := api.MessagesGetMessages(ctx, []tg.InputMessageClass{&tg.InputMessageID{ID: msgID}})
		if err != nil {
			return DocumentDescriptor{}, fmt.Errorf("messages.getMessages: %w", err)
		}
		msg = extractFirstMessage(res)
	}

	m, ok := msg.(*tg.Message)
	if !ok || m == nil {
		return DocumentDescriptor{}, fmt.Errorf("message %d not found in chat %d", msgID, chatID)
	}
	docMedia, ok := m.Media.(*tg.MessageMediaDocument)
	if !ok || docMedia == nil {
		return DocumentDescriptor{}, fmt.Errorf("message %d does not contain a document/video", msgID)
	}
	doc, ok := docMedia.Document.(*tg.Document)
	if !ok || doc == nil {
		return DocumentDescriptor{}, fmt.Errorf("message %d document is empty", msgID)
	}

	fileName := fmt.Sprintf("tg_%d_%d.mp4", chatID, msgID)
	for _, attr := range doc.Attributes {
		if fn, ok := attr.(*tg.DocumentAttributeFilename); ok && fn.FileName != "" {
			fileName = fn.FileName
			break
		}
	}

	return DocumentDescriptor{
		DCID:          doc.DCID,
		DocumentID:    doc.ID,
		AccessHash:    doc.AccessHash,
		FileReference: doc.FileReference,
		TotalSize:     doc.Size,
		MimeType:      doc.MimeType,
		FileName:      fileName,
	}, nil
}

func (s *Service) lookupChannelAccessHash(ctx context.Context, api *tg.Client, channelID int64) (int64, error) {
	// Fetch dialogs (recent chats) to locate channel access hash cleanly
	dialogs, err := api.MessagesGetDialogs(ctx, &tg.MessagesGetDialogsRequest{
		OffsetPeer: &tg.InputPeerEmpty{},
		Limit:      100,
	})
	if err != nil {
		return 0, fmt.Errorf("messages.getDialogs: %w", err)
	}
	var chats []tg.ChatClass
	switch d := dialogs.(type) {
	case *tg.MessagesDialogs:
		chats = d.Chats
	case *tg.MessagesDialogsSlice:
		chats = d.Chats
	}
	for _, c := range chats {
		if ch, ok := c.(*tg.Channel); ok && ch.ID == channelID {
			return ch.AccessHash, nil
		}
	}
	return 0, fmt.Errorf("channel %d not found in recent dialogs; pass dc/doc/access_hash directly", channelID)
}

func extractFirstMessage(res tg.MessagesMessagesClass) tg.MessageClass {
	var msgs []tg.MessageClass
	switch r := res.(type) {
	case *tg.MessagesMessages:
		msgs = r.Messages
	case *tg.MessagesMessagesSlice:
		msgs = r.Messages
	case *tg.MessagesChannelMessages:
		msgs = r.Messages
	}
	if len(msgs) == 0 {
		return nil
	}
	return msgs[0]
}

// InteractiveLogin authenticates a secondary device session in the terminal.
func InteractiveLogin(ctx context.Context, appID int, appHash, sessionPath string) error {
	if err := os.MkdirAll(filepath.Dir(sessionPath), 0o700); err != nil {
		return err
	}
	client := telegram.NewClient(appID, appHash, telegram.Options{
		SessionStorage: &session.FileStorage{Path: sessionPath},
		Device: telegram.DeviceConfig{
			DeviceModel:    "TurboMediaEdge",
			SystemVersion:  "Linux ARM64",
			AppVersion:     "1.0.0",
			SystemLangCode: "en",
			LangCode:       "en",
		},
	})
	return client.Run(ctx, func(ctx context.Context) error {
		flow := auth.NewFlow(&terminalAuth{}, auth.SendCodeOptions{})
		if err := client.Auth().IfNecessary(ctx, flow); err != nil {
			return err
		}
		st, err := client.Auth().Status(ctx)
		if err != nil {
			return err
		}
		fmt.Printf("\n[OK] Logged in successfully as ID=%d (%s)\n", st.User.ID, st.User.Username)
		fmt.Printf("Session saved to: %s (chmod 600)\n", sessionPath)
		_ = os.Chmod(sessionPath, 0o600)
		return nil
	})
}

type terminalAuth struct{}

func (t *terminalAuth) Phone(_ context.Context) (string, error) {
	fmt.Print("Enter Telegram phone number (with country code, e.g. +86...): ")
	reader := bufio.NewReader(os.Stdin)
	line, err := reader.ReadString('\n')
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(line), nil
}

func (t *terminalAuth) Password(_ context.Context) (string, error) {
	fmt.Print("Enter 2FA password (hidden): ")
	raw, err := term.ReadPassword(int(syscall.Stdin))
	fmt.Println()
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(string(raw)), nil
}

func (t *terminalAuth) AcceptTermsOfService(_ context.Context, tos tg.HelpTermsOfService) error {
	return fmt.Errorf("terms of service acceptance required: %s", tos.Text)
}

func (t *terminalAuth) SignUp(_ context.Context) (auth.UserInfo, error) {
	return auth.UserInfo{}, errors.New("sign up not supported; use an existing Telegram account")
}

func (t *terminalAuth) Code(_ context.Context, _ *tg.AuthSentCode) (string, error) {
	fmt.Print("Enter verification code sent by Telegram: ")
	reader := bufio.NewReader(os.Stdin)
	line, err := reader.ReadString('\n')
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(line), nil
}
