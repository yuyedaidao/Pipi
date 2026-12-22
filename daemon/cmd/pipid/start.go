package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"os/exec"
	"strings"
	"sync"
	"time"

	"github.com/yuyedaidao/Pipi/daemon/internal/agent"
	"github.com/yuyedaidao/Pipi/daemon/internal/config"
	"github.com/yuyedaidao/Pipi/daemon/internal/hub"
	"github.com/yuyedaidao/Pipi/daemon/internal/plannotator"
	"github.com/yuyedaidao/Pipi/daemon/internal/power"
	"github.com/yuyedaidao/Pipi/daemon/internal/push"
	"github.com/yuyedaidao/Pipi/daemon/internal/store"
	"github.com/yuyedaidao/Pipi/daemon/internal/transport"
)

const daemonShutdownTimeout = 5 * time.Second

func runStart(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("pipid start", flag.ContinueOnError)
	fs.SetOutput(stderr)

	var (
		configPath string
		relayURL   string
		logLevel   string
	)
	fs.StringVar(&configPath, "config", "", "path to pipid config.toml")
	fs.StringVar(&relayURL, "relay-url", "", "override relay.url from config")
	fs.StringVar(&logLevel, "log-level", "info", "log level: debug, info, warn, error")

	if err := fs.Parse(args); err != nil {
		return 2
	}

	level, err := parseLogLevel(logLevel)
	if err != nil {
		writeErrf(stderr, "pipid start: %v\n", err)
		return 2
	}

	cfg, _, err := config.LoadOrInit(configPath)
	if err != nil {
		writeErrf(stderr, "pipid start: load config failed: %v\n", err)
		return 1
	}
	if strings.TrimSpace(relayURL) != "" {
		cfg.Relay.URL = strings.TrimSpace(relayURL)
	}

	hostToken, err := config.LoadRelayToken(cfg.Relay.TokenPath)
	if err != nil {
		writeErrf(stderr, "pipid start: load relay token failed: %v\n", err)
		return 1
	}
	if hostToken == "" {
		writeErrf(stderr, "pipid start: host is not paired yet (missing relay token at %s); please run `pipid pair` first\n", cfg.Relay.TokenPath)
		return 1
	}

	redactor := config.NewRedactingHandler(
		slog.NewJSONHandler(stderr, &slog.HandlerOptions{Level: level}),
		hostToken,
	)
	logger := slog.New(redactor)

	st, err := store.Open(cfg.DBPath())
	if err != nil {
		writeErrf(stderr, "pipid start: open sqlite store failed: %v\n", err)
		return 1
	}
	defer func() {
		if closeErr := st.Close(); closeErr != nil {
			logger.Warn("close sqlite store failed", "err", closeErr)
		}
	}()

	relayClient, err := transport.NewRelayClient(cfg.Relay.URL, nil)
	if err != nil {
		writeErrf(stderr, "pipid start: invalid relay url: %v\n", err)
		return 1
	}

	pushSender, err := push.NewHTTPRelaySender(cfg.Relay.URL, hostToken, nil)
	if err != nil {
		writeErrf(stderr, "pipid start: init push sender failed: %v\n", err)
		return 1
	}
	pushTrigger := push.NewTrigger(push.TriggerOptions{
		HostID:       cfg.Host.ID,
		HostName:     cfg.Host.Name,
		Sender:       pushSender,
		DedupStore:   st,
		DeviceLister: st,
		Logger:       logger,
	})
	pushNotifier := hub.PushTriggerAdapter{
		PlannotatorOpened: func(pctx context.Context, projectName string, sessionID *string, reviewID string) (string, error) {
			outcome, pErr := pushTrigger.NotifyPlannotatorOpened(pctx, projectName, sessionID, reviewID)
			return string(outcome), pErr
		},
		UIRequest: func(pctx context.Context, projectName, sessionID, requestID string) (string, error) {
			outcome, pErr := pushTrigger.NotifyUIRequest(pctx, projectName, sessionID, requestID)
			return string(outcome), pErr
		},
		TaskFinished: func(pctx context.Context, projectName, sessionID string, isError bool, duration time.Duration) (string, error) {
			outcome, pErr := pushTrigger.NotifyTaskFinished(pctx, projectName, sessionID, isError, duration)
			return string(outcome), pErr
		},
	}

	sleepGuard := power.NewSleepGuard(power.Options{
		Enabled:   cfg.Power.PreventSleep,
		IdleGrace: time.Duration(cfg.Power.IdleGraceSeconds) * time.Second,
		Logger:    logger,
	})

	provider := agent.NewPiRPCProvider(agent.PiRPCOptions{
		PiBinary:     cfg.Paths.PiBinary,
		AllowedRoots: cfg.Paths.AllowedRoots,
		Logger:       logger,
	})

	// 通过指针闭包解开 Watcher 与 Hub 之间的双向依赖（HasActiveWork / MatchPlannotatorSession）。
	var (
		hubMu   sync.RWMutex
		hubInst *hub.Hub
	)
	plannotatorAvailable := isExecutableAvailable(cfg.Paths.PlannotatorBinary)
	watcher := plannotator.NewWatcher(plannotator.WatcherOptions{
		Binary: cfg.Paths.PlannotatorBinary,
		IsBusy: func() bool {
			hubMu.RLock()
			h := hubInst
			hubMu.RUnlock()
			return h != nil && h.HasActiveWork()
		},
		MatchSession: func(entry plannotator.SessionEntry) *string {
			hubMu.RLock()
			h := hubInst
			hubMu.RUnlock()
			if h == nil {
				return nil
			}
			return h.MatchPlannotatorSession(entry)
		},
		Logger: logger,
	})

	adapter, err := plannotator.NewAdapter(plannotator.AdapterOptions{
		Lookup: watcher,
		Logger: logger,
	})
	if err != nil {
		writeErrf(stderr, "pipid start: init plannotator adapter failed: %v\n", err)
		return 1
	}

	h := hub.New(hub.Options{
		HostID:               cfg.Host.ID,
		HostName:             cfg.Host.Name,
		AllowedRoots:         cfg.Paths.AllowedRoots,
		PlannotatorAvailable: plannotatorAvailable,
		Store:                st,
		Provider:             provider,
		Watcher:              watcher,
		Adapter:              adapter,
		Push:                 pushNotifier,
		SleepGuard:           sleepGuard,
		Logger:               logger,
	})
	hubMu.Lock()
	hubInst = h
	hubMu.Unlock()

	runner, err := hub.NewRunner(hub.RunnerOptions{
		HostID:    cfg.Host.ID,
		HostToken: hostToken,
		Hub:       h,
		Store:     st,
		Dialer:    relayClient,
		Logger:    logger,
	})
	if err != nil {
		writeErrf(stderr, "pipid start: init runner failed: %v\n", err)
		return 1
	}

	if _, werr := fmt.Fprintf(stdout,
		"pipid %s starting (host=%s id=%s relay=%s plannotator=%v)\n",
		Version, cfg.Host.Name, cfg.Host.ID, cfg.Relay.URL, plannotatorAvailable,
	); werr != nil {
		return 1
	}

	var bgWG sync.WaitGroup
	if plannotatorAvailable {
		bgWG.Add(1)
		go func() {
			defer bgWG.Done()
			if runErr := watcher.Run(ctx); runErr != nil && !errors.Is(runErr, context.Canceled) {
				logger.Warn("plannotator watcher exited with error", "err", runErr)
			}
		}()
	} else {
		logger.Warn("plannotator binary not found; plan review watcher disabled", "binary", cfg.Paths.PlannotatorBinary)
	}

	h.Start(ctx)

	runErr := runner.Run(ctx)

	// 优雅停机：先停 Watcher，再回收所有 Pi RPC 子进程与防休眠断言。
	watcher.Close()
	bgWG.Wait()

	shutdownCtx, shutdownCancel := context.WithTimeout(context.Background(), daemonShutdownTimeout)
	defer shutdownCancel()
	if closeErr := h.Close(shutdownCtx); closeErr != nil {
		logger.Warn("hub graceful shutdown returned error", "err", closeErr)
	}

	if runErr != nil && !errors.Is(runErr, context.Canceled) {
		writeErrf(stderr, "pipid start: daemon exited with error: %v\n", runErr)
		return 1
	}
	return 0
}

func parseLogLevel(raw string) (slog.Level, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "debug":
		return slog.LevelDebug, nil
	case "info", "":
		return slog.LevelInfo, nil
	case "warn", "warning":
		return slog.LevelWarn, nil
	case "error":
		return slog.LevelError, nil
	default:
		return slog.LevelInfo, fmt.Errorf("invalid --log-level %q (expected debug|info|warn|error)", raw)
	}
}

func isExecutableAvailable(path string) bool {
	trimmed := strings.TrimSpace(path)
	if trimmed == "" {
		return false
	}
	_, err := exec.LookPath(trimmed)
	return err == nil
}
