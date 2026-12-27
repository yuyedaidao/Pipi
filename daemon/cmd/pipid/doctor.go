package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"time"

	"github.com/yuyedaidao/Pipi/daemon/internal/config"
	"github.com/yuyedaidao/Pipi/daemon/internal/plannotator"
	"github.com/yuyedaidao/Pipi/daemon/internal/store"
	"github.com/yuyedaidao/Pipi/daemon/internal/transport"
)

type doctorCheck struct {
	Name   string `json:"name"`
	Status string `json:"status"` // "PASS", "WARN", "FAIL"
	Detail string `json:"detail"`
}

type doctorReport struct {
	OK                 bool          `json:"ok"`
	RelayURL           string        `json:"relayUrl,omitempty"`
	HostID             string        `json:"hostId,omitempty"`
	PairedDevices      int           `json:"pairedDevices"`
	AllowedRoots       []string      `json:"allowedRoots,omitempty"`
	PlannotatorSources []string      `json:"plannotatorSources,omitempty"`
	Checks             []doctorCheck `json:"checks"`
}

func runDoctor(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("pipid doctor", flag.ContinueOnError)
	fs.SetOutput(stderr)

	var (
		configPath string
		skipRelay  bool
		jsonOutput bool
	)
	fs.StringVar(&configPath, "config", "", "path to pipid config.toml")
	fs.BoolVar(&skipRelay, "skip-relay", false, "skip pipi-relay /healthz connectivity probe")
	fs.BoolVar(&jsonOutput, "json", false, "output structured JSON")

	if err := fs.Parse(args); err != nil {
		return 2
	}

	if configPath == "" {
		var err error
		configPath, err = config.DefaultConfigPath()
		if err != nil {
			writeErrf(stderr, "pipid doctor: %v\n", err)
			return 1
		}
	}

	report := doctorReport{Checks: make([]doctorCheck, 0)}
	add := func(name, status, detail string) {
		report.Checks = append(report.Checks, doctorCheck{Name: name, Status: status, Detail: detail})
	}

	// 1. 配置文件与 0600 权限检查。
	cfg, cfgErr := config.LoadConfig(configPath)
	if cfgErr != nil {
		add("config", "FAIL", cfgErr.Error())
		return renderDoctorReport(stdout, report, jsonOutput)
	}
	report.RelayURL = cfg.Relay.URL
	report.HostID = cfg.Host.ID
	report.AllowedRoots = cfg.Paths.AllowedRoots
	add("config", "PASS", fmt.Sprintf("loaded %s (0600 ok, hostId=%s)", configPath, cfg.Host.ID))

	// 2. 宿主机 X25519 私钥 0600 权限与可读性检查。
	kp, keyErr := config.LoadOrGenerateHostKey(cfg.Host.KeyPath)
	if keyErr != nil {
		add("host_key", "FAIL", keyErr.Error())
	} else {
		add("host_key", "PASS", fmt.Sprintf("0600 ok (pub=%s...)", kp.PublicKeyBase64URL()[:12]))
	}

	// 3. 中继宿主机令牌权限检查（未配对前允许不存在）。
	tok, tokErr := config.LoadRelayToken(cfg.Relay.TokenPath)
	switch {
	case tokErr != nil:
		add("relay_token", "FAIL", tokErr.Error())
	case tok == "":
		add("relay_token", "WARN", "not paired yet; run `pipid pair` to register with relay")
	default:
		add("relay_token", "PASS", "0600 ok ([REDACTED])")
	}

	// 4. SQLite 持久化库与已配对设备检查。
	st, dbErr := store.Open(cfg.DBPath())
	if dbErr != nil {
		add("sqlite", "FAIL", dbErr.Error())
	} else {
		if pingErr := st.Ping(ctx); pingErr != nil {
			add("sqlite", "FAIL", pingErr.Error())
		} else if permErr := config.CheckPrivateFilePerms(cfg.DBPath()); permErr != nil {
			add("sqlite", "FAIL", permErr.Error())
		} else if devs, listErr := st.ListPairedDevices(ctx, false); listErr != nil {
			add("sqlite", "FAIL", listErr.Error())
		} else {
			report.PairedDevices = len(devs)
			add("sqlite", "PASS", fmt.Sprintf("ok (0600, activeDevices=%d)", len(devs)))
		}
		if closeErr := st.Close(); closeErr != nil {
			add("sqlite_close", "WARN", closeErr.Error())
		}
	}

	// 5. allowed_roots 白名单目录存在性与软链规范化检查。
	validRoots := 0
	for _, root := range cfg.Paths.AllowedRoots {
		resolved, evalErr := filepath.EvalSymlinks(root)
		if evalErr != nil {
			add("allowed_root", "FAIL", fmt.Sprintf("%s: %v", root, evalErr))
			continue
		}
		info, statErr := os.Stat(resolved)
		if statErr != nil || !info.IsDir() {
			add("allowed_root", "FAIL", fmt.Sprintf("%s is not an accessible directory", resolved))
			continue
		}
		validRoots++
	}
	if validRoots == len(cfg.Paths.AllowedRoots) {
		add("allowed_roots", "PASS", fmt.Sprintf("%d directory(s) verified", validRoots))
	}

	// 6. Pi 与 Plannotator 双源探测检查（同时检测 @plannotator/pi-extension 与独立 CLI，明确指明命中来源）。
	addBinaryCheck(add, "pi_binary", cfg.Paths.PiBinary, "pi", true)
	plannotatorAvail := plannotator.DetectAvailability(cfg.Paths.PlannotatorBinary)
	if len(plannotatorAvail.Sources) > 0 {
		report.PlannotatorSources = plannotatorAvail.Sources
	}
	if plannotatorAvail.Available() {
		add("plannotator", "PASS", plannotatorAvail.Summary())
	} else {
		add("plannotator", "WARN", plannotatorAvail.Summary())
	}

	// 7. pipi-relay /healthz 连通性检查。
	if skipRelay {
		add("relay_healthz", "WARN", "skipped by --skip-relay")
	} else {
		client, cliErr := transport.NewRelayClient(cfg.Relay.URL, nil)
		if cliErr != nil {
			add("relay_healthz", "FAIL", cliErr.Error())
		} else {
			probeCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
			hz, hzErr := client.Healthz(probeCtx)
			cancel()
			if hzErr != nil {
				add("relay_healthz", "FAIL", hzErr.Error())
			} else if !hz.OK {
				add("relay_healthz", "FAIL", "relay /healthz returned ok=false")
			} else {
				add("relay_healthz", "PASS", fmt.Sprintf("%s ok (version=%s apnsEnabled=%v)", cfg.Relay.URL, hz.Version, hz.APNsEnabled))
			}
		}
	}

	return renderDoctorReport(stdout, report, jsonOutput)
}

