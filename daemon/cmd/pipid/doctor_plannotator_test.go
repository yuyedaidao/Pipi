package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/yuyedaidao/Pipi/daemon/internal/config"
)

func TestDoctorDetectsPiPlannotatorExtensionWithoutCLI(t *testing.T) {
	tmp := t.TempDir()
	cfgPath := filepath.Join(tmp, "config.toml")
	fakePi := filepath.Join(tmp, "pi")
	if err := os.WriteFile(fakePi, []byte("#!/bin/sh\nexit 0\n"), 0o700); err != nil {
		t.Fatalf("write fake pi: %v", err)
	}

	piAgentDir := filepath.Join(tmp, "pi-agent")
	extDir := filepath.Join(piAgentDir, "npm", "node_modules", "@plannotator", "pi-extension")
	if err := os.MkdirAll(extDir, 0o700); err != nil {
		t.Fatalf("mkdir extDir: %v", err)
	}
	if err := os.WriteFile(filepath.Join(extDir, "package.json"), []byte(`{"name":"@plannotator/pi-extension","version":"0.29.54"}`), 0o600); err != nil {
		t.Fatalf("write package.json: %v", err)
	}

	cfg, _, err := config.LoadOrInit(cfgPath)
	if err != nil {
		t.Fatalf("LoadOrInit: %v", err)
	}
	cfg.Paths.PiBinary = fakePi
	cfg.Paths.PlannotatorBinary = filepath.Join(tmp, "missing-plannotator-cli")
	cfg.Paths.AllowedRoots = []string{tmp}
	if saveErr := config.SaveConfig(cfgPath, cfg); saveErr != nil {
		t.Fatalf("SaveConfig: %v", saveErr)
	}

	t.Setenv("PI_CODING_AGENT_DIR", piAgentDir)
	t.Setenv("PATH", "")

	var stdout, stderr bytes.Buffer
	code := run([]string{"doctor", "--config", cfgPath, "--skip-relay", "--json"}, &stdout, &stderr)
	if code != 0 {
		t.Fatalf("expected doctor exit 0, got %d (stderr=%q stdout=%q)", code, stderr.String(), stdout.String())
	}

	var report doctorReport
	if decErr := json.Unmarshal(stdout.Bytes(), &report); decErr != nil {
		t.Fatalf("decode doctor json: %v (raw=%q)", decErr, stdout.String())
	}
	if !report.OK {
		t.Fatalf("expected report.OK=true, got %+v", report)
	}
	if !reflect.DeepEqual(report.PlannotatorSources, []string{"pi-extension"}) {
		t.Fatalf("expected plannotatorSources=[pi-extension], got %+v", report.PlannotatorSources)
	}

	foundCheck := false
	for _, c := range report.Checks {
		if c.Name == "plannotator" {
			foundCheck = true
			if c.Status != "PASS" {
				t.Fatalf("expected plannotator PASS, got %+v", c)
			}
			if !strings.Contains(c.Detail, "pi-extension") || !strings.Contains(c.Detail, "0.29.54") {
				t.Fatalf("expected detail to explicitly identify pi-extension source, got %q", c.Detail)
			}
		}
	}
	if !foundCheck {
		t.Fatalf("missing plannotator check in report: %+v", report.Checks)
	}
}
