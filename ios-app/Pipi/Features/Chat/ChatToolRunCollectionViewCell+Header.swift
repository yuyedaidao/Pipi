import PipiRuntime
import UIKit

extension ChatToolRunCollectionViewCell {
    func setupGroupHeader() {
        groupHeaderControl.addTarget(self, action: #selector(handleGroupHeaderTapped), for: .touchUpInside)
        cardView.addSubview(groupHeaderControl)

        groupSpinner.transform = CGAffineTransform(scaleX: 0.65, y: 0.65)
        groupSpinner.hidesWhenStopped = true
        groupSpinner.color = .secondaryLabel
        groupHeaderControl.addSubview(groupSpinner)

        groupFailedDot.backgroundColor = .systemRed
        groupFailedDot.layer.cornerRadius = 3.5
        groupHeaderControl.addSubview(groupFailedDot)

        groupSuccessIcon.contentMode = .scaleAspectFit
        groupSuccessIcon.tintColor = .systemGreen
        groupHeaderControl.addSubview(groupSuccessIcon)

        groupTitleLabel.numberOfLines = 1
        groupHeaderControl.addSubview(groupTitleLabel)

        groupMetaLabel.textColor = .secondaryLabel
        groupMetaLabel.numberOfLines = 1
        groupHeaderControl.addSubview(groupMetaLabel)

        groupSubtitleLabel.textColor = .secondaryLabel
        groupSubtitleLabel.numberOfLines = 1
        groupSubtitleLabel.lineBreakMode = .byTruncatingMiddle
        groupHeaderControl.addSubview(groupSubtitleLabel)

        for symbolView in groupSymbolViews {
            symbolView.contentMode = .scaleAspectFit
            symbolView.tintColor = .secondaryLabel
            symbolView.isHidden = true
            groupHeaderControl.addSubview(symbolView)
        }

        groupChevronView.contentMode = .scaleAspectFit
        groupChevronView.tintColor = .secondaryLabel
        groupHeaderControl.addSubview(groupChevronView)
    }

    func updateGroupHeaderContent(tools: [ChatToolCall], failedCount: Int, expanded: Bool) {
        let activeIdx = tools.lastIndex(where: { $0.status == .running })
        groupSpinner.stopAnimating()
        groupFailedDot.isHidden = true
        groupSuccessIcon.isHidden = true

        if let activeIdx {
            groupSpinner.startAnimating()
            groupTitleLabel.text = "正在执行 · 第 \(activeIdx + 1)/\(tools.count) 步"
            groupTitleLabel.textColor = .label
            groupMetaLabel.isHidden = true
            groupSubtitleLabel.isHidden = expanded
            groupSubtitleLabel.text = "\(tools[activeIdx].name) · \(tools[activeIdx].summary)"
        } else {
            let durations = tools.compactMap(\.durationMs)
            if !durations.isEmpty {
                groupMetaLabel.isHidden = false
                groupMetaLabel.text = ToolSemanticIcon.formatDuration(durations.reduce(0, +))
            } else {
                groupMetaLabel.isHidden = true
            }
            if failedCount > 0 {
                groupFailedDot.isHidden = false
                groupTitleLabel.text = "已执行 \(tools.count) 步 · \(failedCount) 项失败"
                groupTitleLabel.textColor = .systemRed
                let firstFailed = tools.first(where: { $0.status == .failed })
                groupSubtitleLabel.isHidden = expanded || firstFailed == nil
                groupSubtitleLabel.text = firstFailed.map { "失败 · \($0.name): \($0.summary)" }
            } else {
                groupSuccessIcon.isHidden = false
                groupTitleLabel.text = "已执行 \(tools.count) 步"
                groupTitleLabel.textColor = .label
                groupSubtitleLabel.isHidden = true
                groupSubtitleLabel.text = nil
            }
        }

        var distinctSymbols: [String] = []
        if !expanded {
            for tool in tools {
                let symbol = ToolSemanticIcon.symbolName(for: tool.name)
                if !distinctSymbols.contains(symbol) {
                    distinctSymbols.append(symbol)
                    if distinctSymbols.count == 3 { break }
                }
            }
        }
        let symFont = UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: traitCollection)
        let symConfig = UIImage.SymbolConfiguration(font: symFont, scale: .small)
        for (idx, view) in groupSymbolViews.enumerated() {
            if idx < distinctSymbols.count {
                view.isHidden = false
                view.image = UIImage(systemName: distinctSymbols[idx], withConfiguration: symConfig)
            } else {
                view.isHidden = true
            }
        }
        refreshChevronIcon(expanded: expanded)
    }

