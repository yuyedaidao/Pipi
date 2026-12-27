package plannotator

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

// Availability 描述宿主机本机 Plannotator 的双源可用性（@plannotator/pi-extension 与独立 CLI）。
type Availability struct {
	HasPiExtension     bool     `json:"hasPiExtension"`
	PiExtensionPath    string   `json:"piExtensionPath,omitempty"`
	PiExtensionVersion string   `json:"piExtensionVersion,omitempty"`
	HasCLI             bool     `json:"hasCli"`
	CLIPath            string   `json:"cliPath,omitempty"`
	Sources            []string `json:"sources"`
}

// Available 返回任一 Plannotator 来源是否可用。
func (a Availability) Available() bool {
	return a.HasPiExtension || a.HasCLI
}

// Summary 返回面向 `pipid doctor` 与 `/pipi status` 的人类可读摘要，明确指明命中的具体来源与路径/版本。
func (a Availability) Summary() string {
	switch {
	case a.HasPiExtension && a.HasCLI:
		return fmt.Sprintf("pi-extension (%s) + cli (%s)", a.formatPiExtension(), a.CLIPath)
	case a.HasPiExtension:
		return fmt.Sprintf("pi-extension (%s; cli not installed)", a.formatPiExtension())
	case a.HasCLI:
		return fmt.Sprintf("cli (%s; pi-extension not installed)", a.CLIPath)
	default:
		return "not found (install via 'pi install npm:@plannotator/pi-extension' or plannotator CLI)"
	}
}

// ShortLabel 返回适合启动日志展示的精简来源标识。
func (a Availability) ShortLabel() string {
	switch {
	case a.HasPiExtension && a.HasCLI:
		return "pi-extension+cli"
	case a.HasPiExtension:
		if a.PiExtensionVersion != "" {
			return "pi-extension(v" + a.PiExtensionVersion + ")"
		}
		return "pi-extension"
	case a.HasCLI:
		return "cli"
	default:
		return "none"
	}
}

func (a Availability) formatPiExtension() string {
	label := "@plannotator/pi-extension"
	if a.PiExtensionVersion != "" {
		label += " v" + a.PiExtensionVersion
	}
	if a.PiExtensionPath != "" {
		return fmt.Sprintf("%s at %s", label, a.PiExtensionPath)
	}
	return label
}

// DetectAvailability 同时探测宿主机独立 plannotator CLI 与 Pi 扩展 @plannotator/pi-extension。
func DetectAvailability(configuredCLIBinary string) Availability {
	agentDir := strings.TrimSpace(os.Getenv("PI_CODING_AGENT_DIR"))
	if agentDir == "" {
		if home, err := os.UserHomeDir(); err == nil && strings.TrimSpace(home) != "" {
			agentDir = filepath.Join(home, ".pi", "agent")
		}
	}
	return detectAvailabilityWithEnv(configuredCLIBinary, agentDir)
}

func detectAvailabilityWithEnv(configuredCLIBinary, piAgentDir string) Availability {
	avail := Availability{Sources: make([]string, 0, 2)}

	if extPath, extVer, ok := detectPiPlannotatorExtension(piAgentDir); ok {
		avail.HasPiExtension = true
		avail.PiExtensionPath = extPath
		avail.PiExtensionVersion = extVer
		avail.Sources = append(avail.Sources, "pi-extension")
	}

	if cliPath, ok := detectPlannotatorCLI(configuredCLIBinary); ok {
		avail.HasCLI = true
		avail.CLIPath = cliPath
		avail.Sources = append(avail.Sources, "cli")
	}

	return avail
}

func detectPlannotatorCLI(configured string) (string, bool) {
	trimmed := strings.TrimSpace(configured)
	if trimmed != "" {
		if info, err := os.Stat(trimmed); err == nil && !info.IsDir() && info.Mode().Perm()&0o111 != 0 {
			return trimmed, true
		}
	}
	if lookedUp, err := exec.LookPath("plannotator"); err == nil && strings.TrimSpace(lookedUp) != "" {
		return lookedUp, true
	}
	return "", false
}

func detectPiPlannotatorExtension(piAgentDir string) (string, string, bool) {
	dir := strings.TrimSpace(piAgentDir)
	if dir == "" {
		return "", "", false
	}

	// 1. 标准 npm 安装路径：~/.pi/agent/npm/node_modules/@plannotator/pi-extension/package.json
	npmPkgDir := filepath.Join(dir, "npm", "node_modules", "@plannotator", "pi-extension")
	if ver, ok := readPlannotatorPackageVersion(filepath.Join(npmPkgDir, "package.json")); ok {
		return npmPkgDir, ver, true
	}

	// 2. 手动或本地扩展目录：~/.pi/agent/extensions/*plannotator*
	extRoot := filepath.Join(dir, "extensions")
	if entries, err := os.ReadDir(extRoot); err == nil {
		for _, entry := range entries {
			if !strings.Contains(strings.ToLower(entry.Name()), "plannotator") {
				continue
			}
			candidate := filepath.Join(extRoot, entry.Name())
			ver, _ := readPlannotatorPackageVersion(filepath.Join(candidate, "package.json"))
			return candidate, ver, true
		}
	}

	// 3. ~/.pi/agent/settings.json 的 packages 列表（支持 npm:/git:/本地路径）
	settingsPath := filepath.Clean(filepath.Join(dir, "settings.json"))
	// #nosec G304,G703 -- 固定受控 Pi settings.json 路径，仅只读检测已安装包声明
	if raw, err := os.ReadFile(settingsPath); err == nil {
		var settings struct {
			Packages []any `json:"packages"`
		}
		if json.Unmarshal(raw, &settings) == nil {
			for _, item := range settings.Packages {
				spec := extractPackageSpec(item)
				if spec == "" {
					continue
				}
				if strings.Contains(strings.ToLower(spec), "plannotator") {
					// 若配置为本地路径且存在 package.json，尝试读取版本号
					if ver, ok := readPlannotatorPackageVersion(filepath.Join(spec, "package.json")); ok {
						return spec, ver, true
					}
					return settingsPath, "", true
				}
			}
		}
	}

	return "", "", false
}

func extractPackageSpec(item any) string {
	switch v := item.(type) {
	case string:
		return strings.TrimSpace(v)
	case map[string]any:
		if s, ok := v["source"].(string); ok {
			return strings.TrimSpace(s)
		}
		if p, ok := v["path"].(string); ok {
			return strings.TrimSpace(p)
		}
	}
	return ""
}

func readPlannotatorPackageVersion(pkgJSONPath string) (string, bool) {
	cleanPath := filepath.Clean(pkgJSONPath)
	// #nosec G304,G703 -- 仅只读已知扩展目录内 package.json 以提取版本号
	raw, err := os.ReadFile(cleanPath)
	if err != nil {
		return "", false
	}
	var pkg struct {
		Name    string `json:"name"`
		Version string `json:"version"`
	}
	if err := json.Unmarshal(raw, &pkg); err != nil {
		return "", false
	}
	return strings.TrimSpace(pkg.Version), true
}
