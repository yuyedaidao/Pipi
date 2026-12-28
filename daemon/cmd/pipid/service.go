package main

import (
	"context"
	"encoding/json"
	"encoding/xml"
	"errors"
	"flag"
	"fmt"
	"html"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
)

const (
	launchdLabel       = "com.pipi.pipid"
	launchdPlistName   = "com.pipi.pipid.plist"
	systemdServiceName = "pipid.service"
)

type serviceStatusReport struct {
	Installed   bool   `json:"installed"`
	Running     bool   `json:"running"`
	Platform    string `json:"platform"`
	ServicePath string `json:"servicePath"`
	BinaryPath  string `json:"binaryPath"`
}

func runService(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		writeErrf(stderr, "Usage: pipid service <install|uninstall|restart|status> [--json]\n")
		return 2
	}

	action := args[0]
	fs := flag.NewFlagSet("pipid service "+action, flag.ContinueOnError)
	fs.SetOutput(stderr)

	var (
		jsonOutput bool
		configPath string
	)
	fs.BoolVar(&jsonOutput, "json", false, "output structured JSON")
	fs.StringVar(&configPath, "config", "", "path to pipid config.toml")

	if err := fs.Parse(args[1:]); err != nil {
		return 2
	}

	home, err := os.UserHomeDir()
	if err != nil {
		writeErrf(stderr, "pipid service: resolve home dir failed: %v\n", err)
		return 1
	}

	execPath, err := os.Executable()
	if err != nil {
		writeErrf(stderr, "pipid service: resolve executable path failed: %v\n", err)
		return 1
	}
	if resolved, evalErr := filepath.EvalSymlinks(execPath); evalErr == nil {
		execPath = resolved
	}

	switch runtime.GOOS {
	case "darwin":
		return runDarwinService(ctx, action, home, execPath, configPath, jsonOutput, stdout, stderr)
	case "linux":
		return runLinuxService(ctx, action, home, execPath, configPath, jsonOutput, stdout, stderr)
	default:
		writeErrf(stderr, "pipid service: unsupported platform %q\n", runtime.GOOS)
		return 1
	}
}

func renderLaunchdPlist(binaryPath, logPath, envPath, configPath string) string {
	var args strings.Builder
	args.WriteString("    <string>")
	args.WriteString(html.EscapeString(binaryPath))
	args.WriteString("</string>\n")
	args.WriteString("    <string>start</string>\n")
	if strings.TrimSpace(configPath) != "" {
		args.WriteString("    <string>--config</string>\n")
		args.WriteString("    <string>")
		args.WriteString(html.EscapeString(configPath))
		args.WriteString("</string>\n")
	}
	if envPath == "" {
		envPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
	}

	return fmt.Sprintf(`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>%s</string>
  <key>ProgramArguments</key>
  <array>
%s  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>%s</string>
  <key>StandardErrorPath</key>
  <string>%s</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>%s</string>
  </dict>
</dict>
</plist>
`,
		html.EscapeString(launchdLabel),
		args.String(),
		html.EscapeString(logPath),
		html.EscapeString(logPath),
		html.EscapeString(envPath),
	)
}

func renderSystemdUnit(binaryPath, envPath, configPath string) string {
	execStart := quoteSystemdArg(binaryPath) + " start"
	if strings.TrimSpace(configPath) != "" {
		execStart += " --config " + quoteSystemdArg(configPath)
	}
	if envPath == "" {
		envPath = "/usr/local/bin:/usr/bin:/bin"
	}
	return fmt.Sprintf(`[Unit]
Description=Pipi Host Daemon (E2EE Pi & Plannotator Bridge)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=%s
Restart=always
RestartSec=3
Environment="PATH=%s"

[Install]
WantedBy=default.target
`, execStart, strings.ReplaceAll(envPath, `"`, `\"`))
}

