package plannotator

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

const (
	defaultGitTimeout      = 5 * time.Second
	defaultMaxDiffFiles    = 100
	defaultMaxFileLines    = 600
	defaultMaxTotalBytes   = 1024 * 1024 // 1 MiB，严格低于 WebSocket 4 MiB 默认帧上限
	maxGitCommandOutBytes  = 8 * 1024 * 1024
	binarySniffBytes       = 8 * 1024
	maxUntrackedCountBytes = 2 * 1024 * 1024
)

// ErrInvalidDiffTarget 表示调用方传入了不支持的 diff target 参数。
var ErrInvalidDiffTarget = errors.New("plannotator: invalid diff target")

// DiffLimits 控制单次 Diff Review 返回的文件数、单文件行数与总字节上限。
type DiffLimits struct {
	MaxFiles      int
	MaxFileLines  int
	MaxTotalBytes int
}

func (l DiffLimits) normalized() DiffLimits {
	if l.MaxFiles <= 0 {
		l.MaxFiles = defaultMaxDiffFiles
	}
	if l.MaxFileLines <= 0 {
		l.MaxFileLines = defaultMaxFileLines
	}
	if l.MaxTotalBytes <= 0 {
		l.MaxTotalBytes = defaultMaxTotalBytes
	}
	return l
}

// GitDiffInspector 在指定会话目录执行只读 Git 状态与 Diff 采集，内置防外部命令、防符号链接越界与体积截断保护。
type GitDiffInspector struct {
	timeout time.Duration
	limits  DiffLimits
	now     func() time.Time
}

// GitDiffOption 配置 GitDiffInspector 可选参数。
type GitDiffOption func(*GitDiffInspector)

// WithGitTimeout 设置单次 Git 命令超时时间。
func WithGitTimeout(d time.Duration) GitDiffOption {
	return func(g *GitDiffInspector) {
		if d > 0 {
			g.timeout = d
		}
	}
}

// WithDiffLimits 设置 Diff 返回上限。
func WithDiffLimits(limits DiffLimits) GitDiffOption {
	return func(g *GitDiffInspector) {
		g.limits = limits.normalized()
	}
}

// WithGitNow 注入时钟函数（便于单测断言时间戳）。
func WithGitNow(now func() time.Time) GitDiffOption {
	return func(g *GitDiffInspector) {
		if now != nil {
			g.now = now
		}
	}
}

// NewGitDiffInspector 创建默认配置的 GitDiffInspector。
func NewGitDiffInspector(opts ...GitDiffOption) *GitDiffInspector {
	ins := &GitDiffInspector{
		timeout: defaultGitTimeout,
		limits: DiffLimits{
			MaxFiles:      defaultMaxDiffFiles,
			MaxFileLines:  defaultMaxFileLines,
			MaxTotalBytes: defaultMaxTotalBytes,
		},
		now: time.Now,
	}
	for _, opt := range opts {
		if opt != nil {
			opt(ins)
		}
	}
	return ins
}

type gitStatusContext struct {
	summary        *protocol.GitStatusSummary
	repoRoot       string
	baseRef        string
	untrackedPaths []string
}

// Status 获取目标工作区的轻量 Git 状态摘要；非 Git 仓库返回 IsGitRepo=false 且无错误。
func (g *GitDiffInspector) Status(ctx context.Context, cwd string) (*protocol.GitStatusSummary, error) {
	sc, err := g.collectStatus(ctx, cwd)
	if err != nil {
		return nil, err
	}
	return sc.summary, nil
}

