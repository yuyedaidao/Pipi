package agent

import (
	"bufio"
	"encoding/json"
	"errors"
	"io"
	"os"
	"strings"
	"unicode"
)

const (
	maxDerivedTitleRunes     = 48
	maxExplicitTitleRunes    = 120
	maxSessionFileTitleBytes = 2 * 1024 * 1024
	maxSessionFileTitleLines = 256
)

// IsDefaultSessionTitle 判断会话标题是否为空或退化为项目名/随手聊默认占位。
// 返回 true 时允许由首条用户消息或历史记录自动派生标题，且禁止覆盖已有有效标题。
func IsDefaultSessionTitle(title, projectName string, isScratchpad bool) bool {
	t := strings.TrimSpace(title)
	if t == "" {
		return true
	}
	if p := strings.TrimSpace(projectName); p != "" && t == p {
		return true
	}
	if isScratchpad && (t == "Scratchpad" || t == "随手聊" || t == "随手聊会话") {
		return true
	}
	return false
}

// NormalizeExplicitSessionTitle 规范化用户手动输入的会话名称（单行空白折叠并限制最多 120 runes）。
func NormalizeExplicitSessionTitle(raw string) string {
	collapsed := collapseWhitespace(raw)
	if collapsed == "" {
		return ""
	}
	runes := []rune(collapsed)
	if len(runes) <= maxExplicitTitleRunes {
		return collapsed
	}
	return strings.TrimSpace(string(runes[:maxExplicitTitleRunes]))
}

// DeriveTitleFromPrompt 从用户首条输入中提炼单行会话标题（清洗噪音并按 48 runes 安全截断）。
func DeriveTitleFromPrompt(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return ""
	}
	normalized := strings.ReplaceAll(trimmed, "\r\n", "\n")
	normalized = strings.ReplaceAll(normalized, "\r", "\n")

	candidate := ""
	for _, line := range strings.Split(normalized, "\n") {
		clean := strings.TrimSpace(line)
		if clean == "" {
			continue
		}
		if strings.HasPrefix(clean, "```") || strings.HasPrefix(clean, "~~~") {
			continue
		}
		clean = stripLeadingMarkupNoise(clean)
		if clean == "" {
			continue
		}
		candidate = clean
		break
	}
	if candidate == "" {
		return ""
	}

	candidate = stripSlashCommandPrefix(candidate)
	candidate = collapseWhitespace(candidate)
	if candidate == "" {
		return ""
	}
	return truncateRunes(candidate, maxDerivedTitleRunes)
}

// ExtractTitleFromSessionFile 从已通过沙箱校验的 Pi JSONL 会话文件中提取标题。
// 优先级：最新 session_info.name > 首条有效 user 消息 / bashExecution 命令。
func ExtractTitleFromSessionFile(path string) string {
	cleanPath := strings.TrimSpace(path)
	if cleanPath == "" {
		return ""
	}
	// #nosec G304 -- 调用方已通过 ValidateResumeSessionFile 完成白名单与 EvalSymlinks 校验
	f, err := os.Open(cleanPath)
	if err != nil {
		return ""
	}
	defer func() {
		if closeErr := f.Close(); closeErr != nil {
			return
		}
	}()

	reader := bufio.NewReader(io.LimitReader(f, maxSessionFileTitleBytes))
	var (
		explicitName   string
		firstPrompt    string
		linesProcessed int
	)
	for linesProcessed < maxSessionFileTitleLines {
		line, readErr := reader.ReadBytes('\n')
		if len(line) > 0 {
			linesProcessed++
			name, prompt := parseSessionFileLineForTitle(line)
			if name != "" {
				explicitName = name
			}
			if firstPrompt == "" && prompt != "" {
				firstPrompt = prompt
			}
		}
		if readErr != nil {
			if errors.Is(readErr, io.EOF) {
				break
			}
			break
		}
	}

	if explicitName != "" {
		return truncateRunes(collapseWhitespace(explicitName), maxDerivedTitleRunes)
	}
	return DeriveTitleFromPrompt(firstPrompt)
}

func parseSessionFileLineForTitle(line []byte) (sessionName string, userPrompt string) {
	trimmed := strings.TrimSpace(string(line))
	if trimmed == "" || !strings.HasPrefix(trimmed, "{") {
		return "", ""
	}
	var entry struct {
		Type    string `json:"type"`
		Name    string `json:"name"`
		Message *struct {
			Role       string          `json:"role"`
			CustomType string          `json:"customType"`
			Command    string          `json:"command"`
			Content    json.RawMessage `json:"content"`
		} `json:"message"`
	}
	if err := json.Unmarshal([]byte(trimmed), &entry); err != nil {
		return "", ""
	}
	if entry.Type == "session_info" {
		if name := strings.TrimSpace(entry.Name); name != "" {
			return name, ""
		}
		return "", ""
	}
	if entry.Message == nil {
		return "", ""
	}
	if entry.Message.Role == "user" {
		return "", extractJSONMessageText(entry.Message.Content)
	}
	if entry.Message.Role == "bashExecution" || entry.Message.CustomType == "bashExecution" {
		if cmd := strings.TrimSpace(entry.Message.Command); cmd != "" {
			return "", "!" + cmd
		}
	}
	return "", ""
}

func extractJSONMessageText(raw json.RawMessage) string {
	if len(raw) == 0 {
		return ""
	}
	var str string
	if err := json.Unmarshal(raw, &str); err == nil {
		return str
	}
	var blocks []struct {
		Type string `json:"type"`
		Text string `json:"text"`
	}
	if err := json.Unmarshal(raw, &blocks); err == nil {
		parts := make([]string, 0, len(blocks))
		for _, b := range blocks {
			if b.Type == "text" && strings.TrimSpace(b.Text) != "" {
				parts = append(parts, b.Text)
			}
		}
		return strings.Join(parts, "\n")
	}
	return ""
}

func stripLeadingMarkupNoise(line string) string {
	s := strings.TrimSpace(line)
	for {
		switch {
		case strings.HasPrefix(s, "#"):
			next := strings.TrimLeft(s, "#")
			if next != s && (next == "" || strings.HasPrefix(next, " ") || strings.HasPrefix(next, "\t")) {
				s = strings.TrimSpace(next)
				continue
			}
		case strings.HasPrefix(s, ">"):
			s = strings.TrimSpace(strings.TrimPrefix(s, ">"))
			continue
		case strings.HasPrefix(s, "- "), strings.HasPrefix(s, "* "):
			s = strings.TrimSpace(s[2:])
			continue
		}
		return s
	}
}

func stripSlashCommandPrefix(line string) string {
	if !strings.HasPrefix(line, "/") {
		return line
	}
	idx := strings.IndexFunc(line, unicode.IsSpace)
	if idx <= 1 {
		return line
	}
	cmd := line[1:idx]
	for _, r := range cmd {
		if !unicode.IsLetter(r) && !unicode.IsDigit(r) && r != '-' && r != '_' {
			return line
		}
	}
	rest := strings.TrimSpace(line[idx:])
	if rest == "" {
		return line
	}
	return rest
}

func collapseWhitespace(s string) string {
	fields := strings.Fields(s)
	return strings.Join(fields, " ")
}

func truncateRunes(s string, maxRunes int) string {
	runes := []rune(s)
	if len(runes) <= maxRunes {
		return s
	}
	return strings.TrimSpace(string(runes[:maxRunes])) + "…"
}
