import PipiMarkdown
import PipiRuntime
import UIKit

/// 纯 UIKit 两阶段布局 GFM 表格 Cell（表头整行平直铺满、零胶囊、宽表横滑/窄表铺满、多行零重叠）。
@MainActor
final class ChatTableCollectionViewCell: ChatTranscriptBaseCell {
    struct Configuration {
        let messageId: String
        let table: MarkdownTable
        let topPadding: CGFloat
        let resolveMeta: (String) -> ChatTranscriptAssistantMeta?
        let onSelectMessageText: (String) -> Void
    }

    private let cardView = ChatCardSurfaceView()
    private let scrollView = UIScrollView()
    private let tableContentView = ChatTableContentView()

    private var menuDriver: ChatAssistantContextMenuDriver?
    private var currentMessageId: String?
    private var currentTable: MarkdownTable?
    private var resolveMeta: ((String) -> ChatTranscriptAssistantMeta?)?
    private var onSelectMessageText: ((String) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        appliedTopPadding = -1

        cardView.updateStyle(fillColor: .systemBackground, strokeColor: .separator, strokeWidth: 0.5)
        contentView.addSubview(cardView)

        scrollView.showsHorizontalScrollIndicator = true
        scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceVertical = false
        scrollView.bounces = true
        scrollView.insetsLayoutMarginsFromSafeArea = false
        cardView.addSubview(scrollView)
        scrollView.addSubview(tableContentView)

        let driver = ChatAssistantContextMenuDriver { [weak self] in
            guard let self, let messageId = self.currentMessageId else { return nil }
            var extraActions: [UIAction] = []
            if let table = self.currentTable {
                let markdownTable = Self.formatAsMarkdown(table)
                extraActions.append(
                    UIAction(title: "复制表格", image: UIImage(systemName: "tablecells")) { _ in
                        UIPasteboard.general.string = markdownTable
                    }
                )
            }
            return Self.makeAssistantContextMenu(
                messageId: messageId,
                resolveMeta: self.resolveMeta,
                extraActions: extraActions,
                onSelectMessageText: self.onSelectMessageText
            )
        }
        menuDriver = driver
        cardView.addInteraction(UIContextMenuInteraction(delegate: driver))

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            if let table = self.currentTable {
                self.tableContentView.configure(table: table, traitCollection: self.traitCollection)
            }
            self.setNeedsLayout()
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        scrollView.setContentOffset(.zero, animated: false)
        currentMessageId = nil
        currentTable = nil
        resolveMeta = nil
        onSelectMessageText = nil
        appliedTopPadding = -1
    }

    func configure(_ configuration: Configuration) {
        currentMessageId = configuration.messageId
        resolveMeta = configuration.resolveMeta
        onSelectMessageText = configuration.onSelectMessageText
        let tableChanged = currentTable != configuration.table
        let paddingChanged = appliedTopPadding != configuration.topPadding
        currentTable = configuration.table
        appliedTopPadding = configuration.topPadding

        if tableChanged {
            tableContentView.configure(table: configuration.table, traitCollection: traitCollection)
        }
        if tableChanged || paddingChanged {
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = contentView.bounds.width
        guard width > 1 else { return }

        let topOffset = max(0, appliedTopPadding)
        let metrics = tableContentView.computeMetrics(availableWidth: width)
        cardView.frame = CGRect(x: 0, y: topOffset, width: width, height: metrics.totalHeight)
        scrollView.frame = cardView.bounds
        scrollView.isScrollEnabled = metrics.totalWidth > width + 0.5
        scrollView.contentSize = CGSize(width: metrics.totalWidth, height: metrics.totalHeight)
        tableContentView.frame = CGRect(x: 0, y: 0, width: metrics.totalWidth, height: metrics.totalHeight)
        tableContentView.applyLayout(metrics: metrics)
    }

    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        let targetWidth = layoutAttributes.size.width
        guard targetWidth > 0 else { return layoutAttributes }
        let metrics = tableContentView.computeMetrics(availableWidth: targetWidth)
        return makeSizedAttributes(layoutAttributes, width: targetWidth, height: max(0, appliedTopPadding) + metrics.totalHeight)
    }