// Diff 采集指定 target（working_tree / staged / unstaged）的结构化 Diff Review 快照。
func (g *GitDiffInspector) Diff(ctx context.Context, cwd, target string) (protocol.DiffReviewSnapshot, error) {
	normalizedTarget, err := normalizeDiffTarget(target)
	if err != nil {
		return protocol.DiffReviewSnapshot{}, err
	}

	sc, err := g.collectStatus(ctx, cwd)
	if err != nil {
		return protocol.DiffReviewSnapshot{}, err
	}
	if !sc.summary.IsGitRepo {
		return protocol.DiffReviewSnapshot{
			Target:    normalizedTarget,
			Summary:   *sc.summary,
			Truncated: false,
			Files:     []protocol.DiffFile{},
		}, nil
	}

	args := []string{
		"-c", "diff.external=",
		"-c", "core.quotepath=false",
		"--no-optional-locks",
		"-C", sc.repoRoot,
		"diff",
		"--no-ext-diff",
		"--no-textconv",
		"--no-color",
		"-M",
		"-U3",
	}
	switch normalizedTarget {
	case protocol.DiffTargetWorkingTree:
		args = append(args, sc.baseRef)
	case protocol.DiffTargetStaged:
		args = append(args, "--cached", sc.baseRef)
	case protocol.DiffTargetUnstaged:
		// 仅工作区相对索引的未暂存变更。
	}

	rawDiff, cmdTruncated, err := g.runGit(ctx, args...)
	if err != nil {
		return protocol.DiffReviewSnapshot{}, fmt.Errorf("git diff (%s): %w", normalizedTarget, err)
	}

	limits := g.limits.normalized()
	files, truncated := ParseUnifiedDiff(rawDiff, limits)
	if cmdTruncated {
		truncated = true
	}

	totalBytes := estimateDiffFilesBytes(files)
	if normalizedTarget == protocol.DiffTargetWorkingTree || normalizedTarget == protocol.DiffTargetUnstaged {
		for _, relPath := range sc.untrackedPaths {
			if len(files) >= limits.MaxFiles || totalBytes >= limits.MaxTotalBytes {
				truncated = true
				break
			}
			f, fBytes, fTruncated := buildUntrackedDiffFile(sc.repoRoot, relPath, limits.MaxFileLines, limits.MaxTotalBytes-totalBytes)
			files = append(files, f)
			totalBytes += fBytes
			if fTruncated {
				truncated = true
			}
		}
	}

	return protocol.DiffReviewSnapshot{
		Target:    normalizedTarget,
		Summary:   *sc.summary,
		Truncated: truncated,
		Files:     files,
	}, nil
}

func (g *GitDiffInspector) collectStatus(ctx context.Context, cwd string) (gitStatusContext, error) {
	nowMs := g.now().UnixMilli()
	trimmedCwd := strings.TrimSpace(cwd)
	if trimmedCwd == "" {
		return gitStatusContext{
			summary: &protocol.GitStatusSummary{IsGitRepo: false, UpdatedAt: nowMs},
		}, nil
	}

	out, _, err := g.runGit(ctx, "--no-optional-locks", "-C", trimmedCwd, "rev-parse", "--is-inside-work-tree")
	if err != nil || strings.TrimSpace(out) != "true" {
		return gitStatusContext{
			summary: &protocol.GitStatusSummary{IsGitRepo: false, UpdatedAt: nowMs},
		}, nil
	}

	rootOut, _, err := g.runGit(ctx, "--no-optional-locks", "-C", trimmedCwd, "rev-parse", "--show-toplevel")
	if err != nil {
		return gitStatusContext{}, fmt.Errorf("git rev-parse --show-toplevel: %w", err)
	}
	repoRoot := strings.TrimSpace(rootOut)

	branch := g.detectBranch(ctx, repoRoot)
	baseRef, err := g.detectBaseRef(ctx, repoRoot)
	if err != nil {
		return gitStatusContext{}, err
	}

	statusRaw, _, err := g.runGit(ctx, "-c", "core.quotepath=false", "--no-optional-locks", "-C", repoRoot, "status", "--porcelain=v1", "-z", "-uall")
	if err != nil {
		return gitStatusContext{}, fmt.Errorf("git status: %w", err)
	}

	parsed := parsePorcelainStatusZ(statusRaw)

	numstatRaw, _, err := g.runGit(ctx, "-c", "diff.external=", "-c", "core.quotepath=false", "--no-optional-locks", "-C", repoRoot, "diff", "--numstat", "-z", "--no-ext-diff", "--no-textconv", baseRef)
	if err != nil {
		return gitStatusContext{}, fmt.Errorf("git diff --numstat: %w", err)
	}
	adds, dels := parseNumstatZ(numstatRaw)

	for _, relPath := range parsed.untrackedPaths {
		adds += countUntrackedLines(repoRoot, relPath)
	}

	summary := &protocol.GitStatusSummary{
		IsGitRepo:      true,
		Branch:         branch,
		ChangedFiles:   parsed.changedFiles,
		StagedFiles:    parsed.stagedFiles,
		UnstagedFiles:  parsed.unstagedFiles,
		UntrackedFiles: len(parsed.untrackedPaths),
		Additions:      adds,
		Deletions:      dels,
		UpdatedAt:      nowMs,
	}

	return gitStatusContext{
		summary:        summary,
		repoRoot:       repoRoot,
		baseRef:        baseRef,
		untrackedPaths: parsed.untrackedPaths,
	}, nil
}

