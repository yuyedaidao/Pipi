import PipiMarkdown
import SwiftUI

/// 原生 GFM 表格视图：
/// - 表头采用整行铺满的平直语义底色（杜绝 `GridRow` 逐格胶囊背景），仅由外层卡片统一裁切连续圆角；
/// - 通过自定义 `MarkdownTableLayout` 同步执行「自然列宽夹逼 → 按最终列宽测量真实换行行高」两阶段布局，
///   彻底避免 `ScrollView(.horizontal)` + `Grid` 下多行单元格高度被按单行误算导致的上下文字重叠；
/// - 窄表格在 `ViewThatFits` 下自动铺满可用宽度且免横向滚动，宽表格无缝切换为横向滚动。
struct MarkdownTableView: View {
    let table: MarkdownTable

    var body: some View {
        let colCount = table.columnCount
        if colCount > 0 {
            ViewThatFits(in: .horizontal) {
                tableContent(columnCount: colCount, fillsProposedWidth: true)

                ScrollView(.horizontal, showsIndicators: true) {
                    tableContent(columnCount: colCount, fillsProposedWidth: false)
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .fixedSize(horizontal: false, vertical: true)
            }
            .background(PipiColor.bgCanvas, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
            .clipShape(.rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                    .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
            )
        } else {
            Color.clear.frame(height: 1)
        }
    }

    @ViewBuilder
    private func tableContent(columnCount: Int, fillsProposedWidth: Bool) -> some View {
        let hasHeader = !table.headers.isEmpty
        let totalRows = (hasHeader ? 1 : 0) + table.rows.count
        let dividerCount = max(0, totalRows - 1)
        let normalizedAlignments = (0 ..< columnCount).map { col in
            col < table.alignments.count ? table.alignments[col] : .none
        }

        if totalRows > 0 {
            MarkdownTableLayout(
                columnCount: columnCount,
                hasHeader: hasHeader,
                totalRows: totalRows,
                alignments: normalizedAlignments,
                fillsProposedWidth: fillsProposedWidth
            ) {
                if hasHeader {
                    Rectangle()
                        .fill(PipiColor.bgSurface)
                }

                if hasHeader {
                    ForEach(0 ..< columnCount, id: \.self) { col in
                        let cell = col < table.headers.count
                            ? table.headers[col]
                            : MarkdownTableCell(text: "", markdown: "")
                        tableCell(cell: cell, column: col, isHeader: true)
                    }
                }

                ForEach(0 ..< table.rows.count, id: \.self) { rowIdx in
                    let row = table.rows[rowIdx]
                    ForEach(0 ..< columnCount, id: \.self) { col in
                        let cell = col < row.count
                            ? row[col]
                            : MarkdownTableCell(text: "", markdown: "")
                        tableCell(cell: cell, column: col, isHeader: false)
                    }
                }

                ForEach(0 ..< dividerCount, id: \.self) { _ in
                    Rectangle()
                        .fill(PipiColor.borderSubtle)
                }
            }
        }
    }

    private func tableCell(cell: MarkdownTableCell, column: Int, isHeader: Bool) -> some View {
        Text(cell.attributed)
            .font(isHeader ? PipiTypography.caption.weight(.semibold) : PipiTypography.secondary)
            .foregroundStyle(PipiColor.textPrimary)
            .lineSpacing(isHeader ? 2 : 3)
            .multilineTextAlignment(textAlignmentForColumn(column))
            .textSelection(.enabled)
            .padding(.horizontal, PipiSpacing.medium)
            .padding(.vertical, PipiSpacing.small + 2)
    }

    private func textAlignmentForColumn(_ col: Int) -> TextAlignment {
        guard col < table.alignments.count else { return .leading }
        switch table.alignments[col] {
        case .center: return .center
        case .right: return .trailing
        case .left, .none: return .leading
        }
    }
}

/// 同步两阶段表格布局引擎（零 `@State`、零二次测量震荡，兼容 `UICollectionView` `selfSizingInvalidation = .disabled`）。
///
/// 子视图顺序约定：
/// 1. `hasHeader ? 1 : 0` 个表头整行铺满背景（`Rectangle`）；
/// 2. `totalRows * columnCount` 个单元格（行优先）；
/// 3. `max(0, totalRows - 1)` 条水平分隔线（`Rectangle`）。
private struct MarkdownTableLayout: Layout {
    struct Cache {
        var naturalColumnWidths: [CGFloat] = []
    }

    let columnCount: Int
    let hasHeader: Bool
    let totalRows: Int
    let alignments: [MarkdownTableAlignment]
    let fillsProposedWidth: Bool

    private let minColumnWidth: CGFloat = 72
    private let maxColumnWidth: CGFloat = 260
    private let minRowHeight: CGFloat = 32
    private let dividerThickness: CGFloat = 0.5

    private var headerBackgroundCount: Int { hasHeader ? 1 : 0 }
    private var dividerCount: Int { max(0, totalRows - 1) }
    private var expectedSubviewCount: Int {
        headerBackgroundCount + totalRows * columnCount + dividerCount
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache(naturalColumnWidths: measureNaturalColumnWidths(subviews: subviews))
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.naturalColumnWidths = measureNaturalColumnWidths(subviews: subviews)
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) -> CGSize {
        guard columnCount > 0, totalRows > 0, subviews.count == expectedSubviewCount else {
            return .zero
        }
        let metrics = resolveMetrics(proposalWidth: proposal.width, subviews: subviews, cache: &cache)
        return CGSize(width: metrics.totalWidth, height: metrics.totalHeight)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) {
        guard columnCount > 0, totalRows > 0, subviews.count == expectedSubviewCount else {
            return
        }
        let targetWidth = bounds.width.isFinite && bounds.width > 0 ? bounds.width : proposal.width
        let metrics = resolveMetrics(proposalWidth: targetWidth, subviews: subviews, cache: &cache)

        let cellsStart = headerBackgroundCount
        let dividersStart = cellsStart + totalRows * columnCount

        // 1. 整行铺满的表头背景（无胶囊、无列间缝隙）
        if hasHeader, let headerHeight = metrics.rowHeights.first {
            subviews[0].place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: metrics.totalWidth, height: headerHeight)
            )
        }

        // 2. 逐行逐列放置单元格（表头垂直居中，数据行顶对齐）与行间分隔线
        var currentY = bounds.minY
        for row in 0 ..< totalRows {
            let rowHeight = metrics.rowHeights[row]
            let isHeaderRow = hasHeader && row == 0
            var currentX = bounds.minX

            for col in 0 ..< columnCount {
                let colWidth = metrics.columnWidths[col]
                let cellIndex = row * columnCount + col
                let subview = subviews[cellsStart + cellIndex]
                let alignment = col < alignments.count ? alignments[col] : .none

                let cellRect = CGRect(x: currentX, y: currentY, width: colWidth, height: rowHeight)
                let placement = cellPlacement(
                    alignment: alignment,
                    isHeaderRow: isHeaderRow,
                    in: cellRect
                )
                subview.place(
                    at: placement.point,
                    anchor: placement.anchor,
                    proposal: ProposedViewSize(width: colWidth, height: nil)
                )
                currentX += colWidth
            }

            currentY += rowHeight

            if row < dividerCount {
                subviews[dividersStart + row].place(
                    at: CGPoint(x: bounds.minX, y: currentY),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: metrics.totalWidth, height: dividerThickness)
                )
                currentY += dividerThickness
            }
        }
    }

    private struct TableMetrics {
        let columnWidths: [CGFloat]
        let rowHeights: [CGFloat]
        let totalWidth: CGFloat
        let totalHeight: CGFloat
    }

    private func measureNaturalColumnWidths(subviews: Subviews) -> [CGFloat] {
        guard columnCount > 0, totalRows > 0, subviews.count == expectedSubviewCount else {
            return Array(repeating: minColumnWidth, count: max(0, columnCount))
        }
        var widths = Array(repeating: minColumnWidth, count: columnCount)
        let cellsStart = headerBackgroundCount
        for row in 0 ..< totalRows {
            for col in 0 ..< columnCount {
                let idealWidth = subviews[cellsStart + row * columnCount + col]
                    .sizeThatFits(.unspecified)
                    .width
                let clamped = min(maxColumnWidth, max(minColumnWidth, ceil(idealWidth)))
                if clamped > widths[col] {
                    widths[col] = clamped
                }
            }
        }
        return widths
    }

    private func resolveMetrics(
        proposalWidth: CGFloat?,
        subviews: Subviews,
        cache: inout Cache
    ) -> TableMetrics {
        if cache.naturalColumnWidths.count != columnCount {
            cache.naturalColumnWidths = measureNaturalColumnWidths(subviews: subviews)
        }
        var columnWidths = cache.naturalColumnWidths
        let naturalTotalWidth = columnWidths.reduce(0, +)

        if fillsProposedWidth,
           let proposedWidth = proposalWidth,
           proposedWidth.isFinite,
           proposedWidth > naturalTotalWidth,
           naturalTotalWidth > 0 {
            let extraWidth = proposedWidth - naturalTotalWidth
            var distributed: CGFloat = 0
            for col in 0 ..< columnCount {
                if col == columnCount - 1 {
                    columnWidths[col] += max(0, extraWidth - distributed)
                } else {
                    let share = floor(extraWidth * (columnWidths[col] / naturalTotalWidth))
                    columnWidths[col] += share
                    distributed += share
                }
            }
        }

        let totalWidth = columnWidths.reduce(0, +)
        let cellsStart = headerBackgroundCount
        var rowHeights = Array(repeating: minRowHeight, count: totalRows)

        for row in 0 ..< totalRows {
            var maxHeight = minRowHeight
            for col in 0 ..< columnCount {
                let cellIndex = row * columnCount + col
                let measuredHeight = subviews[cellsStart + cellIndex]
                    .sizeThatFits(ProposedViewSize(width: columnWidths[col], height: nil))
                    .height
                let ceiledHeight = max(minRowHeight, ceil(measuredHeight))
                if ceiledHeight > maxHeight {
                    maxHeight = ceiledHeight
                }
            }
            rowHeights[row] = maxHeight
        }

        let totalHeight = rowHeights.reduce(0, +) + CGFloat(dividerCount) * dividerThickness
        return TableMetrics(
            columnWidths: columnWidths,
            rowHeights: rowHeights,
            totalWidth: totalWidth,
            totalHeight: totalHeight
        )
    }

    private func cellPlacement(
        alignment: MarkdownTableAlignment,
        isHeaderRow: Bool,
        in cellRect: CGRect
    ) -> (point: CGPoint, anchor: UnitPoint) {
        let anchorY = isHeaderRow ? cellRect.midY : cellRect.minY
        switch alignment {
        case .center:
            return (
                CGPoint(x: cellRect.midX, y: anchorY),
                isHeaderRow ? .center : .top
            )
        case .right:
            return (
                CGPoint(x: cellRect.maxX, y: anchorY),
                isHeaderRow ? .trailing : .topTrailing
            )
        case .left, .none:
            return (
                CGPoint(x: cellRect.minX, y: anchorY),
                isHeaderRow ? .leading : .topLeading
            )
        }
    }
}

