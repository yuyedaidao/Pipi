package plannotator

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

func TestParseUnifiedDiff_AllKindsAndLimits(t *testing.T) {
	t.Parallel()

	raw := strings.Join([]string{
		`diff --git a/app.go b/app.go`,
		`index 1111111..2222222 100644`,
		`--- a/app.go`,
		`+++ b/app.go`,
		`@@ -1,3 +1,4 @@`,
		` package main`,
		`-var old = 1`,
		`+var old = 2`,
		`+var extra = 3`,
		`\ No newline at end of file`,
		`diff --git a/new.txt b/new.txt`,
		`new file mode 100644`,
		`--- /dev/null`,
		`+++ b/new.txt`,
		`@@ -0,0 +1,2 @@`,
		`+hello`,
		`+world`,
		`diff --git a/gone.txt b/gone.txt`,
		`deleted file mode 100644`,
		`--- a/gone.txt`,
		`+++ /dev/null`,
		`@@ -1 +0,0 @@`,
		`-bye`,
		`diff --git a/old_name.go b/new_name.go`,
		`similarity index 90%`,
		`rename from old_name.go`,
		`rename to new_name.go`,
		`@@ -1 +1 @@`,
		`-package a`,
		`+package b`,
		`diff --git a/img.png b/img.png`,
		`Binary files a/img.png and b/img.png differ`,
	}, "\n")

	files, truncated := ParseUnifiedDiff(raw, DiffLimits{MaxFiles: 10, MaxFileLines: 50, MaxTotalBytes: 64 * 1024})
	if truncated {
		t.Fatal("expected truncated=false")
	}
	if len(files) != 5 {
		t.Fatalf("expected 5 files, got %d", len(files))
	}

	if files[0].Status != protocol.DiffStatusModified || files[0].Additions != 2 || files[0].Deletions != 1 {
		t.Fatalf("unexpected modified file: %+v", files[0])
	}
	lines := files[0].Hunks[0].Lines
	if len(lines) != 4 {
		t.Fatalf("expected 4 lines, got %d", len(lines))
	}
	if lines[0].Kind != protocol.DiffLineContext || *lines[0].OldLine != 1 || *lines[0].NewLine != 1 {
		t.Fatalf("unexpected context line: %+v", lines[0])
	}
	if lines[1].Kind != protocol.DiffLineDel || *lines[1].OldLine != 2 || lines[1].NewLine != nil {
		t.Fatalf("unexpected del line: %+v", lines[1])
	}
	if lines[2].Kind != protocol.DiffLineAdd || lines[2].OldLine != nil || *lines[2].NewLine != 2 {
		t.Fatalf("unexpected add line: %+v", lines[2])
	}

	if files[1].Status != protocol.DiffStatusAdded || files[1].Additions != 2 {
		t.Fatalf("unexpected added file: %+v", files[1])
	}
	if files[2].Status != protocol.DiffStatusDeleted || files[2].Deletions != 1 {
		t.Fatalf("unexpected deleted file: %+v", files[2])
	}
	if files[3].Status != protocol.DiffStatusRenamed || files[3].OldPath != "old_name.go" || files[3].Path != "new_name.go" {
		t.Fatalf("unexpected renamed file: %+v", files[3])
	}
	if !files[4].IsBinary || len(files[4].Hunks) != 0 {
		t.Fatalf("unexpected binary file: %+v", files[4])
	}

	// 验证截断保护。
	truncFiles, wasTrunc := ParseUnifiedDiff(raw, DiffLimits{MaxFiles: 2, MaxFileLines: 2, MaxTotalBytes: 64 * 1024})
	if !wasTrunc || len(truncFiles) != 2 || !truncFiles[0].Truncated || len(truncFiles[0].Hunks[0].Lines) != 2 {
		t.Fatalf("unexpected truncation result: wasTrunc=%v files=%+v", wasTrunc, truncFiles)
	}
}

