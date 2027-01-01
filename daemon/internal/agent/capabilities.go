package agent

import (
	"strings"

	"github.com/yuyedaidao/Pipi/daemon/internal/protocol"
)

var canonicalThinkingLevelOrder = []string{
	"off",
	"minimal",
	"low",
	"medium",
	"high",
	"xhigh",
	"max",
}

func sortAndDedupeThinkingLevels(raw []string) []string {
	seen := make(map[string]struct{}, len(raw))
	for _, item := range raw {
		lvl := strings.ToLower(strings.TrimSpace(item))
		if lvl == "" {
			continue
		}
		seen[lvl] = struct{}{}
	}
	if len(seen) == 0 {
		return nil
	}
	out := make([]string, 0, len(seen))
	for _, lvl := range canonicalThinkingLevelOrder {
		if _, ok := seen[lvl]; ok {
			out = append(out, lvl)
			delete(seen, lvl)
		}
	}
	// Preserve any future/custom level returned by newer Pi versions.
	for _, item := range raw {
		lvl := strings.ToLower(strings.TrimSpace(item))
		if _, ok := seen[lvl]; ok {
			out = append(out, lvl)
			delete(seen, lvl)
		}
	}
	return out
}

func thinkingLevelsFromMap(raw any, reasoning bool) []string {
	if m, ok := raw.(map[string]any); ok && len(m) > 0 {
		keys := make([]string, 0, len(m))
		for k, v := range m {
			if v == nil {
				continue
			}
			keys = append(keys, k)
		}
		if ordered := sortAndDedupeThinkingLevels(keys); len(ordered) > 0 {
			return ordered
		}
	}
	if reasoning {
		return []string{"off", "minimal", "low", "medium", "high"}
	}
	return []string{"off"}
}

func parseModelsFromRPCData(data map[string]any) []protocol.ModelDescriptor {
	rawList, ok := data["models"].([]any)
	if !ok {
		return []protocol.ModelDescriptor{}
	}
	out := make([]protocol.ModelDescriptor, 0, len(rawList))
	for _, item := range rawList {
		m, ok := item.(map[string]any)
		if !ok {
			continue
		}
		id := strings.TrimSpace(firstString(m, "id"))
		if id == "" {
			continue
		}
		providerName := strings.TrimSpace(firstString(m, "provider"))
		name := strings.TrimSpace(firstString(m, "name"))
		if name == "" {
			name = id
		}
		reasoning, okR := m["reasoning"].(bool)
		if !okR {
			reasoning = false
		}
		contextWindow := 0
		if cw, okCW := m["contextWindow"].(float64); okCW && cw > 0 {
			contextWindow = int(cw)
		}
		levels := thinkingLevelsFromMap(m["thinkingLevelMap"], reasoning)
		out = append(out, protocol.ModelDescriptor{
			Provider:                providerName,
			ID:                      id,
			Name:                    name,
			Reasoning:               reasoning,
			ContextWindow:           contextWindow,
			AvailableThinkingLevels: levels,
		})
	}
	return out
}

func parseCommandsFromRPCData(data map[string]any) []protocol.SlashCommandDescriptor {
	out := []protocol.SlashCommandDescriptor{
		{
			Name:        "compact",
			Description: "压缩当前会话上下文",
			Source:      "builtin",
		},
	}
	seen := map[string]struct{}{"compact": {}}

	rawList, ok := data["commands"].([]any)
	if !ok {
		return out
	}
	for _, item := range rawList {
		m, ok := item.(map[string]any)
		if !ok {
			continue
		}
		name := strings.TrimPrefix(strings.TrimSpace(firstString(m, "name")), "/")
		if name == "" || strings.EqualFold(name, "pipi") {
			continue
		}
		if _, dup := seen[name]; dup {
			continue
		}
		seen[name] = struct{}{}
		source := strings.ToLower(strings.TrimSpace(firstString(m, "source")))
		switch source {
		case "builtin", "extension", "prompt", "skill":
		default:
			source = "extension"
		}
		out = append(out, protocol.SlashCommandDescriptor{
			Name:        name,
			Description: strings.TrimSpace(firstString(m, "description")),
			Source:      source,
		})
	}
	return out
}

func parseThinkingLevelsFromRPCData(data map[string]any) []string {
	rawLevels, ok := data["levels"].([]any)
	if !ok {
		return nil
	}
	levels := make([]string, 0, len(rawLevels))
	for _, item := range rawLevels {
		if s, okStr := item.(string); okStr && strings.TrimSpace(s) != "" {
			levels = append(levels, s)
		}
	}
	return sortAndDedupeThinkingLevels(levels)
}

func splitLegacyModelRef(model, provider string) (string, string) {
	trimmedModel := strings.TrimSpace(model)
	trimmedProvider := strings.TrimSpace(provider)
	if trimmedProvider != "" || !strings.Contains(trimmedModel, "/") {
		return trimmedProvider, trimmedModel
	}
	parts := strings.SplitN(trimmedModel, "/", 2)
	if len(parts) == 2 && parts[0] != "" && parts[1] != "" {
		return parts[0], parts[1]
	}
	return trimmedProvider, trimmedModel
}