func (g *GitDiffInspector) detectBranch(ctx context.Context, repoRoot string) string {
	out, _, err := g.runGit(ctx, "--no-optional-locks", "-C", repoRoot, "branch", "--show-current")
	if err == nil {
		if b := strings.TrimSpace(out); b != "" {
			return b
		}
	}
	shortOut, _, err := g.runGit(ctx, "--no-optional-locks", "-C", repoRoot, "rev-parse", "--short", "HEAD")
	if err == nil {
		return strings.TrimSpace(shortOut)
	}
	return ""
}

func (g *GitDiffInspector) detectBaseRef(ctx context.Context, repoRoot string) (string, error) {
	if _, _, err := g.runGit(ctx, "--no-optional-locks", "-C", repoRoot, "rev-parse", "--verify", "-q", "HEAD"); err == nil {
		return "HEAD", nil
	}
	// 无提交（unborn HEAD）仓库使用 git 计算的空树 OID，兼容 SHA-1 与 SHA-256。
	emptyTree, _, err := g.runGit(ctx, "--no-optional-locks", "-C", repoRoot, "hash-object", "-t", "tree", "/dev/null")
	if err != nil {
		return "", fmt.Errorf("git hash-object empty tree: %w", err)
	}
	return strings.TrimSpace(emptyTree), nil
}

func (g *GitDiffInspector) runGit(ctx context.Context, args ...string) (string, bool, error) {
	callCtx, cancel := context.WithTimeout(ctx, g.timeout)
	defer cancel()

	// #nosec G204 -- 固定调用 git 二进制并注入只读/禁用外部 diff 参数，无 shell 拼接。
	cmd := exec.CommandContext(callCtx, "git", args...)
	cmd.Env = append(os.Environ(), "LC_ALL=C", "GIT_TERMINAL_PROMPT=0", "GIT_OPTIONAL_LOCKS=0")

	var stdout, stderr bytes.Buffer
	lw := &cappedBuffer{buf: &stdout, limit: maxGitCommandOutBytes}
	cmd.Stdout = lw
	cmd.Stderr = &cappedBuffer{buf: &stderr, limit: 16 * 1024}

	err := cmd.Run()
	if err != nil {
		if lw.truncated {
			return stdout.String(), true, nil
		}
		return "", false, fmt.Errorf("%w: %s", err, strings.TrimSpace(stderr.String()))
	}
	return stdout.String(), lw.truncated, nil
}

type cappedBuffer struct {
	buf       *bytes.Buffer
	limit     int
	truncated bool
}

func (c *cappedBuffer) Write(p []byte) (int, error) {
	remaining := c.limit - c.buf.Len()
	if remaining <= 0 {
		c.truncated = true
		return len(p), nil
	}
	if len(p) > remaining {
		c.truncated = true
		if _, err := c.buf.Write(p[:remaining]); err != nil {
			return 0, err
		}
		return len(p), nil
	}
	return c.buf.Write(p)
}