func addBinaryCheck(add func(name, status, detail string), checkName, configuredPath, fallbackName string, required bool) {
	path := configuredPath
	if path != "" {
		if info, err := os.Stat(path); err == nil && !info.IsDir() && info.Mode().Perm()&0o111 != 0 {
			add(checkName, "PASS", path)
			return
		}
	}
	if lookedUp, err := exec.LookPath(fallbackName); err == nil {
		add(checkName, "PASS", lookedUp)
		return
	}
	status := "WARN"
	if required {
		status = "FAIL"
	}
	add(checkName, status, fmt.Sprintf("executable %q not found (configured=%q)", fallbackName, configuredPath))
}

func renderDoctorReport(stdout io.Writer, report doctorReport, jsonOutput bool) int {
	failed := 0
	for _, c := range report.Checks {
		if c.Status == "FAIL" {
			failed++
		}
	}
	report.OK = failed == 0

	if jsonOutput {
		raw, err := json.Marshal(report)
		if err != nil {
			return 1
		}
		if _, werr := fmt.Fprintf(stdout, "%s\n", string(raw)); werr != nil {
			return 1
		}
		if failed > 0 {
			return 1
		}
		return 0
	}

	for _, c := range report.Checks {
		if _, err := fmt.Fprintf(stdout, "[%s] %-18s %s\n", c.Status, c.Name, c.Detail); err != nil {
			return 1
		}
	}
	if failed > 0 {
		if _, err := fmt.Fprintf(stdout, "Doctor finished with %d failure(s).\n", failed); err != nil {
			return 1
		}
		return 1
	}
	if _, err := fmt.Fprintln(stdout, "Doctor passed: all critical checks healthy."); err != nil {
		return 1
	}
	return 0
}
