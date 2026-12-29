package agent

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// sensitiveHomeRelDirs 列举即使 $HOME 在 allowed_roots 内也绝对禁止访问的敏感目录。
var sensitiveHomeRelDirs = []string{
	".ssh",
	".gnupg",
	".aws",
	filepath.Join(".config", "pipi"),
	".kube",
}

// ValidateAllowedDir 校验工作目录 cwd 存在、为目录，且经 filepath.EvalSymlinks 规范化后
// 严格位于 allowedRoots 白名单之内且未命中敏感目录黑名单（AGENTS.md 不变量 #7，阻断 .. 与软链逃逸）。
func ValidateAllowedDir(cwd string, allowedRoots []string) (string, error) {
	canonical, err := ValidateAllowedPath(cwd, allowedRoots)
	if err != nil {
		return "", err
	}
	info, err := os.Stat(canonical)
	if err != nil {
		return "", fmt.Errorf("%w: stat %q: %w", ErrCwdNotAllowed, canonical, err)
	}
	if !info.IsDir() {
		return "", fmt.Errorf("%w: %q is not a directory", ErrCwdNotAllowed, canonical)
	}
	return canonical, nil
}

// ValidateAllowedPath 规范化任意路径（含符号链接展开），拒绝敏感目录并确认其位于 allowedRoots 内。
func ValidateAllowedPath(targetPath string, allowedRoots []string) (string, error) {
	trimmed := strings.TrimSpace(targetPath)
	if trimmed == "" {
		return "", fmt.Errorf("%w: target path must be non-empty", ErrCwdNotAllowed)
	}
	if len(allowedRoots) == 0 {
		return "", fmt.Errorf("%w: allowed_roots is empty", ErrCwdNotAllowed)
	}

	absTarget, err := filepath.Abs(trimmed)
	if err != nil {
		return "", fmt.Errorf("%w: resolve abs path: %w", ErrCwdNotAllowed, err)
	}
	canonicalTarget, err := filepath.EvalSymlinks(absTarget)
	if err != nil {
		return "", fmt.Errorf("%w: resolve symlinks for %q: %w", ErrCwdNotAllowed, absTarget, err)
	}
	canonicalTarget = filepath.Clean(canonicalTarget)

	if IsSensitivePath(canonicalTarget) {
		return "", fmt.Errorf("%w: %q is inside a protected sensitive directory", ErrCwdNotAllowed, canonicalTarget)
	}

	for _, root := range allowedRoots {
		r := strings.TrimSpace(root)
		if r == "" {
			continue
		}
		absRoot, absErr := filepath.Abs(r)
		if absErr != nil {
			continue
		}
		canonicalRoot, symErr := filepath.EvalSymlinks(absRoot)
		if symErr != nil {
			continue
		}
		canonicalRoot = filepath.Clean(canonicalRoot)
		if isPathWithinRoot(canonicalTarget, canonicalRoot) {
			return canonicalTarget, nil
		}
	}

	return "", fmt.Errorf("%w: %q is not inside configured allowed_roots", ErrCwdNotAllowed, canonicalTarget)
}

// IsSensitivePath 判断已规范化路径是否位于系统敏感目录黑名单内（~/.ssh、~/.gnupg、~/.aws、~/.config/pipi、~/.kube）。
func IsSensitivePath(canonicalTarget string) bool {
	home, err := os.UserHomeDir()
	if err != nil || strings.TrimSpace(home) == "" {
		return false
	}
	return isSensitivePathWithHome(canonicalTarget, home)
}

func isSensitivePathWithHome(canonicalTarget, home string) bool {
	cleanTarget := filepath.Clean(canonicalTarget)
	absHome, err := filepath.Abs(home)
	if err != nil {
		return false
	}
	canonicalHome := filepath.Clean(absHome)
	if evalHome, evalErr := filepath.EvalSymlinks(absHome); evalErr == nil {
		canonicalHome = filepath.Clean(evalHome)
	}

	for _, rel := range sensitiveHomeRelDirs {
		denied := filepath.Join(canonicalHome, rel)
		if evalDenied, evalErr := filepath.EvalSymlinks(denied); evalErr == nil {
			denied = filepath.Clean(evalDenied)
		}
		if isPathWithinRoot(cleanTarget, denied) {
			return true
		}
	}
	return false
}