func normalizeDiffTarget(raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return protocol.DiffTargetWorkingTree, nil
	}
	switch trimmed {
	case protocol.DiffTargetWorkingTree, protocol.DiffTargetStaged, protocol.DiffTargetUnstaged:
		return trimmed, nil
	default:
		return "", fmt.Errorf("%w: %q", ErrInvalidDiffTarget, raw)
	}
}

type porcelainResult struct {
	changedFiles   int
	stagedFiles    int
	unstagedFiles  int
	untrackedPaths []string
}

func parsePorcelainStatusZ(raw string) porcelainResult {
	var res porcelainResult
	if raw == "" {
		return res
	}
	entries := strings.Split(raw, "\x00")
	for i := 0; i < len(entries); i++ {
		entry := entries[i]
		if len(entry) < 4 {
			continue
		}
		x, y := entry[0], entry[1]
		path := entry[3:]
		if x == '?' && y == '?' {
			res.changedFiles++
			res.untrackedPaths = append(res.untrackedPaths, path)
			continue
		}
		if x == '!' && y == '!' {
			continue
		}
		res.changedFiles++
		if x != ' ' {
			res.stagedFiles++
		}
		if y != ' ' {
			res.unstagedFiles++
		}
		// porcelain v1 -z 下重命名/拷贝紧跟一个 NUL 分隔的原路径条目，需要跳过。
		if x == 'R' || x == 'C' || y == 'R' || y == 'C' {
			i++
		}
	}
	return res
}

func parseNumstatZ(raw string) (int, int) {
	if raw == "" {
		return 0, 0
	}
	var adds, dels int
	parts := strings.Split(raw, "\x00")
	for i := 0; i < len(parts); i++ {
		entry := parts[i]
		if entry == "" {
			continue
		}
		fields := strings.SplitN(entry, "\t", 3)
		if len(fields) < 3 {
			continue
		}
		if fields[0] != "-" {
			if n, err := strconv.Atoi(fields[0]); err == nil && n > 0 {
				adds += n
			}
		}
		if fields[1] != "-" {
			if n, err := strconv.Atoi(fields[1]); err == nil && n > 0 {
				dels += n
			}
		}
		// -z 模式下 rename 行 path 为空，后面紧跟 old\0new 两个条目。
		if fields[2] == "" {
			i += 2
		}
	}
	return adds, dels
}

// openSafeUntrackedFile 仅允许打开仓库根内、非符号链接的普通文件，防止未跟踪软链造成任意文件读取。
func openSafeUntrackedFile(repoRoot, relPath string) (*os.File, os.FileInfo, bool) {
	cleanedRel := filepath.Clean(relPath)
	if filepath.IsAbs(cleanedRel) || cleanedRel == ".." || strings.HasPrefix(cleanedRel, ".."+string(filepath.Separator)) {
		return nil, nil, false
	}

	canonicalRoot, err := filepath.EvalSymlinks(repoRoot)
	if err != nil {
		return nil, nil, false
	}
	candidate := filepath.Join(canonicalRoot, cleanedRel)

	linfo, err := os.Lstat(candidate)
	if err != nil || !linfo.Mode().IsRegular() {
		return nil, nil, false
	}

	canonicalFile, err := filepath.EvalSymlinks(candidate)
	if err != nil {
		return nil, nil, false
	}
	if !strings.HasPrefix(canonicalFile, canonicalRoot+string(filepath.Separator)) {
		return nil, nil, false
	}

	// #nosec G304 -- 已通过 Lstat 拒绝符号链接并验证规范路径严格位于 repoRoot 内部。
	f, err := os.Open(canonicalFile)
	if err != nil {
		return nil, nil, false
	}
	return f, linfo, true
}