    private static func formatAsMarkdown(_ table: MarkdownTable) -> String {
        let colCount = table.columnCount
        guard colCount > 0 else { return "" }
        var lines: [String] = []
        if !table.headers.isEmpty {
            let cells = (0 ..< colCount).map { idx in
                idx < table.headers.count ? table.headers[idx].text : ""
            }
            lines.append("| " + cells.joined(separator: " | ") + " |")
            let separators = (0 ..< colCount).map { idx -> String in
                guard idx < table.alignments.count else { return "---" }
                switch table.alignments[idx] {
                case .left: return ":---"
                case .center: return ":---:"
                case .right: return "---:"
                case .none: return "---"
                }
            }
            lines.append("| " + separators.joined(separator: " | ") + " |")
        }
        for row in table.rows {
            let cells = (0 ..< colCount).map { idx in
                idx < row.count ? row[idx].text : ""
            }
            lines.append("| " + cells.joined(separator: " | ") + " |")
        }
        return lines.joined(separator: "\n")
    }
}

/// 同步两阶段纯 UIKit 表格绘制视图（单一表头铺满层 + 单一分隔线层 + 池化 `UILabel`）。
@MainActor
private final class ChatTableContentView: UIView {
    struct Metrics {
        let columnWidths: [CGFloat]
        let rowHeights: [CGFloat]
        let totalWidth: CGFloat
        let totalHeight: CGFloat
    }

    private enum Constants {
        static let minColumnWidth: CGFloat = 72
        static let maxColumnWidth: CGFloat = 260
        static let minRowHeight: CGFloat = 32
        static let horizontalPadding: CGFloat = PipiSpacing.medium
        static let verticalPadding: CGFloat = PipiSpacing.small + 2
        static let dividerThickness: CGFloat = 0.5
        static let idealMeasureWidth: CGFloat = 100_000
    }

    private let headerBackgroundLayer = CALayer()
    private let dividerLayer = CAShapeLayer()
    private var cellLabels: [UILabel] = []

    private var columnCount = 0
    private var hasHeader = false
    private var totalRows = 0
    private var alignments: [MarkdownTableAlignment] = []
    private var cachedNaturalWidths: [CGFloat] = []
    private var lastTable: MarkdownTable?
    private var lastSizeCategory: UIContentSizeCategory?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        layer.addSublayer(headerBackgroundLayer)
        layer.addSublayer(dividerLayer)
        refreshLayerColors()

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.refreshLayerColors()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(table: MarkdownTable, traitCollection: UITraitCollection) {
        let sizeCategory = traitCollection.preferredContentSizeCategory
        if lastTable == table, lastSizeCategory == sizeCategory {
            return
        }
        lastTable = table
        lastSizeCategory = sizeCategory

        columnCount = table.columnCount
        hasHeader = !table.headers.isEmpty
        totalRows = (hasHeader ? 1 : 0) + table.rows.count
        alignments = (0 ..< columnCount).map { col in
            col < table.alignments.count ? table.alignments[col] : .none
        }

        let totalCells = columnCount * totalRows
        while cellLabels.count < totalCells {
            let label = UILabel()
            label.numberOfLines = 0
            label.lineBreakMode = .byWordWrapping
            addSubview(label)
            cellLabels.append(label)
        }

        var labelIndex = 0
        if hasHeader {
            for col in 0 ..< columnCount {
                let cell = col < table.headers.count ? table.headers[col] : MarkdownTableCell(text: "", markdown: "")
                let label = cellLabels[labelIndex]
                label.isHidden = false
                label.attributedText = ChatProseAttributedBuilder.buildTableCellText(
                    cell: cell,
                    isHeader: true,
                    alignment: alignments[col],
                    traitCollection: traitCollection
                )
                labelIndex += 1
            }
        }
        for row in table.rows {
            for col in 0 ..< columnCount {
                let cell = col < row.count ? row[col] : MarkdownTableCell(text: "", markdown: "")
                let label = cellLabels[labelIndex]
                label.isHidden = false
                label.attributedText = ChatProseAttributedBuilder.buildTableCellText(
                    cell: cell,
                    isHeader: false,
                    alignment: alignments[col],
                    traitCollection: traitCollection
                )
                labelIndex += 1
            }
        }
        for idx in labelIndex ..< cellLabels.count {
            cellLabels[idx].isHidden = true
            cellLabels[idx].attributedText = nil
        }

        cachedNaturalWidths = measureNaturalColumnWidths()
    }

