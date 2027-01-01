package hub

import (
	"bytes"
	"context"
	"errors"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/yuyedaidao/Pipi/daemon/internal/agent"
	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

const (
	defaultSearchFilesLimit = 50
	maxSearchFilesLimit     = 100
	maxSearchWalkEntries    = 10000
	searchFilesTimeout      = 2 * time.Second
)

var errSearchWalkCap = errors.New("search walk entry cap reached")

var ignoredWalkDirs = map[string]struct{}{
	".git":         {},
	"node_modules": {},
	".build":       {},
	"DerivedData":  {},
	"dist":         {},
	"target":       {},
	"vendor":       {},
	".next":        {},
	".swiftpm":     {},
}

func (h *Hub) handleSessionSearchFiles(ctx context.Context, deviceID string, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	sessionID, ok := requireSessionID(msg)
	if !ok {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, nil, protocol.ErrSessionNotFound, "sessionId is required", nil)}
	}
	var req protocol.SessionSearchFilesPayload
	if len(msg.Payload) > 0 {
		if err := msg.DecodePayload(&req); err != nil {
			return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrCwdNotAllowed, err.Error(), nil)}
		}
	}

	cwd, isScratchpad, found := h.resolveSessionCwd(ctx, sessionID)
	if !found {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrSessionNotFound, "session not found", nil)}
	}

	canonicalCwd, err := h.validateSearchRoot(cwd, isScratchpad)
	if err != nil {
		h.recordAudit(ctx, deviceID, "session.search_files", sessionID, "error", string(protocol.ErrCwdNotAllowed))
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, &sessionID, protocol.ErrCwdNotAllowed, err.Error(), nil)}
	}

	limit := req.Limit
	if limit <= 0 {
		limit = defaultSearchFilesLimit
	}
	if limit > maxSearchFilesLimit {
		limit = maxSearchFilesLimit
	}

	query := strings.TrimSpace(req.Query)
	searchCtx, cancel := context.WithTimeout(ctx, searchFilesTimeout)
	defer cancel()

	candidates := collectWorkspaceFiles(searchCtx, canonicalCwd)
	files, truncated := rankWorkspaceFiles(candidates, query, limit)

	resp := protocol.SessionSearchFilesResponse{
		Query:     query,
		Truncated: truncated,
		Files:     files,
	}
	return []protocol.InnerEnvelope{
		h.mustEnvelope(protocol.TypeAck, &sessionID, protocol.AckPayload{
			ReplyTo: msg.ID,
			Data:    mustMarshalJSON(resp),
		}),
	}
}

func (h *Hub) resolveSessionCwd(ctx context.Context, sessionID string) (cwd string, isScratchpad bool, found bool) {
	h.mu.RLock()
	if ms, exists := h.sessions[sessionID]; exists {
		cwd = ms.summary.Cwd
		isScratchpad = ms.summary.IsScratchpad
		h.mu.RUnlock()
		return cwd, isScratchpad, true
	}
	h.mu.RUnlock()

	if h.store != nil {
		rec, err := h.store.GetSessionByID(ctx, sessionID)
		if err == nil && rec != nil && strings.TrimSpace(rec.Cwd) != "" {
			return rec.Cwd, rec.IsScratchpad, true
		}
	}
	return "", false, false
}

func (h *Hub) validateSearchRoot(cwd string, isScratchpad bool) (string, error) {
	if isScratchpad {
		resolved, err := filepath.EvalSymlinks(cwd)
		if err != nil {
			return "", err
		}
		clean := filepath.Clean(resolved)
		if agent.IsSensitivePath(clean) {
			return "", agent.ErrCwdNotAllowed
		}
		info, err := os.Stat(clean)
		if err != nil || !info.IsDir() {
			return "", agent.ErrCwdNotAllowed
		}
		return clean, nil
	}
	return agent.ValidateAllowedDir(cwd, h.allowedRoots)
}

func collectWorkspaceFiles(ctx context.Context, canonicalCwd string) []protocol.WorkspaceFileEntry {
	if _, err := os.Stat(filepath.Join(canonicalCwd, ".git")); err == nil {
		if gitFiles, ok := listFilesViaGit(ctx, canonicalCwd); ok {
			return gitFiles
		}
	}
	return listFilesViaWalk(ctx, canonicalCwd)
}