func TestGitDiffInspector_RealRepositories(t *testing.T) {
	t.Parallel()
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("git binary not available")
	}

	fixedNow := time.UnixMilli(1797600123000)
	ins := NewGitDiffInspector(WithGitNow(func() time.Time { return fixedNow }))
	ctx := context.Background()

	// 1. 非 Git 目录
	nonGit := t.TempDir()
	nonGitStatus, err := ins.Status(ctx, nonGit)
	if err != nil {
		t.Fatalf("Status on non-git dir failed: %v", err)
	}
	if nonGitStatus.IsGitRepo || nonGitStatus.ChangedFiles != 0 {
		t.Fatalf("expected non-git summary, got %+v", nonGitStatus)
	}
	nonGitDiff, err := ins.Diff(ctx, nonGit, protocol.DiffTargetWorkingTree)
	if err != nil || nonGitDiff.Summary.IsGitRepo || len(nonGitDiff.Files) != 0 {
		t.Fatalf("unexpected non-git diff: %+v err=%v", nonGitDiff, err)
	}

	// 2. 非法 target
	if _, diffErr := ins.Diff(ctx, nonGit, "invalid_target"); !errors.Is(diffErr, ErrInvalidDiffTarget) {
		t.Fatalf("expected ErrInvalidDiffTarget, got %v", diffErr)
	}

	// 3. 空仓库（unborn HEAD）
	emptyRepo := t.TempDir()
	runGitCmd(t, emptyRepo, "init", "-b", "main")
	writeFile(t, filepath.Join(emptyRepo, "staged.txt"), "one\ntwo\n")
	runGitCmd(t, emptyRepo, "add", "staged.txt")
	writeFile(t, filepath.Join(emptyRepo, "untracked.txt"), "alpha\nbeta")

	emptyStatus, err := ins.Status(ctx, emptyRepo)
	if err != nil {
		t.Fatalf("Status on unborn repo failed: %v", err)
	}
	if !emptyStatus.IsGitRepo || emptyStatus.Branch != "main" || emptyStatus.StagedFiles != 1 || emptyStatus.UntrackedFiles != 1 || emptyStatus.Additions != 4 {
		t.Fatalf("unexpected unborn status: %+v", emptyStatus)
	}
	emptyDiff, err := ins.Diff(ctx, emptyRepo, protocol.DiffTargetWorkingTree)
	if err != nil {
		t.Fatalf("Diff on unborn repo failed: %v", err)
	}
	if len(emptyDiff.Files) != 2 {
		t.Fatalf("expected 2 files in unborn working_tree diff, got %d (%+v)", len(emptyDiff.Files), emptyDiff.Files)
	}

	// 4. 已提交仓库：修改、删除、重命名、staged/unstaged、未跟踪文本/二进制、未跟踪软链防逃逸
	outsideDir := t.TempDir()
	secretPath := filepath.Join(outsideDir, "secret.txt")
	writeFile(t, secretPath, "TOP_SECRET_OUTSIDE_REPO\n")

	repo := t.TempDir()
	runGitCmd(t, repo, "init", "-b", "feature/diff")
	runGitCmd(t, repo, "config", "user.email", "test@example.com")
	runGitCmd(t, repo, "config", "user.name", "Test")
	writeFile(t, filepath.Join(repo, "mod.go"), "line1\nline2\nline3\n")
	writeFile(t, filepath.Join(repo, "del.txt"), "remove me\n")
	writeFile(t, filepath.Join(repo, "old.go"), "package old\nfunc f() {}\n")
	runGitCmd(t, repo, "add", ".")
	runGitCmd(t, repo, "commit", "-m", "initial")

	// unstaged modify
	writeFile(t, filepath.Join(repo, "mod.go"), "line1\nline2_changed\nline3\nline4\n")
	// staged delete + rename
	runGitCmd(t, repo, "rm", "del.txt")
	runGitCmd(t, repo, "mv", "old.go", "new.go")
	// untracked text & binary
	writeFile(t, filepath.Join(repo, "notes.md"), "# Note\nbody\n")
	if writeErr := os.WriteFile(filepath.Join(repo, "blob.bin"), []byte{0x89, 0x50, 0x00, 0x01}, 0o600); writeErr != nil {
		t.Fatalf("write binary file: %v", writeErr)
	}
	// untracked symlink pointing outside repo
	if symErr := os.Symlink(secretPath, filepath.Join(repo, "escape_link.txt")); symErr != nil {
		t.Fatalf("create symlink: %v", symErr)
	}

	st, err := ins.Status(ctx, repo)
	if err != nil {
		t.Fatalf("Status failed: %v", err)
	}
	if !st.IsGitRepo || st.Branch != "feature/diff" {
		t.Fatalf("unexpected repo/branch: %+v", st)
	}
	if st.StagedFiles != 2 || st.UnstagedFiles != 1 || st.UntrackedFiles != 3 {
		t.Fatalf("unexpected file counts: %+v", st)
	}

	wtDiff, err := ins.Diff(ctx, repo, protocol.DiffTargetWorkingTree)
	if err != nil {
		t.Fatalf("working_tree Diff failed: %v", err)
	}
	byPath := make(map[string]protocol.DiffFile, len(wtDiff.Files))
	for _, f := range wtDiff.Files {
		byPath[f.Path] = f
	}
	if f, ok := byPath["mod.go"]; !ok || f.Status != protocol.DiffStatusModified || f.Additions != 2 || f.Deletions != 1 {
		t.Fatalf("unexpected mod.go diff: %+v", f)
	}
	if f, ok := byPath["del.txt"]; !ok || f.Status != protocol.DiffStatusDeleted {
		t.Fatalf("unexpected del.txt diff: %+v", f)
	}
	if f, ok := byPath["new.go"]; !ok || f.Status != protocol.DiffStatusRenamed || f.OldPath != "old.go" {
		t.Fatalf("unexpected new.go rename diff: %+v", f)
	}
	if f, ok := byPath["notes.md"]; !ok || f.Status != protocol.DiffStatusUntracked || f.Additions != 2 {
		t.Fatalf("unexpected notes.md diff: %+v", f)
	}
	if f, ok := byPath["blob.bin"]; !ok || !f.IsBinary {
		t.Fatalf("expected blob.bin to be marked binary: %+v", f)
	}
	if f, ok := byPath["escape_link.txt"]; !ok || !f.Truncated || len(f.Hunks) != 0 {
		t.Fatalf("expected symlink escape_link.txt to be skipped safely without hunks: %+v", f)
	}

	// 验证 staged 仅包含 del.txt 与 new.go，不包含 mod.go 或未跟踪文件。
	stagedDiff, err := ins.Diff(ctx, repo, protocol.DiffTargetStaged)
	if err != nil {
		t.Fatalf("staged Diff failed: %v", err)
	}
	if len(stagedDiff.Files) != 2 {
		t.Fatalf("expected 2 staged files, got %d (%+v)", len(stagedDiff.Files), stagedDiff.Files)
	}

	// 验证 unstaged 仅包含 mod.go 与未跟踪文件。
	unstagedDiff, err := ins.Diff(ctx, repo, protocol.DiffTargetUnstaged)
	if err != nil {
		t.Fatalf("unstaged Diff failed: %v", err)
	}
	if len(unstagedDiff.Files) != 4 {
		t.Fatalf("expected 4 unstaged+untracked files, got %d (%+v)", len(unstagedDiff.Files), unstagedDiff.Files)
	}
}

func runGitCmd(t *testing.T, dir string, args ...string) {
	t.Helper()
	full := append([]string{"-C", dir}, args...)
	cmd := exec.Command("git", full...)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("git %v failed: %v\n%s", args, err, string(out))
	}
}

func writeFile(t *testing.T, path, content string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatalf("write file %s: %v", path, err)
	}
}
