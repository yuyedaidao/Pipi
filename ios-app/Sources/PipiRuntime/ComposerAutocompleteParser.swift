import Foundation
import PipiProtocol

/// 输入框补全触发态（斜杠命令 `/` 或文件引用 `@`）。
public enum ComposerAutocompleteTrigger: Equatable, Sendable {
    case slash(query: String, startOffset: Int, endOffset: Int)
    case mention(query: String, startOffset: Int, endOffset: Int)

    /// 用于用户点击关闭浮层后的去重键（相同词条不再立即弹回）。
    public var identityKey: String {
        switch self {
        case let .slash(query, start, _):
            return "slash:\(start):\(query)"
        case let .mention(query, start, _):
            return "mention:\(start):\(query)"
        }
    }

    public var query: String {
        switch self {
        case let .slash(query, _, _), let .mention(query, _, _):
            return query
        }
    }
}

/// 斜杠命令与 `@` 文件引用解析、排序、回填与 `/compact` 提交识别工具（纯函数，零 UI 依赖）。
public enum ComposerAutocompleteParser {
    /// 检测指定光标偏移处（`nil` 表示文本末尾）是否处于 `/` 或 `@` 补全态。
    ///
    /// 触发规则：
    /// - `/` 仅在输入起始位置（允许前导空白）且查询不含空白字符时触发（避免误触 `https://` 或 `/plan 参数`）。
    /// - `@` 仅在输入起始或前接空白字符且查询不含空白字符时触发（避免误触邮箱 `a@b.com`）。
    public static func detectTrigger(in text: String, cursorOffset: Int? = nil) -> ComposerAutocompleteTrigger? {
        let totalCount = text.count
        let clampedOffset = min(max(cursorOffset ?? totalCount, 0), totalCount)
        guard let cursorIndex = text.index(text.startIndex, offsetBy: clampedOffset, limitedBy: text.endIndex) else {
            return nil
        }

        let prefix = String(text[..<cursorIndex])
        guard !prefix.isEmpty else { return nil }

        // 优先检测行首斜杠命令
        let trimmedLeadingStart = prefix.firstIndex { !$0.isWhitespace } ?? prefix.endIndex
        let afterLeading = prefix[trimmedLeadingStart...]
        if afterLeading.first == "/" {
            let querySlice = afterLeading.dropFirst()
            if !querySlice.contains(where: \.isWhitespace) {
                let startOffset = prefix.distance(from: prefix.startIndex, to: trimmedLeadingStart)
                return .slash(
                    query: String(querySlice),
                    startOffset: startOffset,
                    endOffset: clampedOffset
                )
            }
        }

        // 检测词首 @ 文件引用（从光标向左扫描直到遇到空白）
        var tokenStart = prefix.endIndex
        while tokenStart > prefix.startIndex {
            let prev = prefix.index(before: tokenStart)
            if prefix[prev].isWhitespace {
                break
            }
            tokenStart = prev
        }
        let token = prefix[tokenStart...]
        if token.first == "@" {
            let query = String(token.dropFirst())
            let startOffset = prefix.distance(from: prefix.startIndex, to: tokenStart)
            return .mention(
                query: query,
                startOffset: startOffset,
                endOffset: clampedOffset
            )
        }

        return nil
    }

    /// 将触发范围替换为 `insertion` 并返回更新后的完整文本与建议光标偏移。
    public static func applyCompletion(
        in text: String,
        startOffset: Int,
        endOffset: Int,
        insertion: String
    ) -> (text: String, cursorOffset: Int) {
        let totalCount = text.count
        let safeStart = min(max(startOffset, 0), totalCount)
        let safeEnd = min(max(endOffset, safeStart), totalCount)
        let startIdx = text.index(text.startIndex, offsetBy: safeStart)
        let endIdx = text.index(text.startIndex, offsetBy: safeEnd)

        var updated = text
        updated.replaceSubrange(startIdx ..< endIdx, with: insertion)
        return (updated, safeStart + insertion.count)
    }

    /// 对 Pi 斜杠命令进行模糊过滤与优先级排序：空查询时置顶最近使用与内置 `compact`。
    public static func filterCommands(
        _ commands: [SlashCommandDescriptor],
        query: String,
        recentNames: [String] = []
    ) -> [SlashCommandDescriptor] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let recentRank = Dictionary(
            uniqueKeysWithValues: recentNames.enumerated().map { ($0.element.lowercased(), $0.offset) }
        )

