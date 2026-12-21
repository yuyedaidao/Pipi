// Package main 提供 pipid 跨平台宿主机守护进程的 CLI 入口。
package main

import (
	"fmt"
	"io"
	"os"
)

// Version 为构建期注入的版本号，默认 dev。
var Version = "0.1.0-dev"

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}

// run 分发 pipid 子命令并返回退出码，便于单元测试与后续逐步接入具体实现。
func run(args []string, stdout, stderr io.Writer) int {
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
	case "start", "pair", "doctor", "devices":
		// M1-04 将实现配置、SQLite 与 pair/doctor/devices；M1-05~M1-07 接入完整运行态。
		if _, err := fmt.Fprintf(stderr, "pipid %s: subcommand %q is scheduled for M1-04+\n", Version, args[0]); err != nil {
			return 1
		}
		return 1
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
  doctor    Run local environment and connectivity diagnostics
  version   Print pipid version
`
	_, err := io.WriteString(w, usage)
	return err
}