func countUntrackedLines(repoRoot, relPath string) int {
	f, info, ok := openSafeUntrackedFile(repoRoot, relPath)
	if !ok {
		return 0
	}
	defer func() {
		if closeErr := f.Close(); closeErr != nil {
			return
		}
	}()

	if info.Size() == 0 {
		return 0
	}

	sniff := make([]byte, binarySniffBytes)
	n, err := f.Read(sniff)
	if err != nil && !errors.Is(err, io.EOF) {
		return 0
	}
	if bytes.IndexByte(sniff[:n], 0) >= 0 {
		return 0
	}

	if info.Size() > maxUntrackedCountBytes {
		return 0
	}
	rest, err := io.ReadAll(io.LimitReader(f, maxUntrackedCountBytes))
	if err != nil {
		return 0
	}
	data := append(sniff[:n], rest...)
	return countTextLines(data)
}

func countTextLines(data []byte) int {
	if len(data) == 0 {
		return 0
	}
	count := bytes.Count(data, []byte{'\n'})
	if data[len(data)-1] != '\n' {
		count++
	}
	return count
}

func buildUntrackedDiffFile(repoRoot, relPath string, maxFileLines, remainingBytes int) (protocol.DiffFile, int, bool) {
	file := protocol.DiffFile{
		Path:   relPath,
		Status: protocol.DiffStatusUntracked,
		Hunks:  []protocol.DiffHunk{},
	}

	f, info, ok := openSafeUntrackedFile(repoRoot, relPath)
	if !ok {
		// 跳过符号链接/非常规文件，不读取外部内容。
		file.Truncated = true
		return file, len(relPath) + 32, false
	}
	defer func() {
		if closeErr := f.Close(); closeErr != nil {
			return
		}
	}()

	if info.Size() == 0 {
		return file, len(relPath) + 32, false
	}

	sniff := make([]byte, binarySniffBytes)
	n, err := f.Read(sniff)
	if err != nil && !errors.Is(err, io.EOF) {
		file.Truncated = true
		return file, len(relPath) + 32, false
	}
	if bytes.IndexByte(sniff[:n], 0) >= 0 {
		file.IsBinary = true
		return file, len(relPath) + 32, false
	}

	if remainingBytes <= 0 {
		file.Truncated = true
		return file, len(relPath) + 32, true
	}

	readBudget := min(remainingBytes, maxUntrackedCountBytes)
	var data []byte
	data = append(data, sniff[:n]...)
	truncated := false

	if int64(n) < info.Size() {
		left := readBudget - n
		if left <= 0 {
			truncated = true
		} else {
			rest, rErr := io.ReadAll(io.LimitReader(f, int64(left)+1))
			if rErr != nil {
				file.Truncated = true
				return file, len(relPath) + 32, false
			}
			if len(rest) > left {
				truncated = true
				rest = rest[:left]
			}
			data = append(data, rest...)
		}
	}

	text := strings.TrimSuffix(string(data), "\n")
	rawLines := strings.Split(text, "\n")
	totalLines := len(rawLines)
	if truncated {
		file.Truncated = true
	}
	if totalLines > maxFileLines {
		rawLines = rawLines[:maxFileLines]
		file.Truncated = true
	}

	lines := make([]protocol.DiffLine, 0, len(rawLines))
	bytesUsed := len(relPath) + 64
	for idx, content := range rawLines {
		lineNo := idx + 1
		lines = append(lines, protocol.DiffLine{
			Kind:    protocol.DiffLineAdd,
			NewLine: &lineNo,
			Content: content,
		})
		bytesUsed += len(content) + 32
	}

	file.Additions = totalLines
	file.Hunks = []protocol.DiffHunk{
		{
			Header:   fmt.Sprintf("@@ -0,0 +1,%d @@", len(lines)),
			OldStart: 0,
			OldCount: 0,
			NewStart: 1,
			NewCount: len(lines),
			Lines:    lines,
		},
	}
	return file, bytesUsed, file.Truncated
}

var hunkHeaderRegex = regexp.MustCompile(`^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@`)