func quoteSystemdArg(arg string) string {
	if !strings.ContainsAny(arg, " \t\"'\\") {
		return arg
	}
	escaped := strings.ReplaceAll(arg, `\`, `\\`)
	escaped = strings.ReplaceAll(escaped, `"`, `\"`)
	return `"` + escaped + `"`
}

// parseLaunchdPlistBinaryPath 从 launchd plist 内容中提取 ProgramArguments 的首个可执行文件路径。
func parseLaunchdPlistBinaryPath(content string) string {
	dec := xml.NewDecoder(strings.NewReader(content))
	awaitArray := false
	inArray := false

	for {
		tok, err := dec.Token()
		if err != nil {
			return ""
		}
		switch t := tok.(type) {
		case xml.StartElement:
			switch t.Name.Local {
			case "key":
				var keyName string
				if decErr := dec.DecodeElement(&keyName, &t); decErr != nil {
					return ""
				}
				awaitArray = strings.TrimSpace(keyName) == "ProgramArguments"
			case "array":
				if awaitArray {
					inArray = true
					awaitArray = false
				}
			case "string":
				if inArray {
					var binPath string
					if decErr := dec.DecodeElement(&binPath, &t); decErr != nil {
						return ""
					}
					return strings.TrimSpace(binPath)
				}
				awaitArray = false
			default:
				if awaitArray {
					awaitArray = false
				}
			}
		case xml.EndElement:
			if inArray && t.Name.Local == "array" {
				return ""
			}
		}
	}
}

// parseSystemdUnitBinaryPath 从 systemd unit 文件的 [Service] 段解析 ExecStart 的首个可执行文件路径。
func parseSystemdUnitBinaryPath(content string) string {
	inServiceSection := false
	for _, rawLine := range strings.Split(content, "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, ";") {
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			inServiceSection = strings.EqualFold(line, "[Service]")
			continue
		}
		if !inServiceSection {
			continue
		}
		key, val, ok := strings.Cut(line, "=")
		if !ok || strings.TrimSpace(key) != "ExecStart" {
			continue
		}
		if parsed := parseFirstSystemdArg(val); parsed != "" {
			return parsed
		}
	}
	return ""
}

// parseFirstSystemdArg 提取 ExecStart 右侧的第一个参数（支持双引号与反斜杠转义）。
func parseFirstSystemdArg(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	if s[0] == '"' {
		var b strings.Builder
		escaped := false
		for i := 1; i < len(s); i++ {
			ch := s[i]
			if escaped {
				b.WriteByte(ch)
				escaped = false
				continue
			}
			if ch == '\\' {
				escaped = true
				continue
			}
			if ch == '"' {
				return strings.TrimSpace(b.String())
			}
			b.WriteByte(ch)
		}
		return strings.TrimSpace(b.String())
	}
	fields := strings.Fields(s)
	if len(fields) == 0 {
		return ""
	}
	return fields[0]
}

// resolveConfiguredBinaryPath 读取已安装服务文件中实际记录的 binaryPath；若文件缺失或解析失败则回退到 fallback。
func resolveConfiguredBinaryPath(serviceFile string, parser func(string) string, fallback string) string {
	raw, err := os.ReadFile(serviceFile) // #nosec G304 -- serviceFile 来自用户 HOME 下受控固定路径
	if err != nil {
		return fallback
	}
	parsed := strings.TrimSpace(parser(string(raw)))
	if parsed == "" {
		return fallback
	}
	if resolved, symErr := filepath.EvalSymlinks(parsed); symErr == nil {
		return resolved
	}
	return filepath.Clean(parsed)
}