func listFilesViaGit(ctx context.Context, canonicalCwd string) ([]protocol.WorkspaceFileEntry, bool) {
	// #nosec G204 -- canonicalCwd 已通过 allowed_roots / 敏感路径沙箱校验，参数为固定只读子命令
	cmd := exec.CommandContext(ctx, "git", "-C", canonicalCwd, "ls-files", "--cached", "--others", "--exclude-standard", "-z")
	out, err := cmd.Output()
	if err != nil {
		return nil, false
	}

	rootPrefix := canonicalCwd + string(filepath.Separator)
	parts := bytes.Split(out, []byte{0})
	seen := make(map[string]struct{}, len(parts))
	entries := make([]protocol.WorkspaceFileEntry, 0, min(len(parts), maxSearchWalkEntries))

	for _, raw := range parts {
		if len(entries) >= maxSearchWalkEntries {
			break
		}
		if len(raw) == 0 {
			continue
		}
		rel := filepath.ToSlash(filepath.Clean(string(raw)))
		if rel == "." || rel == "" || strings.HasPrefix(rel, "../") || strings.HasPrefix(rel, "/") {
			continue
		}
		if _, dup := seen[rel]; dup {
			continue
		}
		full := filepath.Join(canonicalCwd, filepath.FromSlash(rel))
		linfo, lerr := os.Lstat(full)
		if lerr != nil {
			continue
		}
		if linfo.Mode()&os.ModeSymlink != 0 {
			resolved, rerr := filepath.EvalSymlinks(full)
			if rerr != nil {
				continue
			}
			cleanResolved := filepath.Clean(resolved)
			if cleanResolved != canonicalCwd && !strings.HasPrefix(cleanResolved, rootPrefix) {
				continue
			}
			if agent.IsSensitivePath(cleanResolved) {
				continue
			}
		}
		seen[rel] = struct{}{}
		entries = append(entries, protocol.WorkspaceFileEntry{
			Path:  rel,
			IsDir: linfo.IsDir(),
		})
	}
	return entries, true
}

func listFilesViaWalk(ctx context.Context, canonicalCwd string) []protocol.WorkspaceFileEntry {
	entries := make([]protocol.WorkspaceFileEntry, 0, 256)
	scanned := 0

	walkErr := filepath.WalkDir(canonicalCwd, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if path == canonicalCwd {
			return nil
		}
		name := d.Name()
		if d.IsDir() {
			if _, skip := ignoredWalkDirs[name]; skip {
				return filepath.SkipDir
			}
			return nil
		}
		// Never follow symlinks escaping root or index sensitive targets.
		if d.Type()&os.ModeSymlink != 0 {
			return nil
		}
		scanned++
		if scanned > maxSearchWalkEntries {
			return errSearchWalkCap
		}
		rel, relErr := filepath.Rel(canonicalCwd, path)
		if relErr != nil || rel == "." || strings.HasPrefix(rel, "..") {
			return nil
		}
		entries = append(entries, protocol.WorkspaceFileEntry{
			Path:  filepath.ToSlash(rel),
			IsDir: false,
		})
		return nil
	})
	_ = walkErr
	return entries
}

type scoredFile struct {
	entry protocol.WorkspaceFileEntry
	score int
	lower string
}

func rankWorkspaceFiles(entries []protocol.WorkspaceFileEntry, query string, limit int) ([]protocol.WorkspaceFileEntry, bool) {
	if query == "" {
		sorted := make([]protocol.WorkspaceFileEntry, len(entries))
		copy(sorted, entries)
		sort.Slice(sorted, func(i, j int) bool {
			li := strings.ToLower(sorted[i].Path)
			lj := strings.ToLower(sorted[j].Path)
			if li != lj {
				return li < lj
			}
			return sorted[i].Path < sorted[j].Path
		})
		if len(sorted) > limit {
			return sorted[:limit], true
		}
		return sorted, false
	}

	q := strings.ToLower(query)
	scored := make([]scoredFile, 0, min(len(entries), 256))
	for _, entry := range entries {
		lowerPath := strings.ToLower(entry.Path)
		lowerName := lowerPath
		if idx := strings.LastIndexByte(lowerPath, '/'); idx >= 0 {
			lowerName = lowerPath[idx+1:]
		}
		score := scoreFileMatch(lowerPath, lowerName, q)
		if score == 0 {
			continue
		}
		scored = append(scored, scoredFile{
			entry: entry,
			score: score,
			lower: lowerPath,
		})
	}

	sort.Slice(scored, func(i, j int) bool {
		if scored[i].score != scored[j].score {
			return scored[i].score > scored[j].score
		}
		if len(scored[i].entry.Path) != len(scored[j].entry.Path) {
			return len(scored[i].entry.Path) < len(scored[j].entry.Path)
		}
		return scored[i].lower < scored[j].lower
	})

	truncated := len(scored) > limit
	if truncated {
		scored = scored[:limit]
	}
	out := make([]protocol.WorkspaceFileEntry, len(scored))
	for i, s := range scored {
		out[i] = s.entry
	}
	return out, truncated
}

func scoreFileMatch(lowerPath, lowerName, lowerQuery string) int {
	if lowerName == lowerQuery {
		return 1000
	}
	if strings.HasPrefix(lowerName, lowerQuery) {
		return 800
	}
	if strings.Contains(lowerName, lowerQuery) {
		return 600
	}
	if strings.Contains(lowerPath, lowerQuery) {
		return 400
	}
	if isSubsequence(lowerPath, lowerQuery) {
		return 200
	}
	return 0
}

func isSubsequence(haystack, needle string) bool {
	if needle == "" {
		return true
	}
	nr := []rune(needle)
	ni := 0
	for _, r := range haystack {
		if r == nr[ni] {
			ni++
			if ni == len(nr) {
				return true
			}
		}
	}
	return false
}
