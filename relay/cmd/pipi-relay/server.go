package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/yuyedaidao/Pipi/relay/internal/hub"
	"github.com/yuyedaidao/Pipi/relay/internal/pair"
	"github.com/yuyedaidao/Pipi/relay/internal/push"
	"github.com/yuyedaidao/Pipi/relay/internal/store"
)

// ServerOptions 允许集成测试注入自定义时钟、日志器、APNs 发送器或内存数据库路径。
type ServerOptions struct {
	DBPath          string
	Now             func() time.Time
	Logger          *slog.Logger
	PushSender      push.Sender
	PairPollTimeout time.Duration
	ClaimTimeout    time.Duration
	PingInterval    time.Duration
	PongTimeout     time.Duration
}

// RelayServer 聚合 pipi-relay 的存储、配对撮合、WSS 盲路由、APNs 推送与设备吊销能力。
type RelayServer struct {
	cfg         Config
	store       *store.Store
	pairSvc     *pair.Service
	wsHub       *hub.Hub
	pushSvc     *push.Service
	mux         *http.ServeMux
	apnsEnabled bool
	now         func() time.Time
	logger      *slog.Logger

	stopSweep context.CancelFunc
	sweepWG   sync.WaitGroup
	closeOnce sync.Once
}

// NewRelayServer 初始化 SQLite 存储、.p8 APNs 签名器及全部 /healthz、/v1/* 路由。
func NewRelayServer(cfg Config, opts ServerOptions) (*RelayServer, error) {
	if err := cfg.Validate(); err != nil {
		return nil, err
	}
	nowFn := opts.Now
	if nowFn == nil {
		nowFn = time.Now
	}
	logger := opts.Logger
	if logger == nil {
		logger = slog.New(slog.NewTextHandler(io.Discard, nil))
	}

	dbPath := opts.DBPath
	if dbPath == "" {
		dbPath = filepath.Join(cfg.Server.DataDir, "relay.db")
	}

	st, err := store.Open(dbPath)
	if err != nil {
		return nil, fmt.Errorf("open relay store: %w", err)
	}

	sender := opts.PushSender
	apnsEnabled := sender != nil
	if sender == nil && cfg.APNs.Enabled {
		signer, signErr := push.LoadSignerFromFile(cfg.APNs.KeyPath, cfg.APNs.KeyID, cfg.APNs.TeamID, nowFn)
		if signErr != nil {
			if closeErr := st.Close(); closeErr != nil {
				logger.Warn("close store after apns signer error", "err", closeErr)
			}
			return nil, fmt.Errorf("load apns signer: %w", signErr)
		}
		client, clientErr := push.NewAPNsClient(signer, push.APNsClientOptions{})
		if clientErr != nil {
			if closeErr := st.Close(); closeErr != nil {
				logger.Warn("close store after apns client error", "err", closeErr)
			}
			return nil, fmt.Errorf("create apns client: %w", clientErr)
		}
		sender = client
		apnsEnabled = true
	}

	pairSvc := pair.NewService(st, pair.Options{
		TTL:          time.Duration(cfg.Limits.PairTTLSeconds) * time.Second,
		MaxAttempts:  cfg.Limits.PairMaxAttempts,
		PollTimeout:  opts.PairPollTimeout,
		ClaimTimeout: opts.ClaimTimeout,
		Now:          nowFn,
		Logger:       logger,
	})

	wsHub := hub.New(st, hub.Options{
		MaxFrameBytes: cfg.Limits.MaxFrameBytes,
		PingInterval:  opts.PingInterval,
		PongTimeout:   opts.PongTimeout,
		Now:           nowFn,
		Logger:        logger,
	})

	pushSvc := push.NewService(st, sender, push.Options{
		ExpectedBundleID: cfg.APNs.BundleID,
		Now:              nowFn,
		Logger:           logger,
	})

	mux := http.NewServeMux()
	srv := &RelayServer{
		cfg:         cfg,
		store:       st,
		pairSvc:     pairSvc,
		wsHub:       wsHub,
		pushSvc:     pushSvc,
		mux:         mux,
		apnsEnabled: apnsEnabled,
		now:         nowFn,
		logger:      logger,
	}

	mux.HandleFunc("GET /healthz", srv.handleHealthz)
	mux.HandleFunc("POST /v1/devices/revoke", srv.handleRevokeDevice)
	pairSvc.RegisterRoutes(mux)
	wsHub.RegisterRoutes(mux)
	pushSvc.RegisterRoutes(mux)

	sweepCtx, cancel := context.WithCancel(context.Background())
	srv.stopSweep = cancel
	srv.sweepWG.Add(1)
	go func() {
		defer srv.sweepWG.Done()
		ticker := time.NewTicker(30 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-sweepCtx.Done():
				return
			case <-ticker.C:
				pairSvc.SweepExpired()
			}
		}
	}()

	return srv, nil
}