// ParseUnifiedDiff 解析 `git diff` 统一格式输出为结构化 DiffFile 切片，强制执行文件数、单文件行数与总字节上限。
func ParseUnifiedDiff(raw string, limits DiffLimits) ([]protocol.DiffFile, bool) {
	limits = limits.normalized()
	files := []protocol.DiffFile{}
	if strings.TrimSpace(raw) == "" {
		return files, false
	}

	rawLines := strings.Split(raw, "\n")
	truncated := false
	totalBytes := 0

	var (
		current      *protocol.DiffFile
		currentHunk  *protocol.DiffHunk
		fileLines    int
		oldLineNo    int
		newLineNo    int
		skippingFile bool
	)

	flushHunk := func() {
		if current != nil && currentHunk != nil {
			if currentHunk.Lines == nil {
				currentHunk.Lines = []protocol.DiffLine{}
			}
			current.Hunks = append(current.Hunks, *currentHunk)
			currentHunk = nil
		}
	}

	flushFile := func() {
		flushHunk()
		if current != nil {
			if current.Hunks == nil {
				current.Hunks = []protocol.DiffHunk{}
			}
			if current.Path == "" && current.OldPath != "" {
				current.Path = current.OldPath
			}
			files = append(files, *current)
			current = nil
		}
		fileLines = 0
		skippingFile = false
	}

	for _, line := range rawLines {
		line = strings.TrimSuffix(line, "\r")

		if strings.HasPrefix(line, "diff --git ") {
			flushFile()
			if len(files) >= limits.MaxFiles || totalBytes >= limits.MaxTotalBytes {
				truncated = true
				break
			}
			oldPath, newPath := parseDiffGitHeader(line)
			current = &protocol.DiffFile{
				Path:   newPath,
				Status: protocol.DiffStatusModified,
				Hunks:  []protocol.DiffHunk{},
			}
			if oldPath != "" && oldPath != newPath {
				current.OldPath = oldPath
			}
			totalBytes += len(newPath) + 48
			continue
		}

		if current == nil || skippingFile {
			continue
		}

		if currentHunk == nil {
			switch {
			case strings.HasPrefix(line, "new file mode "):
				current.Status = protocol.DiffStatusAdded
			case strings.HasPrefix(line, "deleted file mode "):
				current.Status = protocol.DiffStatusDeleted
			case strings.HasPrefix(line, "rename from "):
				current.Status = protocol.DiffStatusRenamed
				current.OldPath = unquoteGitPath(strings.TrimPrefix(line, "rename from "))
			case strings.HasPrefix(line, "rename to "):
				current.Status = protocol.DiffStatusRenamed
				current.Path = unquoteGitPath(strings.TrimPrefix(line, "rename to "))
			case strings.HasPrefix(line, "Binary files ") && strings.HasSuffix(line, " differ"),
				line == "GIT binary patch":
				current.IsBinary = true
				current.Hunks = []protocol.DiffHunk{}
				skippingFile = true
			case strings.HasPrefix(line, "@@ "):
				if h, ok := parseHunkHeader(line); ok {
					currentHunk = &h
					oldLineNo = h.OldStart
					newLineNo = h.NewStart
				}
			}
			continue
		}

		if strings.HasPrefix(line, "@@ ") {
			flushHunk()
			if h, ok := parseHunkHeader(line); ok {
				currentHunk = &h
				oldLineNo = h.OldStart
				newLineNo = h.NewStart
			}
			continue
		}

		if line == `\ No newline at end of file` {
			continue
		}
		if line == "" {
			continue
		}

		prefix := line[0]
		content := line[1:]
		switch prefix {
		case ' ', '+', '-':
			switch prefix {
			case '+':
				current.Additions++
			case '-':
				current.Deletions++
			}
			if fileLines >= limits.MaxFileLines {
				current.Truncated = true
				truncated = true
				continue
			}
			lineCost := len(content) + 32
			if totalBytes+lineCost > limits.MaxTotalBytes {
				current.Truncated = true
				truncated = true
				continue
			}
			var dl protocol.DiffLine
			switch prefix {
			case ' ':
				o, n := oldLineNo, newLineNo
				dl = protocol.DiffLine{Kind: protocol.DiffLineContext, OldLine: &o, NewLine: &n, Content: content}
				oldLineNo++
				newLineNo++
			case '+':
				n := newLineNo
				dl = protocol.DiffLine{Kind: protocol.DiffLineAdd, NewLine: &n, Content: content}
				newLineNo++
			case '-':
				o := oldLineNo
				dl = protocol.DiffLine{Kind: protocol.DiffLineDel, OldLine: &o, Content: content}
				oldLineNo++
			}
			currentHunk.Lines = append(currentHunk.Lines, dl)
			fileLines++
			totalBytes += lineCost
		default:
			// 非 hunk 行（如文件尾附注）直接跳过。
		}
	}

	flushFile()
	return files, truncated
}

