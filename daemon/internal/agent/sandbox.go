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