#Preview("宽表多行换行 + 窄表铺满") {
    let wideMarkdown = """
    | Host | 实际连接 | 用户 | 密钥 / Agent | 其他 |
    | :--- | :--- | :--- | :--- | :--- |
    | `174.136.205.131` | 同 IP，默认端口 22 | 未指定（默认 wyq） | 走 Bitwarden agent | 无保活、无 IdentitiesOnly |
    | `istore` | `192.168.100.1` | `root` | `~/.ssh/id_ed25519`（本地文件，不走 agent） | `IdentitiesOnly yes` |
    | `45.11.79.126` | 同 IP，端口 26285 | 未指定（默认 wyq） | Bitwarden agent + `id_ed25519_lisa.pub` 做选钥提示 | 保活 60s |
    | `89.42.81.65` | 同 IP，端口 28492 | 未指定（默认 wyq） | Bitwarden agent + `id_ed25519_dedione.pub` 做选钥提示 | 保活 60s |
    """
    let narrowMarkdown = """
    | 字段 | 值 |
    | :--- | ---: |
    | 协议 | v1 |
    | 状态 | 在线 |
    """
    let wideBlocks = ChatMarkdownParser.parse(wideMarkdown, idPrefix: "preview_wide")
    let narrowBlocks = ChatMarkdownParser.parse(narrowMarkdown, idPrefix: "preview_narrow")

    ScrollView {
        VStack(alignment: .leading, spacing: PipiSpacing.large) {
            Text("共 4 个 Host")
                .font(PipiTypography.heading3)
            if case let .table(table) = wideBlocks.first?.kind {
                MarkdownTableView(table: table)
            }
            Text("窄表格自动铺满")
                .font(PipiTypography.heading3)
            if case let .table(table) = narrowBlocks.first?.kind {
                MarkdownTableView(table: table)
            }
        }
        .padding(PipiSpacing.large)
    }
    .background(PipiColor.bgCanvas)
}
