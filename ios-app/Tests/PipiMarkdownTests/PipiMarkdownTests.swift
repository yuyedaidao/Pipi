import Foundation
import PipiMarkdown
import Testing

@Suite("PipiMarkdown Plan 分块解析与 :::question 卡片测试")
struct PipiMarkdownTests {
    @Test("解析标题、段落、有序/无序嵌套列表与围栏代码块")
    func parseStandardPlanBlocks() throws {
        let sample = """
        # 认证刷新并发改造计划

        本计划引入 `singleflight` 合并并发刷新请求，并保留 15 秒宽限期。

        ## 核心改动步骤

        - 新增 `refresh_grace_until` 字段
          - 兼容旧版本客户端重试
        - [x] 添加单元测试覆盖

        1. 更新数据库 Schema
        2. 灰度放量验证

        > 注意：严禁记录明文 refresh_token。

        ```go
        res, err, _ := s.sfGroup.Do(key, fn)
        ```
        """

        let doc = PlanMarkdownParser.parse(sample)
        #expect(doc.blocks.count == 7)

        if case let .heading(level, text, _) = doc.blocks[0].kind {
            #expect(level == 1)
            #expect(text == "认证刷新并发改造计划")
        } else {
            Issue.record("预期第 1 块为 H1 标题")
        }

        if case let .paragraph(text, _) = doc.blocks[1].kind {
            #expect(text.contains("singleflight"))
            #expect(doc.blocks[1].isCommentable)
        } else {
            Issue.record("预期第 2 块为段落")
        }

        if case let .list(ordered, _, items) = doc.blocks[3].kind {
            #expect(!ordered)
            #expect(items.count == 2)
            #expect(items[0].children.count == 1)
            #expect(items[1].isChecked == true)
        } else {
            Issue.record("预期第 4 块为无序列表")
        }

        if case let .list(ordered, startIndex, items) = doc.blocks[4].kind {
            #expect(ordered)
            #expect(startIndex == 1)
            #expect(items.count == 2)
        } else {
            Issue.record("预期第 5 块为有序列表")
        }

        if case let .blockquote(text, _) = doc.blocks[5].kind {
            #expect(text.contains("refresh_token"))
        } else {
            Issue.record("预期第 6 块为引用块")
        }

        if case let .codeBlock(language, code) = doc.blocks[6].kind {
            #expect(language == "go")
            #expect(code == "res, err, _ := s.sfGroup.Do(key, fn)")
        } else {
            Issue.record("预期第 7 块为代码块")
        }
    }

    @Test("解析 :::question 单选与多选卡片（含 Recommended、副标题与默认选中）")
    func parseQuestionSingleAndMultipleCards() throws {
        let sample = """
        # 策略确认

        :::question
        弱网并发 RefreshToken 的处理策略？
        - [x] 保留 10s~15s 宽限期并幂等返回新 Token (Recommended)
          弱网并发体验最佳，配合重放熔断保证安全
        - [ ] 严格一次性轮换（不设宽限期）
          并发刷新直接 401，需客户端自建全局串行锁
        :::

        :::question multi
        需要同步开启哪些监控指标？
        - [ ] 刷新成功率与 P99 延迟（推荐）
        - [ ] 重放熔断触发次数
        - [ ] 降级日志采样
        :::
        """

        let doc = PlanMarkdownParser.parse(sample)
        #expect(doc.questions.count == 2)

        let single = try #require(doc.questions.first)
        #expect(single.selectionMode == .single)
        #expect(single.prompt == "弱网并发 RefreshToken 的处理策略？")
        #expect(single.options.count == 2)
        #expect(single.options[0].isRecommended)
        #expect(single.options[0].isDefaultSelected)
        #expect(single.options[0].title == "保留 10s~15s 宽限期并幂等返回新 Token")
        #expect(single.options[0].detail == "弱网并发体验最佳，配合重放熔断保证安全")
        #expect(!single.options[1].isRecommended)

        let multi = try #require(doc.questions.last)
        #expect(multi.selectionMode == .multiple)
        #expect(multi.options.count == 3)
        #expect(multi.options[0].isRecommended)
        #expect(multi.options[0].title == "刷新成功率与 P99 延迟")
    }

    @Test("围栏代码块内部的 :::question 不会被误解析为交互卡片")
    func ignoreQuestionDirectiveInsideCodeFence() {
        let sample = """
        示例用法：

        ```markdown
        :::question
        这只是代码块中的示例
        - [ ] 选项 A
        :::
        ```
        """

        let doc = PlanMarkdownParser.parse(sample)
        #expect(doc.questions.isEmpty)
        #expect(doc.blocks.count == 2)
        if case let .codeBlock(language, code) = doc.blocks[1].kind {
            #expect(language == "markdown")
            #expect(code.contains(":::question"))
        } else {
            Issue.record("预期围栏代码块保持完整")
        }
    }

    @Test("空输入与畸形 Markdown（未闭合代码围栏 / 未闭合 question / 空指令）安全容错")
    func handleMalformedInputsGracefully() {
        #expect(PlanMarkdownParser.parse("").isEmpty)
        #expect(PlanMarkdownParser.parse("   \n\t\n  ").isEmpty)

        let malformed = """
        :::question
        :::

        :::question
        未闭合的问题？
        - 选项一 (Recommended)
        """
        let doc = PlanMarkdownParser.parse(malformed)
        #expect(doc.questions.count == 1)
        #expect(doc.questions[0].options.count == 1)
        #expect(doc.questions[0].options[0].isRecommended)

        let unclosedFence = """
        普通段落

        ```swift
        let x = 1
        """
        let doc2 = PlanMarkdownParser.parse(unclosedFence)
        #expect(!doc2.blocks.isEmpty)
    }

    @Test("blockId 跨多次解析保持确定性稳定，且文档顶部新增内容不影响未修改段落 ID")
    func blockIdStabilityAcrossRefreshes() {
        let version1 = """
        # 标题

        核心段落保持不变。

        重复段落。

        重复段落。
        """

        let version2 = """
        # 标题

        新增的前置说明段落。

        核心段落保持不变。

        重复段落。

        重复段落。
        """

        let doc1a = PlanMarkdownParser.parse(version1)
        let doc1b = PlanMarkdownParser.parse(version1)
        #expect(doc1a.blocks.map(\.id) == doc1b.blocks.map(\.id))

        let duplicateIds = doc1a.blocks.filter { $0.plainText == "重复段落。" }.map(\.id)
        #expect(duplicateIds.count == 2)
        #expect(duplicateIds[0] != duplicateIds[1])

        let doc2 = PlanMarkdownParser.parse(version2)
        let v1CoreId = doc1a.blocks.first { $0.plainText == "核心段落保持不变。" }?.id
        let v2CoreId = doc2.blocks.first { $0.plainText == "核心段落保持不变。" }?.id
        #expect(v1CoreId != nil)
        #expect(v1CoreId == v2CoreId)
    }
}