// DefaultPiSessionsDir 返回默认 Pi 会话 JSONL 目录（优先 $PI_CODING_AGENT_DIR/sessions，否则 ~/.pi/agent/sessions）。
func DefaultPiSessionsDir() string {
	if agentDir := strings.TrimSpace(os.Getenv("PI_CODING_AGENT_DIR")); agentDir != "" {
		return filepath.Join(agentDir, "sessions")
	}
	home, err := os.UserHomeDir()
	if err != nil || strings.TrimSpace(home) == "" {
		return ""
	}
	return filepath.Join(home, ".pi", "agent", "sessions")
}

// ValidateResumeSessionFile 校验由 Hub 从自有 SQLite 读取的历史 Pi 会话文件路径：
// 必须经 filepath.EvalSymlinks 规范化、未命中敏感目录黑名单、为常规 .jsonl 文件，
// 且位于 allowedRoots 或 extraAllowedDirs（例如 Pi sessions 目录）之内。
func ValidateResumeSessionFile(targetPath string, allowedRoots []string, extraAllowedDirs ...string) (string, error) {
	trimmed := strings.TrimSpace(targetPath)
	if trimmed == "" {
		return "", fmt.Errorf("%w: resume session file path must be non-empty", ErrCwdNotAllowed)
	}

	absTarget, err := filepath.Abs(trimmed)
	if err != nil {
		return "", fmt.Errorf("%w: resolve abs resume path: %w", ErrCwdNotAllowed, err)
	}
	canonicalTarget, err := filepath.EvalSymlinks(absTarget)
	if err != nil {
		return "", fmt.Errorf("%w: resolve symlinks for resume path %q: %w", ErrCwdNotAllowed, absTarget, err)
	}
	canonicalTarget = filepath.Clean(canonicalTarget)

	if IsSensitivePath(canonicalTarget) {
		return "", fmt.Errorf("%w: resume file %q is inside a protected sensitive directory", ErrCwdNotAllowed, canonicalTarget)
	}

	info, err := os.Stat(canonicalTarget)
	if err != nil {
		return "", fmt.Errorf("%w: stat resume file %q: %w", ErrCwdNotAllowed, canonicalTarget, err)
	}
	if !info.Mode().IsRegular() {
		return "", fmt.Errorf("%w: resume file %q is not a regular file", ErrCwdNotAllowed, canonicalTarget)
	}
	if !strings.EqualFold(filepath.Ext(canonicalTarget), ".jsonl") {
		return "", fmt.Errorf("%w: resume file %q must have .jsonl extension", ErrCwdNotAllowed, canonicalTarget)
	}

	candidates := make([]string, 0, len(allowedRoots)+len(extraAllowedDirs))
	candidates = append(candidates, allowedRoots...)
	candidates = append(candidates, extraAllowedDirs...)
	for _, root := range candidates {
		r := strings.TrimSpace(root)
		if r == "" {
			continue
		}
		absRoot, absErr := filepath.Abs(r)
		if absErr != nil {
			continue
		}
		canonicalRoot, symErr := filepath.EvalSymlinks(absRoot)
		if symErr != nil {
			continue
		}
		canonicalRoot = filepath.Clean(canonicalRoot)
		if isPathWithinRoot(canonicalTarget, canonicalRoot) {
			return canonicalTarget, nil
		}
	}

	return "", fmt.Errorf("%w: resume file %q is outside permitted directories", ErrCwdNotAllowed, canonicalTarget)
}

// isPathWithinRoot 按路径段严格判断 target 是否等于或位于 root 目录内部，
// 避免 "/Users/wyq/WorkEvil" 误命中 "/Users/wyq/Work" 前缀。
func isPathWithinRoot(target, root string) bool {
	if target == root {
		return true
	}
	if root == string(filepath.Separator) {
		return strings.HasPrefix(target, root)
	}
	return strings.HasPrefix(target, root+string(filepath.Separator))
}