// Handler 返回可直接挂载到 http.Server 或 httptest.Server 的 HTTP 处理器。
func (s *RelayServer) Handler() http.Handler {
	return s.mux
}

// Close 优雅停止后台清理协程、断开所有 WS 连接并关闭 SQLite 数据库。
func (s *RelayServer) Close() error {
	var closeErr error
	s.closeOnce.Do(func() {
		if s.stopSweep != nil {
			s.stopSweep()
		}
		s.sweepWG.Wait()
		s.wsHub.CloseAll()
		closeErr = s.store.Close()
	})
	return closeErr
}

func (s *RelayServer) handleHealthz(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	if err := json.NewEncoder(w).Encode(map[string]any{
		"ok":          true,
		"version":     Version,
		"apnsEnabled": s.apnsEnabled,
		"ts":          s.now().UnixMilli(),
	}); err != nil {
		s.logger.Debug("encode healthz response failed", "err", err)
	}
}

type revokeDeviceRequest struct {
	DeviceID string `json:"deviceId"`
}

func (s *RelayServer) handleRevokeDevice(w http.ResponseWriter, r *http.Request) {
	token := extractBearer(r)
	ident, err := s.store.AuthenticateToken(r.Context(), token)
	if err != nil || ident.Role != store.RoleHost {
		writeRelayError(w, http.StatusUnauthorized, "UNAUTHORIZED", "host bearer token required")
		return
	}

	raw, err := io.ReadAll(io.LimitReader(r.Body, 8*1024+1))
	if err != nil || len(raw) > 8*1024 {
		writeRelayError(w, http.StatusBadRequest, "INVALID_REQUEST", "invalid request body")
		return
	}
	var req revokeDeviceRequest
	dec := json.NewDecoder(strings.NewReader(string(raw)))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&req); err != nil || strings.TrimSpace(req.DeviceID) == "" {
		writeRelayError(w, http.StatusBadRequest, "INVALID_REQUEST", "deviceId is required")
		return
	}
	var trailing any
	if err := dec.Decode(&trailing); !errors.Is(err, io.EOF) {
		writeRelayError(w, http.StatusBadRequest, "INVALID_REQUEST", "unexpected trailing data")
		return
	}

	revoked, err := s.store.RevokeDevice(r.Context(), ident.HostID, req.DeviceID, s.now().UnixMilli())
	if err != nil {
		s.logger.Error("revoke device failed", "hostId", ident.HostID, "deviceId", req.DeviceID, "err", err)
		writeRelayError(w, http.StatusInternalServerError, "INTERNAL_ERROR", "failed to revoke device")
		return
	}
	s.wsHub.DisconnectDevice(ident.HostID, req.DeviceID)
	s.logger.Info("device revoked", "hostId", ident.HostID, "deviceId", req.DeviceID, "revoked", revoked)

	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	if err := json.NewEncoder(w).Encode(map[string]any{
		"ok":       true,
		"hostId":   ident.HostID,
		"deviceId": req.DeviceID,
		"revoked":  revoked,
	}); err != nil {
		s.logger.Debug("encode revoke response failed", "err", err)
	}
}

func extractBearer(r *http.Request) string {
	auth := strings.TrimSpace(r.Header.Get("Authorization"))
	if len(auth) < 7 || !strings.EqualFold(auth[:7], "Bearer ") {
		return ""
	}
	return strings.TrimSpace(auth[7:])
}

func writeRelayError(w http.ResponseWriter, status int, code, message string) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	if err := json.NewEncoder(w).Encode(map[string]any{
		"code":    code,
		"message": message,
	}); err != nil {
		return
	}
}
