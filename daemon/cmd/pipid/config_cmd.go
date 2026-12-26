package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/yuyedaidao/Pipi/daemon/internal/agent"
	"github.com/yuyedaidao/Pipi/daemon/internal/config"
)

type configShowReport struct {
	ConfigPath   string   `json:"configPath"`
	HostID       string   `json:"hostId"`
	HostName     string   `json:"hostName"`
	RelayURL     string   `json:"relayUrl"`
	AllowedRoots []string `json:"allowedRoots"`
}

func runConfig(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		writeErrf(stderr, "Usage: pipid config <show|allow|set-relay> [flags]\n")
		return 2
	}

	action := args[0]
	fs := flag.NewFlagSet("pipid config "+action, flag.ContinueOnError)
	fs.SetOutput(stderr)

	var (
		configPath string
		jsonOutput bool
	)
	fs.StringVar(&configPath, "config", "", "path to pipid config.toml")
	fs.BoolVar(&jsonOutput, "json", false, "output structured JSON")

	if err := fs.Parse(args[1:]); err != nil {
		return 2
	}

	resolvedConfigPath := configPath
	if strings.TrimSpace(resolvedConfigPath) == "" {
		var err error
		resolvedConfigPath, err = config.DefaultConfigPath()
		if err != nil {
			writeErrf(stderr, "pipid config: resolve config path failed: %v\n", err)
			return 1
		}
	} else {
		var err error
		resolvedConfigPath, err = config.ExpandPath(resolvedConfigPath)
		if err != nil {
			writeErrf(stderr, "pipid config: expand config path failed: %v\n", err)
			return 1
		}
	}

	cfg, _, err := config.LoadOrInit(resolvedConfigPath)
	if err != nil {
		writeErrf(stderr, "pipid config: load config failed: %v\n", err)
		return 1
	}

	switch action {
	case "show":
		return writeConfigReport(stdout, configShowReport{
			ConfigPath:   resolvedConfigPath,
			HostID:       cfg.Host.ID,
			HostName:     cfg.Host.Name,
			RelayURL:     cfg.Relay.URL,
			AllowedRoots: cfg.Paths.AllowedRoots,
		}, jsonOutput)

	case "allow":
		if fs.NArg() != 1 {
			writeErrf(stderr, "Usage: pipid config allow [--config path] [--json] <dir>\n")
			return 2
		}
		targetRaw := strings.TrimSpace(fs.Arg(0))
		expanded, expErr := config.ExpandPath(targetRaw)
		if expErr != nil {
			writeErrf(stderr, "pipid config allow: %v\n", expErr)
			return 1
		}
		absDir, absErr := filepath.Abs(expanded)
		if absErr != nil {
			writeErrf(stderr, "pipid config allow: resolve abs path failed: %v\n", absErr)
			return 1
		}
		canonicalDir, symErr := filepath.EvalSymlinks(absDir)
		if symErr != nil {
			writeErrf(stderr, "pipid config allow: resolve directory %q failed: %v\n", absDir, symErr)
			return 1
		}
		canonicalDir = filepath.Clean(canonicalDir)
		info, statErr := os.Stat(canonicalDir) // #nosec G703 -- canonicalDir resolved via EvalSymlinks from explicit local CLI arg
		if statErr != nil || !info.IsDir() {
			writeErrf(stderr, "pipid config allow: %q is not an accessible directory\n", canonicalDir)
			return 1
		}
		if agent.IsSensitivePath(canonicalDir) {
			writeErrf(stderr, "pipid config allow: refusing to allow protected sensitive directory %q\n", canonicalDir)
			return 1
		}

		if !slices.Contains(cfg.Paths.AllowedRoots, canonicalDir) {
			cfg.Paths.AllowedRoots = append(cfg.Paths.AllowedRoots, canonicalDir)
			if saveErr := config.SaveConfig(resolvedConfigPath, cfg); saveErr != nil {
				writeErrf(stderr, "pipid config allow: save config failed: %v\n", saveErr)
				return 1
			}
		}
		return writeConfigReport(stdout, configShowReport{
			ConfigPath:   resolvedConfigPath,
			HostID:       cfg.Host.ID,
			HostName:     cfg.Host.Name,
			RelayURL:     cfg.Relay.URL,
			AllowedRoots: cfg.Paths.AllowedRoots,
		}, jsonOutput)

	case "set-relay":
		if fs.NArg() != 1 {
			writeErrf(stderr, "Usage: pipid config set-relay [--config path] [--json] <url>\n")
			return 2
		}
		rawURL := strings.TrimSpace(fs.Arg(0))
		parsed, parseErr := url.Parse(rawURL)
		if parseErr != nil || (parsed.Scheme != "http" && parsed.Scheme != "https") || parsed.Host == "" {
			writeErrf(stderr, "pipid config set-relay: invalid relay URL %q (must start with http:// or https://)\n", rawURL)
			return 2
		}
		cfg.Relay.URL = rawURL
		if saveErr := config.SaveConfig(resolvedConfigPath, cfg); saveErr != nil {
			writeErrf(stderr, "pipid config set-relay: save config failed: %v\n", saveErr)
			return 1
		}
		return writeConfigReport(stdout, configShowReport{
			ConfigPath:   resolvedConfigPath,
			HostID:       cfg.Host.ID,
			HostName:     cfg.Host.Name,
			RelayURL:     cfg.Relay.URL,
			AllowedRoots: cfg.Paths.AllowedRoots,
		}, jsonOutput)

	default:
		writeErrf(stderr, "pipid config: unknown action %q (expected show, allow, or set-relay)\n", action)
		return 2
	}
}

func writeConfigReport(stdout io.Writer, report configShowReport, jsonOutput bool) int {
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
	if _, err := fmt.Fprintf(stdout,
		"Config: %s\n  Host:          %s (%s)\n  Relay:         %s\n  Allowed Roots: %s\n",
		report.ConfigPath, report.HostName, report.HostID, report.RelayURL, strings.Join(report.AllowedRoots, ", "),
	); err != nil {
		return 1
	}
	return 0
}
