import PipiProtocol
import PipiRuntime
import SwiftUI

/// 原生 Diff Review 单文件卡片（纯净语义底色，禁玻璃材质，`docs/ios-design.md §2.1 & §2.3`）。
struct DiffFileCardView: View {
    let file: DiffFile
    let isCollapsed: Bool
    let commentsByAnchorId: [String: DiffLineComment]
    let wrapCodeLines: Bool
    let onToggleCollapse: () -> Void
    let onTapLine: (DiffLineAnchor) -> Void
    let onDeleteComment: (String) -> Void

    @State private var viewportWidth: CGFloat = 320

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            fileHeaderButton

            if !isCollapsed {
                Divider()
                fileBody
            }
        }
        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PipiRadius.card, style: .continuous)
                .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
        )
        .clipShape(.rect(cornerRadius: PipiRadius.card, style: .continuous))
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            if newWidth > 0 {
                viewportWidth = newWidth
            }
        }
    }

    private var fileHeaderButton: some View {
        Button(action: onToggleCollapse) {
            HStack(spacing: PipiSpacing.small) {
                statusBadge

                VStack(alignment: .leading, spacing: 2) {
                    Text(file.path)
                        .font(.caption.monospaced().weight(.semibold))
                        .foregroundStyle(PipiColor.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.head)

                    if let oldPath = file.oldPath, !oldPath.isEmpty, oldPath != file.path {
                        Text("\(oldPath) →")
                            .font(.caption2.monospaced())
                            .foregroundStyle(PipiColor.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }

                Spacer(minLength: PipiSpacing.xSmall)

                if fileCommentCount > 0 {
                    Label("\(fileCommentCount)", systemImage: "text.bubble.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(PipiColor.semanticPending)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            PipiColor.semanticPending.opacity(0.14),
                            in: .rect(cornerRadius: 6, style: .continuous)
                        )
                        .fixedSize()
                }

                if file.isBinary {
                    Text("二进制")
                        .font(.caption2)
                        .foregroundStyle(PipiColor.textSecondary)
                        .fixedSize()
                } else {
                    HStack(spacing: 4) {
                        if file.additions > 0 {
                            Text("+\(file.additions)")
                                .foregroundStyle(PipiColor.semanticSuccess)
                        }
                        if file.deletions > 0 {
                            Text("-\(file.deletions)")
                                .foregroundStyle(PipiColor.semanticDanger)
                        }
                    }
                    .font(.caption2.monospaced().weight(.semibold))
                    .fixedSize()
                }

                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(PipiColor.textSecondary)
            }
            .padding(.horizontal, PipiSpacing.medium)
            .padding(.vertical, PipiSpacing.medium - 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var fileBody: some View {
        if file.isBinary {
            Text("二进制文件不支持移动端文本 Diff 预览。")
                .font(PipiTypography.caption)
                .foregroundStyle(PipiColor.textSecondary)
                .padding(PipiSpacing.medium)
        } else if file.hunks.isEmpty {
            Text(file.truncated ? "该文件内容过大或为符号链接，已安全跳过。" : "无文本变更行。")
                .font(PipiTypography.caption)
                .foregroundStyle(PipiColor.textSecondary)
                .padding(PipiSpacing.medium)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(file.hunks.enumerated()), id: \.offset) { hunkIndex, hunk in
                    hunkSection(hunkIndex: hunkIndex, hunk: hunk)
                }

                if file.truncated {
                    Text("已达单文件行数上限，后续改动已截断。")
                        .font(.caption2)
                        .foregroundStyle(PipiColor.semanticPending)
                        .padding(.horizontal, PipiSpacing.medium)
                        .padding(.vertical, PipiSpacing.small)
                }
            }
        }
    }

    private func hunkSection(hunkIndex: Int, hunk: DiffHunk) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(hunk.header)
                .font(.caption2.monospaced())
                .foregroundStyle(PipiColor.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, PipiSpacing.medium)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(PipiColor.bgElevated)

            if wrapCodeLines {
                ForEach(Array(hunk.lines.enumerated()), id: \.offset) { lineIndex, line in
                    let anchor = DiffLineAnchor(
                        filePath: file.path,
                        hunkIndex: hunkIndex,
                        lineIndex: lineIndex,
                        line: line
                    )
                    lineWithOptionalComment(anchor: anchor, wrapped: true)
                }
            } else {
                let segments = buildScrollSegments(hunkIndex: hunkIndex, hunk: hunk)
                ForEach(segments) { segment in
                    switch segment {
                    case let .uncommentedRun(_, anchors):
                        ScrollView(.horizontal, showsIndicators: false) {
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(anchors) { anchor in
                                    diffLineRow(anchor: anchor, comment: nil, wrapped: false)
                                }
                            }
                            .frame(minWidth: viewportWidth, alignment: .leading)
                        }
                    case let .commented(_, anchor, comment):
                        lineWithOptionalComment(anchor: anchor, comment: comment, wrapped: true)
                    }
                }
            }
        }
    }

    private func lineWithOptionalComment(
        anchor: DiffLineAnchor,
        comment: DiffLineComment? = nil,
        wrapped: Bool
    ) -> some View {
        let resolvedComment = comment ?? commentsByAnchorId[anchor.id]
        return VStack(alignment: .leading, spacing: 0) {
            diffLineRow(anchor: anchor, comment: resolvedComment, wrapped: wrapped)
            if let resolvedComment {
                inlineCommentBubble(resolvedComment, anchor: anchor)
                    .padding(.horizontal, PipiSpacing.medium)
                    .padding(.vertical, PipiSpacing.small)
                    .background(PipiColor.bgCanvas)
            }
        }
    }

    private func diffLineRow(
        anchor: DiffLineAnchor,
        comment: DiffLineComment?,
        wrapped: Bool
    ) -> some View {
        Button {
            onTapLine(anchor)
        } label: {
            HStack(alignment: .top, spacing: PipiSpacing.small) {
                Text(anchor.lineLabel)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(lineAccentColor(for: anchor.kind))
                    .frame(minWidth: 42, alignment: .trailing)

                Text(anchor.content.isEmpty ? " " : anchor.content)
                    .font(PipiTypography.codeBlock)
                    .foregroundStyle(PipiColor.textPrimary)
                    .lineLimit(wrapped ? nil : 1)
                    .fixedSize(horizontal: !wrapped, vertical: true)
                    .frame(maxWidth: wrapped ? .infinity : nil, alignment: .leading)
            }
            .padding(.horizontal, PipiSpacing.small + 2)
            .padding(.vertical, 3)
            .frame(minWidth: viewportWidth, maxWidth: wrapped ? .infinity : nil, alignment: .leading)
            .background(rowBackground(kind: anchor.kind, hasComment: comment != nil))
            .overlay(alignment: .leading) {
                if comment != nil {
                    Rectangle()
                        .fill(PipiColor.semanticPending)
                        .frame(width: 3)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func inlineCommentBubble(_ item: DiffLineComment, anchor: DiffLineAnchor) -> some View {
        HStack(alignment: .top, spacing: PipiSpacing.small) {
            VStack(alignment: .leading, spacing: 3) {
                Label("行级评论 · \(anchor.lineLabel)", systemImage: "text.bubble.fill")
                    .font(PipiTypography.caption.weight(.semibold))
                    .foregroundStyle(PipiColor.semanticPending)
                Text(item.comment)
                    .font(PipiTypography.secondary)
                    .foregroundStyle(PipiColor.textPrimary)
                    .lineSpacing(3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: PipiSpacing.medium) {
                Button("编辑") {
                    onTapLine(anchor)
                }
                .font(PipiTypography.caption.weight(.semibold))
                .foregroundStyle(PipiColor.accent)

                Button("删", role: .destructive) {
                    onDeleteComment(anchor.id)
                }
                .font(PipiTypography.caption.weight(.semibold))
                .foregroundStyle(PipiColor.semanticDanger)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, PipiSpacing.medium)
        .padding(.vertical, PipiSpacing.small + 2)
        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                .strokeBorder(PipiColor.semanticPending.opacity(0.32), lineWidth: 1)
        )
    }

    private var statusBadge: some View {
        let color: Color
        switch file.status {
        case .modified:
            color = PipiColor.accent
        case .added, .untracked:
            color = PipiColor.semanticSuccess
        case .deleted:
            color = PipiColor.semanticDanger
        case .renamed:
            color = PipiColor.semanticPending
        }
        return Text(file.status.shortBadge)
            .font(.caption2.monospaced().weight(.bold))
            .foregroundStyle(color)
            .frame(width: 20, height: 20)
            .background(color.opacity(0.14), in: .rect(cornerRadius: 5, style: .continuous))
    }

    private var fileCommentCount: Int {
        commentsByAnchorId.values.filter { $0.anchor.filePath == file.path }.count
    }

    private func lineAccentColor(for kind: DiffLineKind) -> Color {
        switch kind {
        case .add:
            return PipiColor.semanticSuccess
        case .del:
            return PipiColor.semanticDanger
        case .context:
            return PipiColor.textSecondary
        }
    }

    private func rowBackground(kind: DiffLineKind, hasComment: Bool) -> Color {
        if hasComment {
            return PipiColor.semanticPending.opacity(0.11)
        }
        switch kind {
        case .add:
            return PipiColor.semanticSuccess.opacity(0.11)
        case .del:
            return PipiColor.semanticDanger.opacity(0.11)
        case .context:
            return .clear
        }
    }

    private enum HunkScrollSegment: Identifiable {
        case uncommentedRun(id: String, anchors: [DiffLineAnchor])
        case commented(id: String, anchor: DiffLineAnchor, comment: DiffLineComment)

        var id: String {
            switch self {
            case let .uncommentedRun(id, _):
                return id
            case let .commented(id, _, _):
                return id
            }
        }
    }

    private func buildScrollSegments(hunkIndex: Int, hunk: DiffHunk) -> [HunkScrollSegment] {
        var result: [HunkScrollSegment] = []
        var run: [DiffLineAnchor] = []
        var runStart = 0

        func flushRun() {
            guard !run.isEmpty else { return }
            result.append(.uncommentedRun(id: "run_\(hunkIndex)_\(runStart)", anchors: run))
            run.removeAll(keepingCapacity: true)
        }

        for (lineIndex, line) in hunk.lines.enumerated() {
            let anchor = DiffLineAnchor(
                filePath: file.path,
                hunkIndex: hunkIndex,
                lineIndex: lineIndex,
                line: line
            )
            if let comment = commentsByAnchorId[anchor.id] {
                flushRun()
                result.append(.commented(id: "cmt_\(anchor.id)", anchor: anchor, comment: comment))
            } else {
                if run.isEmpty {
                    runStart = lineIndex
                }
                run.append(anchor)
            }
        }
        flushRun()
        return result
    }
}
