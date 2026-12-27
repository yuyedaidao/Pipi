package hub

import (
	"context"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/yuyedaidao/Pipi/daemon/internal/agent"
	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

const maxFsListDirEntries = 200

func (h *Hub) handleFsListDir(ctx context.Context, deviceID string, msg protocol.InnerEnvelope) []protocol.InnerEnvelope {
	var req protocol.FsListDirPayload
	if err := msg.DecodePayload(&req); err != nil {
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, nil, protocol.ErrCwdNotAllowed, err.Error(), nil)}
	}

	canonicalPath, err := agent.ValidateAllowedDir(req.Path, h.allowedRoots)
	if err != nil {
		h.recordAudit(ctx, deviceID, "fs.list_dir", req.Path, "error", string(protocol.ErrCwdNotAllowed))
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, nil, protocol.ErrCwdNotAllowed, err.Error(), nil)}
	}

	var parentPath *string
	canGoUp := false
	parent := filepath.Dir(canonicalPath)
	if parent != canonicalPath {
		if canonicalParent, parentErr := agent.ValidateAllowedDir(parent, h.allowedRoots); parentErr == nil {
			parentPath = &canonicalParent
			canGoUp = true
		}
	}

	dirEntries, err := os.ReadDir(canonicalPath)
	if err != nil {
		h.recordAudit(ctx, deviceID, "fs.list_dir", canonicalPath, "error", err.Error())
		return []protocol.InnerEnvelope{h.errorEnvelope(msg.ID, nil, protocol.ErrCwdNotAllowed, err.Error(), nil)}
	}

	entries := make([]protocol.DirEntry, 0, len(dirEntries))
	for _, de := range dirEntries {
		name := de.Name()
		if strings.HasPrefix(name, ".") {
			continue
		}
		joined := filepath.Join(canonicalPath, name)
		isDir := de.IsDir()
		if !isDir && de.Type()&os.ModeSymlink != 0 {
			if info, statErr := os.Stat(joined); statErr == nil {
				isDir = info.IsDir()
			}
		}
		if !isDir {
			continue
		}

		canonicalChild, childErr := agent.ValidateAllowedDir(joined, h.allowedRoots)
		if childErr != nil {
			// 静默跳过逃逸 allowed_roots 或命中敏感目录黑名单的条目/符号链接。
			continue
		}

		_, gitErr := os.Stat(filepath.Join(canonicalChild, ".git"))
		entries = append(entries, protocol.DirEntry{
			Name:      name,
			Path:      canonicalChild,
			IsGitRepo: gitErr == nil,
		})
	}

	sort.Slice(entries, func(i, j int) bool {
		li := strings.ToLower(entries[i].Name)
		lj := strings.ToLower(entries[j].Name)
		if li != lj {
			return li < lj
		}
		return entries[i].Name < entries[j].Name
	})

	truncated := false
	if len(entries) > maxFsListDirEntries {
		entries = entries[:maxFsListDirEntries]
		truncated = true
	}

	resp := protocol.FsListDirResponse{
		Path:       canonicalPath,
		ParentPath: parentPath,
		CanGoUp:    canGoUp,
		Truncated:  truncated,
		Entries:    entries,
	}

	ack := h.mustEnvelope(protocol.TypeAck, nil, protocol.AckPayload{
		ReplyTo: msg.ID,
		Data:    mustMarshalJSON(resp),
	})
	return []protocol.InnerEnvelope{ack}
}