        if trimmedQuery.isEmpty {
            return commands.sorted { lhs, rhs in
                let lhsScore = defaultCommandRank(lhs, recentRank: recentRank)
                let rhsScore = defaultCommandRank(rhs, recentRank: recentRank)
                if lhsScore != rhsScore {
                    return lhsScore < rhsScore
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }

        let scored: [(cmd: SlashCommandDescriptor, score: Int)] = commands.compactMap { cmd in
            let lowerName = cmd.name.lowercased()
            let lowerDesc = cmd.description.lowercased()
            if lowerName == trimmedQuery {
                return (cmd, 1000)
            }
            if lowerName.hasPrefix(trimmedQuery) {
                return (cmd, 800)
            }
            if lowerName.contains(trimmedQuery) {
                return (cmd, 600)
            }
            if lowerDesc.contains(trimmedQuery) {
                return (cmd, 300)
            }
            return nil
        }

        return scored.sorted { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            return lhs.cmd.name.localizedStandardCompare(rhs.cmd.name) == .orderedAscending
        }.map(\.cmd)
    }

    /// 识别 `/compact` 或 `/compact <附加说明>`，避免误匹配 `/compactfoo`。
    public static func parseCompactSubmission(_ text: String) -> (isCompact: Bool, customInstructions: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("/compact") else {
            return (false, nil)
        }
        let remainder = trimmed.dropFirst("/compact".count)
        guard remainder.isEmpty || remainder.first?.isWhitespace == true else {
            return (false, nil)
        }
        let instructions = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
        return (true, instructions.isEmpty ? nil : instructions)
    }

    /// 提取待发送文本开头的斜杠命令名（供最近使用记录），非斜杠命令返回 `nil`。
    public static func extractLeadingCommandName(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return nil }
        let body = trimmed.dropFirst()
        guard let first = body.first, !first.isWhitespace else { return nil }
        let name = body.prefix { !$0.isWhitespace }
        return name.isEmpty ? nil : String(name)
    }

    private static func defaultCommandRank(_ cmd: SlashCommandDescriptor, recentRank: [String: Int]) -> Int {
        let lower = cmd.name.lowercased()
        if let idx = recentRank[lower] {
            return idx
        }
        if lower == "compact" {
            return 100
        }
        switch cmd.source.lowercased() {
        case "builtin": return 200
        case "extension": return 300
        case "prompt": return 400
        case "skill": return 500
        default: return 600
        }
    }
}

/// 模型名与思考深度档位的紧凑本地化展示工具。
public enum ThinkingLevelDisplay {
    public static func label(for rawLevel: String) -> String {
        switch rawLevel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "off": return "关闭"
        case "minimal": return "极简"
        case "low": return "低"
        case "medium": return "中"
        case "high": return "高"
        case "xhigh": return "极高"
        case "max": return "最大"
        default: return rawLevel
        }
    }

    public static func contextWindowBadge(for tokens: Int) -> String? {
        guard tokens > 0 else { return nil }
        if tokens >= 1_000_000 {
            let millions = Double(tokens) / 1_000_000.0
            let formatted = millions.truncatingRemainder(dividingBy: 1) == 0
                ? String(format: "%.0fM", millions)
                : String(format: "%.1fM", millions)
            return formatted
        }
        if tokens >= 1_000 {
            return "\(tokens / 1_000)K"
        }
        return "\(tokens)"
    }

    public static func compactModelName(
        name: String?,
        modelId: String?,
        provider: String? = nil
    ) -> String {
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedName.isEmpty {
            return trimmedName
                .replacingOccurrences(of: " (latest)", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var fallback = modelId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let provider = provider?.trimmingCharacters(in: .whitespacesAndNewlines), !provider.isEmpty {
            let prefix = provider + "/"
            if fallback.hasPrefix(prefix) {
                fallback.removeFirst(prefix.count)
            }
        }
        if let slash = fallback.lastIndex(of: "/") {
            let tail = fallback[fallback.index(after: slash)...]
            if !tail.isEmpty {
                return String(tail)
            }
        }
        return fallback.isEmpty ? "选择模型" : fallback
    }

    public static func compositeChipTitle(
        modelName: String?,
        modelId: String?,
        provider: String?,
        thinkingLevel: String?,
        showThinking: Bool
    ) -> String {
        let shortModel = compactModelName(name: modelName, modelId: modelId, provider: provider)
        guard showThinking,
              let level = thinkingLevel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !level.isEmpty,
              level.lowercased() != "off"
        else {
            return shortModel
        }
        return "\(shortModel) · \(label(for: level))"
    }
}
