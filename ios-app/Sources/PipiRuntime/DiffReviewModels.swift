import Foundation
import PipiProtocol

/// 原生 Diff Review 单行锚点（稳定 `id` 保障刷新后未变动行保留评论）。
public struct DiffLineAnchor: Sendable, Hashable, Identifiable {
    public let id: String
    public let filePath: String
    public let lineLabel: String
    public let kind: DiffLineKind
    public let content: String

    public init(
        filePath: String,
        hunkIndex: Int,
        lineIndex: Int,
        line: DiffLine
    ) {
        self.filePath = filePath
        kind = line.kind
        content = line.content

        switch line.kind {
        case .add:
            let num = line.newLine ?? lineIndex + 1
            lineLabel = "+L\(num)"
            id = "\(filePath)::add::\(num)"
        case .del:
            let num = line.oldLine ?? lineIndex + 1
            lineLabel = "-L\(num)"
            id = "\(filePath)::del::\(num)"
        case .context:
            let num = line.newLine ?? line.oldLine ?? lineIndex + 1
            lineLabel = "L\(num)"
            id = "\(filePath)::ctx::\(num)::h\(hunkIndex)"
        }
    }
}

/// 针对某一行 Diff 的轻量审阅评论。
public struct DiffLineComment: Sendable, Equatable, Identifiable {
    public var id: String {
        anchor.id
    }

    public let anchor: DiffLineAnchor
    public let comment: String

    public init(anchor: DiffLineAnchor, comment: String) {
        self.anchor = anchor
        self.comment = comment
    }
}

/// 将原生 Diff Review 总评与行级评论格式化为发送给 Agent 的结构化 Markdown 反馈。
public enum DiffFeedbackFormatter {
    public static func format(
        target: DiffReviewTarget,
        branch: String?,
        summary: String,
        comments: [DiffLineComment]
    ) -> String {
        let trimmedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let validComments = comments.filter { !$0.comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !trimmedSummary.isEmpty || !validComments.isEmpty else {
            return ""
        }

        var headerParts = ["## Diff Review 反馈", "范围：\(target.displayName)"]
        if let branch = branch?.trimmingCharacters(in: .whitespacesAndNewlines), !branch.isEmpty {
            headerParts.append("分支：`\(branch)`")
        }

        var sections: [String] = [headerParts.joined(separator: " · ")]
        if !trimmedSummary.isEmpty {
            sections.append(trimmedSummary)
        }

        if !validComments.isEmpty {
            let sorted = validComments.sorted { lhs, rhs in
                if lhs.anchor.filePath != rhs.anchor.filePath {
                    return lhs.anchor.filePath < rhs.anchor.filePath
                }
                return lhs.anchor.id < rhs.anchor.id
            }
            var lines: [String] = ["### 行级评论（\(sorted.count)）"]
            for (index, item) in sorted.enumerated() {
                let quote = item.anchor.content.trimmingCharacters(in: .newlines)
                let note = item.comment.trimmingCharacters(in: .whitespacesAndNewlines)
                lines.append("\(index + 1). **`\(item.anchor.filePath)` \(item.anchor.lineLabel)**")
                if !quote.isEmpty {
                    lines.append("   > `\(quote)`")
                }
                lines.append("   评论：\(note)")
            }
            sections.append(lines.joined(separator: "\n"))
        }

        return sections.joined(separator: "\n\n")
    }
}
