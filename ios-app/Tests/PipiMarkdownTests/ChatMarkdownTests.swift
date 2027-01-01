import Foundation
import PipiMarkdown
import Testing

@Suite("ChatMarkdownParser GFM 分块与 CodeSyntaxHighlighter 语义着色测试")
struct ChatMarkdownTests {
    @Test("解析标题、列表/任务框、引用、分割线、GFM 表格与代码块，且不劫持 :::question")
    func parseFullGFMChatDocument() throws {
        let sample = """
        ## 变更摘要

        已定位 `RefreshToken` 竞态问题，核心指标如下：

        | 模块 | 变更类型 | 耗时 |
        | :--- | :---: | ---: |
        | `PipiMarkdown` | **新增**表格解析 | 12ms |
        | `PipiRuntime` | 交错时间线 | 8ms |

        - [x] 支持 GFM 表格
          - 支持列对齐与行内代码
        - [ ] 后续扩展

        > 所有解析都在后台预计算，绝不放进 SwiftUI body。

        ---

        :::question
        普通对话内按文本保留
        :::

        ```swift
        @MainActor
        actor Guard {
            let count = 42 // sample
        }
        ```
        """

        let blocks = ChatMarkdownParser.parse(sample, idPrefix: "msg1")
        #expect(blocks.count == 8)

        guard case let .heading(level, headingText, _) = blocks[0].kind else {
            Issue.record("预期第 1 块为 H2 标题")
            return
        }
        #expect(level == 2)
        #expect(headingText == "变更摘要")

        guard case let .table(table) = blocks[2].kind else {
            Issue.record("预期第 3 块为 GFM 表格")
            return
        }
        #expect(table.columnCount == 3)
        #expect(table.headers.map(\.text) == ["模块", "变更类型", "耗时"])
        #expect(table.alignments == [.left, .center, .right])
        #expect(table.rows.count == 2)
        #expect(table.rows[0][0].markdown.contains("`PipiMarkdown`"))
        #expect(table.rows[0][1].markdown.contains("**新增**"))

        guard case let .list(ordered, _, items) = blocks[3].kind else {
            Issue.record("预期第 4 块为任务列表")
            return
        }
        #expect(!ordered)
        #expect(items.count == 2)
        #expect(items[0].isChecked == true)
        #expect(items[0].children.count == 1)
        #expect(items[1].isChecked == false)

        if case .thematicBreak = blocks[5].kind {
            // ok
        } else {
            Issue.record("预期第 6 块为分割线")
        }

        // :::question 在普通聊天里不会变成交互卡片，按普通段落保留
        if case let .paragraph(text, _) = blocks[6].kind {
            #expect(text.contains(":::question"))
        } else {
            Issue.record("预期第 7 块为普通段落")
        }

        guard case let .codeBlock(language, code, tokens) = blocks[7].kind else {
            Issue.record("预期第 8 块为 Swift 代码块")
            return
        }
        #expect(language == "swift")
        #expect(code.contains("actor Guard"))
        #expect(tokens.contains(where: { $0.kind == .attribute && $0.text == "@MainActor" }))
        #expect(tokens.contains(where: { $0.kind == .keyword && $0.text == "actor" }))
        #expect(tokens.contains(where: { $0.kind == .type && $0.text == "Guard" }))
        #expect(tokens.contains(where: { $0.kind == .number && $0.text == "42" }))
        #expect(tokens.contains(where: { $0.kind == .comment && $0.text == "// sample" }))
    }

    @Test("流式未闭合代码围栏与空输入安全容错")
    func streamingUnclosedFenceAndEmptyInput() throws {
        #expect(ChatMarkdownParser.parse("", idPrefix: "empty").isEmpty)
        #expect(ChatMarkdownParser.parse("   \n  ", idPrefix: "ws").isEmpty)

        let partial = """
        正在生成代码：

        ```go
        func main() {
            msg := "hello"
        """
        let blocks = ChatMarkdownParser.parse(partial, idPrefix: "stream")
        #expect(blocks.count == 2)
        guard case let .codeBlock(lang, code, tokens) = blocks[1].kind else {
            Issue.record("预期流式未闭合代码块能正常解析")
            return
        }
        #expect(lang == "go")
        #expect(code.contains("func main()"))
        #expect(tokens.contains(where: { $0.kind == .keyword && $0.text == "func" }))
        #expect(tokens.contains(where: { $0.kind == .string && $0.text == "\"hello\"" }))
    }