func runDarwinService(ctx context.Context, action, home, execPath, configPath string, jsonOutput bool, stdout, stderr io.Writer) int {
	plistPath := filepath.Join(home, "Library", "LaunchAgents", launchdPlistName)
	logPath := filepath.Join(home, "Library", "Logs", "pipid.log")
	uidDomain := "gui/" + strconv.Itoa(os.Getuid())
	serviceTarget := uidDomain + "/" + launchdLabel

	status := func() serviceStatusReport {
		_, statErr := os.Stat(plistPath)
		installed := statErr == nil
		running := false
		configuredBin := execPath
		if installed {
			configuredBin = resolveConfiguredBinaryPath(plistPath, parseLaunchdPlistBinaryPath, execPath)
			cmd := exec.CommandContext(ctx, "launchctl", "print", serviceTarget) // #nosec G204 -- fixed launchctl subcommand with numeric uid domain
			if out, runErr := cmd.CombinedOutput(); runErr == nil && strings.Contains(string(out), "state = running") {
				running = true
			}
		}
		return serviceStatusReport{
			Installed:   installed,
			Running:     running,
			Platform:    "darwin",
			ServicePath: plistPath,
			BinaryPath:  configuredBin,
		}
	}

	switch action {
	case "status":
		return writeServiceStatus(stdout, status(), jsonOutput)
	case "install":
		if err := os.MkdirAll(filepath.Dir(plistPath), 0o700); err != nil {
			writeErrf(stderr, "pipid service install: create LaunchAgents dir failed: %v\n", err)
			return 1
		}
		if err := os.MkdirAll(filepath.Dir(logPath), 0o700); err != nil {
			writeErrf(stderr, "pipid service install: create Logs dir failed: %v\n", err)
			return 1
		}
		plistContent := renderLaunchdPlist(execPath, logPath, os.Getenv("PATH"), configPath)
		if err := os.WriteFile(plistPath, []byte(plistContent), 0o600); err != nil {
			writeErrf(stderr, "pipid service install: write plist failed: %v\n", err)
			return 1
		}
		// 若已加载则先 bootout，忽略不存在错误。
		ignoreCmdError(exec.CommandContext(ctx, "launchctl", "bootout", serviceTarget)) // #nosec G204 -- fixed launchctl args
		bootCmd := exec.CommandContext(ctx, "launchctl", "bootstrap", uidDomain, plistPath) // #nosec G204 -- fixed launchctl args with local plist path
		if out, err := bootCmd.CombinedOutput(); err != nil {
			writeErrf(stderr, "pipid service install: launchctl bootstrap failed: %v (%s)\n", err, strings.TrimSpace(string(out)))
			return 1
		}
		return writeServiceStatus(stdout, status(), jsonOutput)
	case "uninstall":
		ignoreCmdError(exec.CommandContext(ctx, "launchctl", "bootout", serviceTarget)) // #nosec G204 -- fixed launchctl args
		if err := os.Remove(plistPath); err != nil && !errors.Is(err, os.ErrNotExist) {
			writeErrf(stderr, "pipid service uninstall: remove plist failed: %v\n", err)
			return 1
		}
		return writeServiceStatus(stdout, status(), jsonOutput)
	case "restart":
		kickCmd := exec.CommandContext(ctx, "launchctl", "kickstart", "-k", serviceTarget) // #nosec G204 -- fixed launchctl args
		if out, err := kickCmd.CombinedOutput(); err != nil {
			writeErrf(stderr, "pipid service restart: launchctl kickstart failed: %v (%s)\n", err, strings.TrimSpace(string(out)))
			return 1
		}
		return writeServiceStatus(stdout, status(), jsonOutput)
	default:
		writeErrf(stderr, "pipid service: unknown action %q (expected install, uninstall, restart, or status)\n", action)
		return 2
	}
}

