import PipiProtocol
import PipiRuntime
import Testing

@Suite("ComposerAutocompleteParser 单测")
struct ComposerAutocompleteParserTests {
    @Test("斜杠命令仅在输入行首且查询无空白时触发")
    func slashTriggerRules() {
        #expect(ComposerAutocompleteParser.detectTrigger(in: "/") == .slash(query: "", startOffset: 0, endOffset: 1))
        #expect(ComposerAutocompleteParser.detectTrigger(in: "/pl") == .slash(query: "pl", startOffset: 0, endOffset: 3))
        #expect(ComposerAutocompleteParser.detectTrigger(in: "  /com", cursorOffset: 6) == .slash(query: "com", startOffset: 2, endOffset: 6))
        #expect(ComposerAutocompleteParser.detectTrigger(in: "/plan arg") == nil)
        #expect(ComposerAutocompleteParser.detectTrigger(in: "https://example.com") == nil)
        #expect(ComposerAutocompleteParser.detectTrigger(in: "你好 /plan") == nil)
    }

    @Test("@ 文件引用仅在词首触发，避免误触邮箱")
    func mentionTriggerRules() {
        #expect(ComposerAutocompleteParser.detectTrigger(in: "@") == .mention(query: "", startOffset: 0, endOffset: 1))
        #expect(ComposerAutocompleteParser.detectTrigger(in: "请看 @Comp", cursorOffset: 8) == .mention(query: "Comp", startOffset: 3, endOffset: 8))
        #expect(ComposerAutocompleteParser.detectTrigger(in: "line1\n@ios", cursorOffset: 10) == .mention(query: "ios", startOffset: 6, endOffset: 10))
        #expect(ComposerAutocompleteParser.detectTrigger(in: "user@example.com") == nil)
        #expect(ComposerAutocompleteParser.detectTrigger(in: "@a.swift 后续") == nil)
    }

    @Test("补全替换准确更新文本与光标偏移")
    func applyCompletionReplacesRange() {
        let result = ComposerAutocompleteParser.applyCompletion(
            in: "检查 @Comp 样式",
            startOffset: 3,
            endOffset: 8,
            insertion: "@ios-app/Pipi/ComposerBar.swift "
        )
        #expect(result.text == "检查 @ios-app/Pipi/ComposerBar.swift  样式")
        #expect(result.cursorOffset == 35)
    }

    @Test("斜杠命令空查询置顶最近使用与内置 compact，支持描述模糊过滤")
    func filterCommandsRanking() {
        let commands = [
            SlashCommandDescriptor(name: "skill:swift", description: "Swift 最佳实践", source: "skill"),
            SlashCommandDescriptor(name: "plan", description: "切换到计划模式", source: "extension"),
            SlashCommandDescriptor(name: "compact", description: "压缩当前会话上下文", source: "builtin"),
            SlashCommandDescriptor(name: "usage", description: "查看用量", source: "extension")
        ]

        let defaultSorted = ComposerAutocompleteParser.filterCommands(commands, query: "", recentNames: ["usage"])
        #expect(defaultSorted.map(\.name).prefix(2) == ["usage", "compact"])

        let filtered = ComposerAutocompleteParser.filterCommands(commands, query: "计划")
        #expect(filtered.map(\.name) == ["plan"])

        let prefixMatched = ComposerAutocompleteParser.filterCommands(commands, query: "sk")
        #expect(prefixMatched.map(\.name) == ["skill:swift"])
    }

    @Test("/compact 提交识别与复合模型芯片文案")
    func compactParsingAndDisplayHelpers() {
        let bare = ComposerAutocompleteParser.parseCompactSubmission("/compact")
        #expect(bare.isCompact)
        #expect(bare.customInstructions == nil)

        let withNotes = ComposerAutocompleteParser.parseCompactSubmission("  /COMPACT 保留架构结论  ")
        #expect(withNotes.isCompact)
        #expect(withNotes.customInstructions == "保留架构结论")

        #expect(!ComposerAutocompleteParser.parseCompactSubmission("/compactfoo").isCompact)
        #expect(ComposerAutocompleteParser.extractLeadingCommandName(from: "/plan check") == "plan")
        #expect(ComposerAutocompleteParser.extractLeadingCommandName(from: "hello") == nil)

        #expect(
            ThinkingLevelDisplay.compositeChipTitle(
                modelName: "DeepSeek V4.1 Flash (latest)",
                modelId: "deepseek/deepseek-v4.1-flash",
                provider: "deepseek",
                thinkingLevel: "high",
                showThinking: true
            ) == "DeepSeek V4.1 Flash · 高"
        )
        #expect(
            ThinkingLevelDisplay.compositeChipTitle(
                modelName: "GPT-4o mini",
                modelId: "gpt-4o-mini",
                provider: "openai",
                thinkingLevel: "high",
                showThinking: false
            ) == "GPT-4o mini"
        )
        #expect(ThinkingLevelDisplay.contextWindowBadge(for: 1_000_000) == "1M")
        #expect(ThinkingLevelDisplay.contextWindowBadge(for: 200_000) == "200K")
    }
}