    func computeMetrics(availableWidth: CGFloat) -> Metrics {
        guard columnCount > 0, totalRows > 0 else {
            return Metrics(columnWidths: [], rowHeights: [], totalWidth: max(1, availableWidth), totalHeight: 1)
        }
        var widths = cachedNaturalWidths.count == columnCount
            ? cachedNaturalWidths
            : measureNaturalColumnWidths()
        let naturalTotal = widths.reduce(0, +)

        if availableWidth.isFinite, availableWidth > naturalTotal, naturalTotal > 0 {
            let extra = availableWidth - naturalTotal
            var distributed: CGFloat = 0
            for col in 0 ..< columnCount {
                if col == columnCount - 1 {
                    widths[col] += max(0, extra - distributed)
                } else {
                    let share = floor(extra * (widths[col] / naturalTotal))
                    widths[col] += share
                    distributed += share
                }
            }
        }

        let totalWidth = widths.reduce(0, +)
        var rowHeights = Array(repeating: Constants.minRowHeight, count: totalRows)
        for row in 0 ..< totalRows {
            var maxRowH = Constants.minRowHeight
            for col in 0 ..< columnCount {
                let label = cellLabels[row * columnCount + col]
                let textW = max(1, widths[col] - Constants.horizontalPadding * 2)
                let fitH = label.sizeThatFits(CGSize(width: textW, height: .greatestFiniteMagnitude)).height
                let cellH = max(Constants.minRowHeight, ceil(fitH) + Constants.verticalPadding * 2)
                if cellH > maxRowH {
                    maxRowH = cellH
                }
            }
            rowHeights[row] = maxRowH
        }
        let dividerCount = max(0, totalRows - 1)
        let totalHeight = rowHeights.reduce(0, +) + CGFloat(dividerCount) * Constants.dividerThickness
        return Metrics(columnWidths: widths, rowHeights: rowHeights, totalWidth: totalWidth, totalHeight: totalHeight)
    }

    func applyLayout(metrics: Metrics) {
        guard columnCount > 0, totalRows > 0 else {
            headerBackgroundLayer.frame = .zero
            dividerLayer.path = nil
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if hasHeader, let headerH = metrics.rowHeights.first {
            headerBackgroundLayer.frame = CGRect(x: 0, y: 0, width: metrics.totalWidth, height: headerH)
        } else {
            headerBackgroundLayer.frame = .zero
        }

        let dividerPath = UIBezierPath()
        var currentY: CGFloat = 0
        for row in 0 ..< totalRows {
            let rowH = metrics.rowHeights[row]
            let isHeaderRow = hasHeader && row == 0
            var currentX: CGFloat = 0
            for col in 0 ..< columnCount {
                let colW = metrics.columnWidths[col]
                let label = cellLabels[row * columnCount + col]
                let textW = max(1, colW - Constants.horizontalPadding * 2)
                let fitH = ceil(label.sizeThatFits(CGSize(width: textW, height: .greatestFiniteMagnitude)).height)
                let labelY = isHeaderRow
                    ? currentY + max(Constants.verticalPadding, (rowH - fitH) / 2)
                    : currentY + Constants.verticalPadding
                label.frame = CGRect(x: currentX + Constants.horizontalPadding, y: labelY, width: textW, height: fitH)
                currentX += colW
            }
            currentY += rowH
            if row < totalRows - 1 {
                dividerPath.append(UIBezierPath(rect: CGRect(x: 0, y: currentY, width: metrics.totalWidth, height: Constants.dividerThickness)))
                currentY += Constants.dividerThickness
            }
        }
        dividerLayer.frame = bounds
        dividerLayer.path = dividerPath.isEmpty ? nil : dividerPath.cgPath
        CATransaction.commit()
    }

    private func measureNaturalColumnWidths() -> [CGFloat] {
        var widths = Array(repeating: Constants.minColumnWidth, count: columnCount)
        for row in 0 ..< totalRows {
            for col in 0 ..< columnCount {
                let label = cellLabels[row * columnCount + col]
                let idealW = label.sizeThatFits(CGSize(width: Constants.idealMeasureWidth, height: .greatestFiniteMagnitude)).width
                let clamped = min(Constants.maxColumnWidth, max(Constants.minColumnWidth, ceil(idealW) + Constants.horizontalPadding * 2))
                if clamped > widths[col] {
                    widths[col] = clamped
                }
            }
        }
        return widths
    }

    private func refreshLayerColors() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        headerBackgroundLayer.backgroundColor = UIColor.secondarySystemBackground.resolvedColor(with: traitCollection).cgColor
        dividerLayer.fillColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
        CATransaction.commit()
    }
}