func runLinuxService(ctx context.Context, action, home, execPath, configPath string, jsonOutput bool, stdout, stderr io.Writer) int {
	unitPath := filepath.Join(home, ".config", "systemd", "user", systemdServiceName)

	status := func() serviceStatusReport {
		_, statErr := os.Stat(unitPath)
		installed := statErr == nil
		running := false
		configuredBin := execPath
		if installed {
			configuredBin = resolveConfiguredBinaryPath(unitPath, parseSystemdUnitBinaryPath, execPath)
			cmd := exec.CommandContext(ctx, "systemctl", "--user", "is-active", "--quiet", systemdServiceName) // #nosec G204 -- fixed systemctl args
			if err := cmd.Run(); err == nil {
				running = true
			}
		}
		return serviceStatusReport{
			Installed:   installed,
			Running:     running,
			Platform:    "linux",
			ServicePath: unitPath,
			BinaryPath:  configuredBin,
		}
	}

	switch action {
	case "status":
		return writeServiceStatus(stdout, status(), jsonOutput)
	case "install":
		if err := os.MkdirAll(filepath.Dir(unitPath), 0o700); err != nil {
			writeErrf(stderr, "pipid service install: create systemd user dir failed: %v\n", err)
			return 1
		}
		unitContent := renderSystemdUnit(execPath, os.Getenv("PATH"), configPath)
		if err := os.WriteFile(unitPath, []byte(unitContent), 0o600); err != nil {
			writeErrf(stderr, "pipid service install: write unit failed: %v\n", err)
			return 1
		}
		if out, err := exec.CommandContext(ctx, "systemctl", "--user", "daemon-reload").CombinedOutput(); err != nil { // #nosec G204 -- fixed systemctl args
			writeErrf(stderr, "pipid service install: daemon-reload failed: %v (%s)\n", err, strings.TrimSpace(string(out)))
			return 1
		}
		if out, err := exec.CommandContext(ctx, "systemctl", "--user", "enable", "--now", systemdServiceName).CombinedOutput(); err != nil { // #nosec G204 -- fixed systemctl args
			writeErrf(stderr, "pipid service install: enable failed: %v (%s)\n", err, strings.TrimSpace(string(out)))
			return 1
		}
		return writeServiceStatus(stdout, status(), jsonOutput)
	case "uninstall":
		ignoreCmdError(exec.CommandContext(ctx, "systemctl", "--user", "disable", "--now", systemdServiceName)) // #nosec G204 -- fixed systemctl args
		if err := os.Remove(unitPath); err != nil && !errors.Is(err, os.ErrNotExist) {
			writeErrf(stderr, "pipid service uninstall: remove unit failed: %v\n", err)
			return 1
		}
		ignoreCmdError(exec.CommandContext(ctx, "systemctl", "--user", "daemon-reload")) // #nosec G204 -- fixed systemctl args
		return writeServiceStatus(stdout, status(), jsonOutput)
	case "restart":
		if out, err := exec.CommandContext(ctx, "systemctl", "--user", "restart", systemdServiceName).CombinedOutput(); err != nil { // #nosec G204 -- fixed systemctl args
			writeErrf(stderr, "pipid service restart: restart failed: %v (%s)\n", err, strings.TrimSpace(string(out)))
			return 1
		}
		return writeServiceStatus(stdout, status(), jsonOutput)
	default:
		writeErrf(stderr, "pipid service: unknown action %q (expected install, uninstall, restart, or status)\n", action)
		return 2
	}
}

func ignoreCmdError(cmd *exec.Cmd) {
	if err := cmd.Run(); err != nil {
		return
	}
}

func writeServiceStatus(stdout io.Writer, report serviceStatusReport, jsonOutput bool) int {
	if jsonOutput {
		raw, err := json.Marshal(report)
		if err != nil {
			return 1
		}
		if _, werr := fmt.Fprintf(stdout, "%s\n", string(raw)); werr != nil {
			return 1
		}
		return 0
	}
	state := "stopped"
	if report.Running {
		state = "running"
	} else if !report.Installed {
		state = "not installed"
	}
	if _, err := fmt.Fprintf(stdout,
		"Service (%s): %s\n  Installed: %v\n  Path:      %s\n  Binary:    %s\n",
		report.Platform, state, report.Installed, report.ServicePath, report.BinaryPath,
	); err != nil {
		return 1
	}
	return 0
}