    func layoutGroupHeaderSubviews(width: CGFloat, height: CGFloat) {
        let padX = Metrics.horizontalPadding
        let centerY = height / 2
        groupSpinner.center = CGPoint(x: padX + Metrics.statusSize / 2, y: centerY)
        groupFailedDot.frame = CGRect(x: padX + (Metrics.statusSize - 7) / 2, y: centerY - 3.5, width: 7, height: 7)
        groupSuccessIcon.frame = CGRect(x: padX, y: centerY - 7, width: Metrics.statusSize, height: 14)

        let chevronW: CGFloat = 12
        groupChevronView.frame = CGRect(x: width - padX - chevronW, y: centerY - 7, width: chevronW, height: 14)

        var rightX = groupChevronView.frame.minX - Metrics.spacing
        let visibleSymbols = groupSymbolViews.filter { !$0.isHidden }
        for symbolView in visibleSymbols.reversed() {
            symbolView.frame = CGRect(x: rightX - 13, y: centerY - 6.5, width: 13, height: 13)
            rightX = symbolView.frame.minX - 4
        }
        if !visibleSymbols.isEmpty {
            rightX -= 4
        }

        let textX = padX + Metrics.statusSize + Metrics.spacing
        let maxTextW = max(1, rightX - textX)
        let titleSize = groupTitleLabel.sizeThatFits(CGSize(width: maxTextW, height: 32))
        let titleH = ceil(titleSize.height)
        let showSub = !groupSubtitleLabel.isHidden
        let subH = showSub ? ceil(groupSubtitleLabel.sizeThatFits(CGSize(width: maxTextW, height: 28)).height) : 0
        let totalTextH = titleH + (showSub ? 2 + subH : 0)
        let textTop = (height - totalTextH) / 2

        let titleW = min(maxTextW, ceil(titleSize.width))
        groupTitleLabel.frame = CGRect(x: textX, y: textTop, width: titleW, height: titleH)
        if !groupMetaLabel.isHidden {
            let metaSize = groupMetaLabel.sizeThatFits(CGSize(width: 90, height: titleH))
            let metaX = groupTitleLabel.frame.maxX + 6
            let metaW = max(0, min(ceil(metaSize.width), rightX - metaX))
            groupMetaLabel.frame = CGRect(
                x: metaX,
                y: textTop + (titleH - ceil(metaSize.height)) / 2,
                width: metaW,
                height: ceil(metaSize.height)
            )
        }
        if showSub {
            groupSubtitleLabel.frame = CGRect(x: textX, y: textTop + titleH + 2, width: maxTextW, height: subH)
        }
    }

    func measureGroupHeaderHeight(for width: CGFloat) -> CGFloat {
        let titleH = ceil(groupTitleLabel.sizeThatFits(CGSize(width: max(1, width - 80), height: 32)).height)
        let subH = groupSubtitleLabel.isHidden
            ? 0
            : 2 + ceil(groupSubtitleLabel.sizeThatFits(CGSize(width: max(1, width - 80), height: 28)).height)
        return max(36, max(16, titleH + subH) + Metrics.verticalPadding * 2)
    }

    func refreshGroupTypography() {
        let cap1 = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traitCollection)
        let boldDesc = cap1.fontDescriptor.addingAttributes([
            .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.semibold],
        ])
        groupTitleLabel.font = UIFont(descriptor: boldDesc, size: cap1.pointSize)
        groupSuccessIcon.image = UIImage(
            systemName: "checkmark.circle.fill",
            withConfiguration: UIImage.SymbolConfiguration(font: cap1, scale: .small)
        )

        let cap2Size = UIFontDescriptor.preferredFontDescriptor(
            withTextStyle: .caption2,
            compatibleWith: traitCollection
        ).pointSize
        groupMetaLabel.font = UIFontMetrics(forTextStyle: .caption2).scaledFont(
            for: UIFont.monospacedSystemFont(ofSize: cap2Size, weight: .regular),
            compatibleWith: traitCollection
        )

        let footSize = UIFontDescriptor.preferredFontDescriptor(
            withTextStyle: .footnote,
            compatibleWith: traitCollection
        ).pointSize
        groupSubtitleLabel.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(
            for: UIFont.monospacedSystemFont(ofSize: footSize, weight: .regular),
            compatibleWith: traitCollection
        )
        refreshChevronIcon(expanded: currentIsGroupExpanded)
    }

    func refreshChevronIcon(expanded: Bool) {
        let cap2 = UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: traitCollection)
        let semi = UIFont(
            descriptor: cap2.fontDescriptor.addingAttributes([
                .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.semibold],
            ]),
            size: cap2.pointSize
        )
        groupChevronView.image = UIImage(
            systemName: expanded ? "chevron.down" : "chevron.right",
            withConfiguration: UIImage.SymbolConfiguration(font: semi, scale: .small)
        )
    }
}