func parseHunkHeader(line string) (protocol.DiffHunk, bool) {
	m := hunkHeaderRegex.FindStringSubmatch(line)
	if len(m) != 5 {
		return protocol.DiffHunk{}, false
	}
	oldStart, err := strconv.Atoi(m[1])
	if err != nil {
		return protocol.DiffHunk{}, false
	}
	oldCount := 1
	if m[2] != "" {
		if oldCount, err = strconv.Atoi(m[2]); err != nil {
			return protocol.DiffHunk{}, false
		}
	}
	newStart, err := strconv.Atoi(m[3])
	if err != nil {
		return protocol.DiffHunk{}, false
	}
	newCount := 1
	if m[4] != "" {
		if newCount, err = strconv.Atoi(m[4]); err != nil {
			return protocol.DiffHunk{}, false
		}
	}
	return protocol.DiffHunk{
		Header:   line,
		OldStart: oldStart,
		OldCount: oldCount,
		NewStart: newStart,
		NewCount: newCount,
		Lines:    []protocol.DiffLine{},
	}, true
}

func parseDiffGitHeader(line string) (string, string) {
	rest := strings.TrimPrefix(line, "diff --git ")
	first, after, ok := readDiffGitToken(rest)
	if !ok {
		return "", ""
	}
	second, _, ok := readDiffGitToken(strings.TrimLeft(after, " "))
	if !ok {
		return stripDiffPrefix(first, "a/"), ""
	}
	return stripDiffPrefix(first, "a/"), stripDiffPrefix(second, "b/")
}

func readDiffGitToken(s string) (string, string, bool) {
	if s == "" {
		return "", "", false
	}
	if s[0] == '"' {
		var sb strings.Builder
		escaped := false
		for i := 1; i < len(s); i++ {
			ch := s[i]
			if escaped {
				sb.WriteByte(ch)
				escaped = false
				continue
			}
			if ch == '\\' {
				sb.WriteByte(ch)
				escaped = true
				continue
			}
			if ch == '"' {
				raw := `"` + sb.String() + `"`
				return unquoteGitPath(raw), s[i+1:], true
			}
			sb.WriteByte(ch)
		}
		return unquoteGitPath(s), "", true
	}
	idx := strings.IndexByte(s, ' ')
	if idx < 0 {
		return s, "", true
	}
	return s[:idx], s[idx+1:], true
}

func unquoteGitPath(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if len(trimmed) >= 2 && trimmed[0] == '"' && trimmed[len(trimmed)-1] == '"' {
		if unq, err := strconv.Unquote(trimmed); err == nil {
			return unq
		}
		return trimmed[1 : len(trimmed)-1]
	}
	return trimmed
}

func stripDiffPrefix(path, prefix string) string {
	return strings.TrimPrefix(path, prefix)
}

func estimateDiffFilesBytes(files []protocol.DiffFile) int {
	total := 0
	for _, f := range files {
		total += len(f.Path) + len(f.OldPath) + 48
		for _, h := range f.Hunks {
			total += len(h.Header) + 32
			for _, l := range h.Lines {
				total += len(l.Content) + 32
			}
		}
	}
	return total
}
