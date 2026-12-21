// Package main 提供 pipi-relay 零知识 E2EE 中继与集中 APNs 网关的 CLI 入口。
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"
)

// Version 为构建期注入的版本号，默认 0.1.0-dev。
var Version = "0.1.0-dev"

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	os.Exit(runWithContext(ctx, os.Args[1:], os.Stdout, os.Stderr))
}

// run 保持无上下文签名的兼容入口，便于单测直接调用。
func run(args []string, stdout, stderr io.Writer) int {
	return runWithContext(context.Background(), args, stdout, stderr)
}

// runWithContext 解析命令行参数、加载配置并运行 pipi-relay HTTP/WSS 服务，支持优雅退出。
func runWithContext(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("pipi-relay", flag.ContinueOnError)
	fs.SetOutput(stderr)

	var (
		showVersion bool
		configPath  string
		listenAddr  string
		dataDir     string
	)
	fs.BoolVar(&showVersion, "version", false, "print pipi-relay version and exit")
	fs.StringVar(&configPath, "config", "", "path to pipi-relay config.toml")
	fs.StringVar(&listenAddr, "listen", "", "override server.listen address")
	fs.StringVar(&dataDir, "data-dir", "", "override server.data_dir path")

	if err := fs.Parse(args); err != nil {
		return 2
	}

	if showVersion || (fs.NArg() > 0 && fs.Arg(0) == "version") {
		if _, err := fmt.Fprintf(stdout, "pipi-relay %s\n", Version); err != nil {
			return 1
		}
		return 0
	}

	var (
		cfg Config
		err error
	)
	if configPath != "" {
		cfg, err = LoadConfig(configPath)
		if err != nil {
			if _, werr := fmt.Fprintf(stderr, "pipi-relay: load config failed: %v\n", err); werr != nil {
				return 1
			}
			return 1
		}
	} else {
		cfg = DefaultConfig()
	}
	if listenAddr != "" {
		cfg.Server.Listen = listenAddr
	}
	if dataDir != "" {
		cfg.Server.DataDir = dataDir
	}
	if err := cfg.Validate(); err != nil {
		if _, werr := fmt.Fprintf(stderr, "pipi-relay: invalid config: %v\n", err); werr != nil {
			return 1
		}
		return 1
	}

	logger := slog.New(slog.NewJSONHandler(stderr, &slog.HandlerOptions{
		Level: slog.LevelInfo,
	}))

	relaySrv, err := NewRelayServer(cfg, ServerOptions{
		Logger: logger,
	})
	if err != nil {
		logger.Error("initialize relay server failed", "err", err)
		return 1
	}
	defer func() {
		if closeErr := relaySrv.Close(); closeErr != nil {
			logger.Warn("close relay server error", "err", closeErr)
		}
	}()

	ln, err := net.Listen("tcp", cfg.Server.Listen)
	if err != nil {
		logger.Error("listen failed", "listen", cfg.Server.Listen, "err", err)
		return 1
	}

	httpSrv := &http.Server{
		Handler:           relaySrv.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       120 * time.Second,
	}

	errCh := make(chan error, 1)
	go func() {
		logger.Info("pipi-relay listening",
			"version", Version,
			"listen", ln.Addr().String(),
			"apnsEnabled", relaySrv.apnsEnabled,
		)
		if serveErr := httpSrv.Serve(ln); serveErr != nil && !errors.Is(serveErr, http.ErrServerClosed) {
			errCh <- serveErr
			return
		}
		errCh <- nil
	}()

	select {
	case <-ctx.Done():
		logger.Info("pipi-relay shutting down")
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		if shutErr := httpSrv.Shutdown(shutdownCtx); shutErr != nil {
			logger.Warn("http server shutdown error", "err", shutErr)
		}
		if serveErr := <-errCh; serveErr != nil {
			logger.Error("http serve error during shutdown", "err", serveErr)
			return 1
		}
		return 0
	case serveErr := <-errCh:
		if serveErr != nil {
			logger.Error("http server exited unexpectedly", "err", serveErr)
			return 1
		}
		return 0
	}
}
