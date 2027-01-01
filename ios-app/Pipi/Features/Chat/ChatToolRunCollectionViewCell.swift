import PipiRuntime
import UIKit

/// 纯 UIKit 工具运行卡片 Cell（支持单步直接展示与连续 2+ 步聚合折叠，复用池化 `ChatToolStepView`）。
@MainActor
final class ChatToolRunCollectionViewCell: ChatTranscriptBaseCell {
    struct Configuration {
        let messageId: String
        let tools: [ChatToolCall]
        let isGroupExpanded: Bool
        let expandedStepIds: Set<String>
        let fullOutputIds: Set<String>
        let wrapCodeLines: Bool
        let hapticsEnabled: Bool
        let resolveMeta: (String) -> ChatTranscriptAssistantMeta?
        let topPadding: CGFloat
        let onToggleGroup: () -> Void
        let onToggleToolStep: (String) -> Void
        let onShowFullOutput: (String) -> Void
        let onSelectMessageText: (String) -> Void
    }

    enum Metrics {
        static let horizontalPadding: CGFloat = PipiSpacing.medium
        static let verticalPadding: CGFloat = PipiSpacing.small + 2
        static let spacing: CGFloat = PipiSpacing.small
        static let dividerThickness: CGFloat = 0.5
        static let statusSize: CGFloat = 14
    }

    let cardView = ChatCardSurfaceView()
    let groupHeaderControl = UIControl()
    let groupSpinner = UIActivityIndicatorView(style: .medium)
    let groupFailedDot = UIView()
    let groupSuccessIcon = UIImageView()
    let groupTitleLabel = UILabel()
    let groupMetaLabel = UILabel()
    let groupSubtitleLabel = UILabel()
    let groupSymbolViews: [UIImageView] = [UIImageView(), UIImageView(), UIImageView()]
    let groupChevronView = UIImageView()
    let groupHeaderDivider = UIView()

    private var stepViews: [ChatToolStepView] = []
    private var stepDividers: [UIView] = []

    private var menuDriver: ChatAssistantContextMenuDriver?
    private var currentMessageId: String?
    private var currentTools: [ChatToolCall] = []
    var currentIsGroupExpanded = false
    private var resolveMeta: ((String) -> ChatTranscriptAssistantMeta?)?
    private var onToggleGroup: (() -> Void)?
    private var onSelectMessageText: ((String) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        appliedTopPadding = -1

        contentView.addSubview(cardView)
        setupGroupHeader()

        groupHeaderDivider.backgroundColor = .separator
        cardView.addSubview(groupHeaderDivider)

        let driver = ChatAssistantContextMenuDriver { [weak self] in
            guard let self, let messageId = self.currentMessageId else { return nil }
            return Self.makeAssistantContextMenu(
                messageId: messageId,
                resolveMeta: self.resolveMeta,
                onSelectMessageText: self.onSelectMessageText
            )
        }
        menuDriver = driver
        cardView.addInteraction(UIContextMenuInteraction(delegate: driver))

        refreshGroupTypography()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.refreshGroupTypography()
            self.setNeedsLayout()
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        groupSpinner.stopAnimating()
        for step in stepViews {
            step.resetForReuse()
            step.isHidden = true
        }
        for divider in stepDividers {
            divider.isHidden = true
        }
        currentMessageId = nil
        currentTools = []
        currentIsGroupExpanded = false
        resolveMeta = nil
        onToggleGroup = nil
        onSelectMessageText = nil
        appliedTopPadding = -1
    }

