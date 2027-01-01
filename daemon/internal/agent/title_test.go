package agent

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestIsDefaultSessionTitle(t *testing.T) {
	if !IsDefaultSessionTitle("", "AIWork", false) {
		t.Fatalf("empty title should be default")
	}
	if !IsDefaultSessionTitle("AIWork", "AIWork", false) {
		t.Fatalf("project name title should be default")
	}
	if !IsDefaultSessionTitle("Scratchpad", "Scratchpad", true) {
		t.Fatalf("Scratchpad title should be default for scratchpad session")
	}
	if IsDefaultSessionTitle("开始修改界面", "AIWork", false) {
		t.Fatalf("explicit title should not be default")
	}
}

func TestDeriveTitleFromPrompt(t *testing.T) {
	cases := []struct {
		name string
		raw  string
		want string
	}{
		{
			name: "plain chinese prompt",
			raw:  "  排查 MessageListView 底部遮挡问题  \n第二行补充细节",
			want: "排查 MessageListView 底部遮挡问题",
		},
		{
			name: "slash command with body strips command prefix",
			raw:  "/plan 我需要消除消息列表的隐患",
			want: "我需要消除消息列表的隐患",
		},
		{
			name: "bare slash command preserved",
			raw:  "/status",
			want: "/status",
		},
		{
			name: "markdown heading and code fence skipped",
			raw:  "```swift\n# 修复会话标题\n",
			want: "修复会话标题",
		},
		{
			name: "long chinese text truncated by runes safely",
			raw:  strings.Repeat("测试标题", 20),
			want: strings.Repeat("测试标题", 12) + "…",
		},
		{
			name: "whitespace only returns empty",
			raw:  "   \n\t  ",
			want: "",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := DeriveTitleFromPrompt(tc.raw); got != tc.want {
				t.Fatalf("DeriveTitleFromPrompt(%q) = %q, want %q", tc.raw, got, tc.want)
			}
		})
	}
}

func TestExtractTitleFromSessionFile(t *testing.T) {
	tmp := t.TempDir()

	// 1. Prefer latest session_info.name over first user message
	p1 := filepath.Join(tmp, "named.jsonl")
	content1 := strings.Join([]string{
		`{"type":"session","id":"s1","cwd":"/work/AIWork"}`,
		`{"type":"message","message":{"role":"user","content":"先看下架构"}}`,
		`{"type":"session_info","name":"重构消息列表"}`,
	}, "\n") + "\n"
	if err := os.WriteFile(p1, []byte(content1), 0o600); err != nil {
		t.Fatalf("write p1: %v", err)
	}
	if got := ExtractTitleFromSessionFile(p1); got != "重构消息列表" {
		t.Fatalf("expected session_info name, got %q", got)
	}

	// 2. Fall back to first user message content blocks
	p2 := filepath.Join(tmp, "prompt.jsonl")
	content2 := strings.Join([]string{
		`{"type":"session","id":"s2","cwd":"/work/AIWork"}`,
		`{"type":"message","message":{"role":"user","content":[{"type":"text","text":"背首古诗"}]}}`,
		`{"type":"message","message":{"role":"assistant","content":"山居秋瞑"}}`,
	}, "\n") + "\n"
	if err := os.WriteFile(p2, []byte(content2), 0o600); err != nil {
		t.Fatalf("write p2: %v", err)
	}
	if got := ExtractTitleFromSessionFile(p2); got != "背首古诗" {
		t.Fatalf("expected first user prompt title, got %q", got)
	}
}
