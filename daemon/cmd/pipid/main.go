// Package main 提供 pipid 跨平台宿主机守护进程的 CLI 入口。
package main

import (
	"context"
	"fmt"
	"io"
	"os"
	"os/signal"
	"syscall"
)

// Version 为构建期注入的版本号，默认 0.1.0-dev。
var Version = "0.1.0-dev"

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	os.Exit(runWithContext(ctx, os.Args[1:], os.Stdout, os.Stderr))
}

// run 分发 pipid 子命令并返回退出码，便于单元测试直接调用。
func run(args []string, stdout, stderr io.Writer) int {
	return runWithContext(context.Background(), args, stdout, stderr)
}

func runWithContext(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		if err := printUsage(stderr); err != nil {
			return 1
		}
		return 2
	}

	switch args[0] {
	case "version", "--version", "-v":
		if _, err := fmt.Fprintf(stdout, "pipid %s\n", Version); err != nil {
			return 1
		}
		return 0
	case "help", "--help", "-h":
		if err := printUsage(stdout); err != nil {
			return 1
		}
		return 0
	case "pair":
		return runPair(ctx, args[1:], stdout, stderr)
	case "devices":
		return runDevices(ctx, args[1:], stdout, stderr)
	case "doctor":
		return runDoctor(ctx, args[1:], stdout, stderr)
	case "service":
		return runService(ctx, args[1:], stdout, stderr)
	case "config":
		return runConfig(args[1:], stdout, stderr)
	case "start":
		return runStart(ctx, args[1:], stdout, stderr)
	default:
		if _, err := fmt.Fprintf(stderr, "pipid: unknown subcommand %q\n", args[0]); err != nil {
			return 1
		}
		if err := printUsage(stderr); err != nil {
			return 1
		}
		return 2
	}
}

func printUsage(w io.Writer) error {
	const usage = `Usage: pipid <command> [args]

Commands:
  start     Start the Pipi host daemon
  pair      Generate a one-time E2EE pairing QR code
  devices   List or revoke paired mobile devices
  service   Manage launchd/systemd background daemon service
  config    View or update host configuration (allowed roots, relay URL)
  doctor    Run local environment and connectivity diagnostics
  version   Print pipid version
`
	_, err := io.WriteString(w, usage)
	return err
}
