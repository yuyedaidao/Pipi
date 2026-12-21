// Package main 提供 pipi-relay 零知识 E2EE 中继与集中 APNs 网关的 CLI 入口。
package main

import (
	"flag"
	"fmt"
	"io"
	"os"
)

// Version 为构建期注入的版本号，默认 dev。
var Version = "0.1.0-dev"

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}

// run 解析命令行参数并执行对应动作，返回进程退出码，便于单元测试覆盖。
func run(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("pipi-relay", flag.ContinueOnError)
	fs.SetOutput(stderr)

	var (
		showVersion bool
		configPath  string
	)
	fs.BoolVar(&showVersion, "version", false, "print pipi-relay version and exit")
	fs.StringVar(&configPath, "config", "", "path to pipi-relay config.toml")

	if err := fs.Parse(args); err != nil {
		return 2
	}

	if showVersion || (fs.NArg() > 0 && fs.Arg(0) == "version") {
		if _, err := fmt.Fprintf(stdout, "pipi-relay %s\n", Version); err != nil {
			return 1
		}
		return 0
	}

	// M1-03 将在此接入配对撮合、WSS 盲路由与集中 APNs 网关。
	if _, err := fmt.Fprintf(stderr, "pipi-relay %s: server runtime will be implemented in M1-03 (config=%q)\n", Version, configPath); err != nil {
		return 1
	}
	return 1
}
