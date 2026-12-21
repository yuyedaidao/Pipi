package agent

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// ValidateAllowedDir 校验工作目录 cwd 存在、为目录，且经 filepath.EvalSymlinks 规范化后
// 严格位于 allowedRoots 白名单之内（AGENTS.md 不变量 #7，彻底阻断 .. 与软链逃逸）。
func ValidateAllowedDir(cwd string, allowedRoots []string) (string, error) {
	canonical, err := ValidateAllowedPath(cwd, allowedRoots)
	if err != nil {
		return "", err
	}
	info, err := os.Stat(canonical)
	if err != nil {
		return "", fmt.Errorf("%w: stat %q: %v", ErrCwdNotAllowed, canonical, err)
	}
	if !info.IsDir() {
		return "", fmt.Errorf("%w: %q is not a directory", ErrCwdNotAllowed, canonical)
	}
	return canonical, nil
}

// ValidateAllowedPath 规范化任意路径（含符号链接展开）并确认其位于 allowedRoots 内。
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
		return "", fmt.Errorf("%w: resolve abs path: %v", ErrCwdNotAllowed, err)
	}
	canonicalTarget, err := filepath.EvalSymlinks(absTarget)
	if err != nil {
		return "", fmt.Errorf("%w: resolve symlinks for %q: %v", ErrCwdNotAllowed, absTarget, err)
	}
	canonicalTarget = filepath.Clean(canonicalTarget)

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