    func configure(_ configuration: Configuration) {
        currentMessageId = configuration.messageId
        currentTools = configuration.tools
        currentIsGroupExpanded = configuration.isGroupExpanded
        resolveMeta = configuration.resolveMeta
        onToggleGroup = configuration.onToggleGroup
        onSelectMessageText = configuration.onSelectMessageText
        appliedTopPadding = configuration.topPadding

        let failedCount = configuration.tools.filter { $0.status == .failed }.count
        let borderColor: UIColor = failedCount > 0 ? UIColor.systemRed.withAlphaComponent(0.55) : .separator
        cardView.updateStyle(
            fillColor: .secondarySystemBackground,
            strokeColor: borderColor,
            strokeWidth: failedCount > 0 ? 0.8 : 0.5
        )

        if configuration.tools.count == 1, let singleTool = configuration.tools.first {
            configureSingleTool(singleTool, configuration: configuration)
        } else {
            configureToolGroup(configuration: configuration, failedCount: failedCount)
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = contentView.bounds.width
        guard width > 1, !currentTools.isEmpty else { return }
        let topOffset = max(0, appliedTopPadding)

        if currentTools.count == 1 {
            let stepH = stepViews[0].heightThatFits(width: width)
            cardView.frame = CGRect(x: 0, y: topOffset, width: width, height: stepH)
            stepViews[0].frame = CGRect(x: 0, y: 0, width: width, height: stepH)
            return
        }

        let headerH = measureGroupHeaderHeight(for: width)
        groupHeaderControl.frame = CGRect(x: 0, y: 0, width: width, height: headerH)
        layoutGroupHeaderSubviews(width: width, height: headerH)

        guard currentIsGroupExpanded else {
            cardView.frame = CGRect(x: 0, y: topOffset, width: width, height: headerH)
            return
        }

        groupHeaderDivider.frame = CGRect(x: 0, y: headerH, width: width, height: Metrics.dividerThickness)
        var cursorY = headerH + Metrics.dividerThickness
        for index in 0 ..< currentTools.count {
            let stepH = stepViews[index].heightThatFits(width: width)
            stepViews[index].frame = CGRect(x: 0, y: cursorY, width: width, height: stepH)
            cursorY += stepH
            if index < currentTools.count - 1 {
                stepDividers[index].frame = CGRect(
                    x: Metrics.horizontalPadding,
                    y: cursorY,
                    width: max(0, width - Metrics.horizontalPadding),
                    height: Metrics.dividerThickness
                )
                cursorY += Metrics.dividerThickness
            }
        }
        cardView.frame = CGRect(x: 0, y: topOffset, width: width, height: cursorY)
    }

    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        let targetWidth = layoutAttributes.size.width
        guard targetWidth > 0 else { return layoutAttributes }
        let topOffset = max(0, appliedTopPadding)

        if currentTools.isEmpty {
            return makeSizedAttributes(layoutAttributes, width: targetWidth, height: max(1, topOffset))
        }
        if currentTools.count == 1 {
            let stepH = stepViews[0].heightThatFits(width: targetWidth)
            return makeSizedAttributes(layoutAttributes, width: targetWidth, height: topOffset + stepH)
        }
        var totalHeight = measureGroupHeaderHeight(for: targetWidth)
        if currentIsGroupExpanded {
            totalHeight += Metrics.dividerThickness
            for index in 0 ..< currentTools.count {
                totalHeight += stepViews[index].heightThatFits(width: targetWidth)
                if index < currentTools.count - 1 {
                    totalHeight += Metrics.dividerThickness
                }
            }
        }
        return makeSizedAttributes(layoutAttributes, width: targetWidth, height: topOffset + totalHeight)
    }

    @objc func handleGroupHeaderTapped() {
        onToggleGroup?()
    }

    private func configureSingleTool(_ tool: ChatToolCall, configuration: Configuration) {
        groupHeaderControl.isHidden = true
        groupHeaderDivider.isHidden = true
        groupSpinner.stopAnimating()

        ensureStepPool(count: 1)
        for index in 1 ..< stepViews.count {
            stepViews[index].resetForReuse()
            stepViews[index].isHidden = true
        }
        for divider in stepDividers {
            divider.isHidden = true
        }

        let step = stepViews[0]
        step.isHidden = false
        step.configure(
            ChatToolStepView.Configuration(
                messageId: configuration.messageId,
                tool: tool,
                isExpanded: configuration.isGroupExpanded,
                showFullOutput: configuration.fullOutputIds.contains(tool.id),
                wrapCodeLines: configuration.wrapCodeLines,
                hapticsEnabled: configuration.hapticsEnabled,
                resolveMeta: configuration.resolveMeta,
                onToggle: configuration.onToggleGroup,
                onShowFullOutput: { configuration.onShowFullOutput(tool.id) },
                onSelectMessageText: configuration.onSelectMessageText
            )
        )
    }

    private func configureToolGroup(configuration: Configuration, failedCount: Int) {
        groupHeaderControl.isHidden = false
        groupHeaderDivider.isHidden = !configuration.isGroupExpanded
        updateGroupHeaderContent(tools: configuration.tools, failedCount: failedCount, expanded: configuration.isGroupExpanded)

        guard configuration.isGroupExpanded else {
            for step in stepViews {
                step.resetForReuse()
                step.isHidden = true
            }
            for divider in stepDividers {
                divider.isHidden = true
            }
            return
        }

        ensureStepPool(count: configuration.tools.count)
        for (index, tool) in configuration.tools.enumerated() {
            let step = stepViews[index]
            step.isHidden = false
            step.configure(
                ChatToolStepView.Configuration(
                    messageId: configuration.messageId,
                    tool: tool,
                    isExpanded: configuration.expandedStepIds.contains(tool.id),
                    showFullOutput: configuration.fullOutputIds.contains(tool.id),
                    wrapCodeLines: configuration.wrapCodeLines,
                    hapticsEnabled: configuration.hapticsEnabled,
                    resolveMeta: configuration.resolveMeta,
                    onToggle: { configuration.onToggleToolStep(tool.id) },
                    onShowFullOutput: { configuration.onShowFullOutput(tool.id) },
                    onSelectMessageText: configuration.onSelectMessageText
                )
            )
            if index < configuration.tools.count - 1 {
                stepDividers[index].isHidden = false
            }
        }
        for index in configuration.tools.count ..< stepViews.count {
            stepViews[index].resetForReuse()
            stepViews[index].isHidden = true
        }
        for index in max(0, configuration.tools.count - 1) ..< stepDividers.count {
            stepDividers[index].isHidden = true
        }
    }

    private func ensureStepPool(count: Int) {
        while stepViews.count < count {
            let step = ChatToolStepView()
            cardView.addSubview(step)
            stepViews.append(step)
        }
        let neededDividers = max(0, count - 1)
        while stepDividers.count < neededDividers {
            let divider = UIView()
            divider.backgroundColor = .separator
            cardView.addSubview(divider)
            stepDividers.append(divider)
        }
    }
}