    @Test("CodeSyntaxHighlighter 支持多语言语义 Token 与超大文本安全降级")
    func multiLanguageSyntaxHighlightingAndSafetyCap() {
        // JSON：键为 attribute，值为 string / keyword / number
        let jsonTokens = CodeSyntaxHighlighter.highlight("{\"ok\": true, \"name\": \"pipi\", \"n\": 3}", language: "json")
        #expect(jsonTokens.contains(where: { $0.kind == .attribute && $0.text == "\"ok\"" }))
        #expect(jsonTokens.contains(where: { $0.kind == .keyword && $0.text == "true" }))
        #expect(jsonTokens.contains(where: { $0.kind == .string && $0.text == "\"pipi\"" }))
        #expect(jsonTokens.contains(where: { $0.kind == .number && $0.text == "3" }))

        // Bash：注释与环境变量
        let shTokens = CodeSyntaxHighlighter.highlight("# deploy\nexport PORT=$APP_PORT\n", language: "bash")
        #expect(shTokens.contains(where: { $0.kind == .comment && $0.text == "# deploy" }))
        #expect(shTokens.contains(where: { $0.kind == .keyword && $0.text == "export" }))
        #expect(shTokens.contains(where: { $0.kind == .attribute && $0.text == "$APP_PORT" }))

        // Python：装饰器、def、字符串与注释
        let pyTokens = CodeSyntaxHighlighter.highlight("@cache\ndef run():\n    return 'ok' # done", language: "py")
        #expect(pyTokens.contains(where: { $0.kind == .attribute && $0.text == "@cache" }))
        #expect(pyTokens.contains(where: { $0.kind == .keyword && $0.text == "def" }))
        #expect(pyTokens.contains(where: { $0.kind == .string && $0.text == "'ok'" }))
        #expect(pyTokens.contains(where: { $0.kind == .comment && $0.text == "# done" }))

        // 未知语言与超大代码块快速回退为单段 plain
        let unknown = CodeSyntaxHighlighter.highlight("SELECT * FROM sessions", language: "sql")
        #expect(unknown == [CodeToken(text: "SELECT * FROM sessions", kind: .plain)])

        let huge = String(repeating: "let x = 1\n", count: 2500)
        let capped = CodeSyntaxHighlighter.highlight(huge, language: "swift")
        #expect(capped == [CodeToken(text: huge, kind: .plain)])
    }

    @Test("parseIncremental 精确复用前序块并与完整 parse 输出一致，预解析 AttributedString 非空")
    func incrementalParsingMatchesFullParseAndReusesPrefix() {
        let chunks = [
            "第一段说明 `code`。\n\n",
            "## 小节标题\n正文内容第一行\n",
            "正文内容第二行\n\n",
            "```swift\nlet a = 1\n",
            "let b = 2\n```\n\n",
            "收尾总结。",
        ]
        var acc = ""
        var incBlocks: [ChatMarkdownBlock] = []
        for chunk in chunks {
            let prev = acc
            acc += chunk
            incBlocks = ChatMarkdownParser.parseIncremental(
                previousText: prev,
                previousBlocks: incBlocks,
                newText: acc,
                idPrefix: "inc"
            )
            let fullBlocks = ChatMarkdownParser.parse(acc, idPrefix: "inc")
            #expect(incBlocks == fullBlocks)
        }

        // 验证预解析 AttributedString 均已填充，UI body 无需重解析
        #expect(incBlocks.first?.attributed != nil)
        #expect(incBlocks.last?.attributed != nil)

        // 半截围栏起始符应直接识别为 codeBlock，避免段落→代码块跳闪
        let partialFence = "前言\n\n```sw"
        let partialBlocks = ChatMarkdownParser.parse(partialFence, idPrefix: "fence")
        #expect(partialBlocks.count == 2)
        if case let .codeBlock(lang, code, _) = partialBlocks[1].kind {
            #expect(lang == "sw")
            #expect(code.isEmpty)
        } else {
            Issue.record("预期半截围栏起始符预判为 codeBlock，实际为: \(partialBlocks[1].kind)")
        }
    }
}
