import PipiRuntime
import UIKit

extension ChatToolStepView {
    func setupHeader() {
        headerControl.addTarget(self, action: #selector(handleHeaderTapped), for: .touchUpInside)
        addSubview(headerControl)

        spinner.transform = CGAffineTransform(scaleX: 0.65, y: 0.65)
        spinner.hidesWhenStopped = true
        spinner.color = .secondaryLabel
        headerControl.addSubview(spinner)

        statusImageView.contentMode = .scaleAspectFit
        headerControl.addSubview(statusImageView)

        failedDotView.backgroundColor = .systemRed
        failedDotView.layer.cornerRadius = 3.5
        headerControl.addSubview(failedDotView)

        toolIconView.contentMode = .scaleAspectFit
        headerControl.addSubview(toolIconView)

        nameLabel.textColor = .label
        nameLabel.numberOfLines = 1
        headerControl.addSubview(nameLabel)

        summaryLabel.numberOfLines = 1
        summaryLabel.lineBreakMode = .byTruncatingMiddle
        headerControl.addSubview(summaryLabel)

        durationLabel.textColor = .secondaryLabel
        durationLabel.numberOfLines = 1
        headerControl.addSubview(durationLabel)

        chevronView.contentMode = .scaleAspectFit
        chevronView.tintColor = .secondaryLabel
        headerControl.addSubview(chevronView)
    }

    func setupOutputSection() {
        dividerView.backgroundColor = .separator
        dividerView.isHidden = true
        addSubview(dividerView)

        outputContainer.backgroundColor = UIColor.tertiarySystemBackground.withAlphaComponent(0.6)
        outputContainer.isHidden = true
        addSubview(outputContainer)

        outputTitleLabel.text = "输出"
        outputTitleLabel.textColor = .secondaryLabel
        outputContainer.addSubview(outputTitleLabel)

        showFullButton.addTarget(self, action: #selector(handleShowFullTapped), for: .touchUpInside)
        outputContainer.addSubview(showFullButton)

        copyButton.addTarget(self, action: #selector(handleCopyTapped), for: .touchUpInside)
        outputContainer.addSubview(copyButton)

        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceVertical = false
        scrollView.insetsLayoutMarginsFromSafeArea = false
        outputContainer.addSubview(scrollView)

        outputTextView.isEditable = false
        outputTextView.isSelectable = true
        outputTextView.isScrollEnabled = false
        outputTextView.backgroundColor = .clear
        outputTextView.textContainerInset = .zero
        outputTextView.textContainer.lineFragmentPadding = 0
        outputTextView.dataDetectorTypes = []
        outputTextView.adjustsFontForContentSizeCategory = true
        outputTextView.insetsLayoutMarginsFromSafeArea = false
        outputTextView.delegate = self
        scrollView.addSubview(outputTextView)
    }

    func layoutHeaderSubviews(width: CGFloat, height: CGFloat) {
        let centerY = height / 2
        let padX = Metrics.headerHorizontalPadding
        let spacing = Metrics.headerSpacing

        spinner.center = CGPoint(x: padX + Metrics.statusWidth / 2, y: centerY)
        statusImageView.frame = CGRect(x: padX, y: centerY - 6, width: Metrics.statusWidth, height: 12)
        failedDotView.frame = CGRect(x: padX + (Metrics.statusWidth - 7) / 2, y: centerY - 3.5, width: 7, height: 7)

        let iconX = padX + Metrics.statusWidth + spacing
        toolIconView.frame = CGRect(x: iconX, y: centerY - 7, width: 14, height: 14)

        let nameSize = nameLabel.sizeThatFits(CGSize(width: 180, height: height))
        let nameX = toolIconView.frame.maxX + spacing
        let nameW = ceil(nameSize.width)
        nameLabel.frame = CGRect(x: nameX, y: centerY - ceil(nameSize.height) / 2, width: nameW, height: ceil(nameSize.height))

        let chevronSize = chevronView.sizeThatFits(CGSize(width: 14, height: 14))
        let chevronW = max(10, ceil(chevronSize.width))
        chevronView.frame = CGRect(x: width - padX - chevronW, y: centerY - 7, width: chevronW, height: 14)

        var rightBoundary = chevronView.frame.minX - spacing
        if !durationLabel.isHidden {
            let durSize = durationLabel.sizeThatFits(CGSize(width: 90, height: height))
            let durW = ceil(durSize.width)
            durationLabel.frame = CGRect(
                x: rightBoundary - durW,
                y: centerY - ceil(durSize.height) / 2,
                width: durW,
                height: ceil(durSize.height)
            )
            rightBoundary = durationLabel.frame.minX - spacing
        }

        let summaryX = nameLabel.frame.maxX + spacing
        let summaryW = max(0, rightBoundary - summaryX)
        let summaryH = ceil(summaryLabel.sizeThatFits(CGSize(width: max(1, summaryW), height: height)).height)
        summaryLabel.frame = CGRect(x: summaryX, y: centerY - summaryH / 2, width: summaryW, height: summaryH)
    }

    func updateStatusIcon(for status: ToolCallStatus) {
        spinner.stopAnimating()
        statusImageView.isHidden = true
        failedDotView.isHidden = true
        switch status {
        case .running:
            spinner.startAnimating()
        case .succeeded:
            statusImageView.isHidden = false
            statusImageView.tintColor = .systemGreen
            let font = UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: traitCollection)
            statusImageView.image = UIImage(
                systemName: "checkmark",
                withConfiguration: UIImage.SymbolConfiguration(font: weightedFont(font, .semibold), scale: .small)
            )
        case .failed:
            failedDotView.isHidden = false
        }
    }

    func updateChevron(isExpanded: Bool) {
        let font = UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: traitCollection)
        chevronView.image = UIImage(
            systemName: isExpanded ? "chevron.down" : "chevron.right",
            withConfiguration: UIImage.SymbolConfiguration(font: weightedFont(font, .semibold), scale: .small)
        )
    }

    func refreshTypography() {
        let footSize = UIFontDescriptor.preferredFontDescriptor(
            withTextStyle: .footnote,
            compatibleWith: traitCollection
        ).pointSize
        let footMetrics = UIFontMetrics(forTextStyle: .footnote)
        nameLabel.font = footMetrics.scaledFont(
            for: UIFont.monospacedSystemFont(ofSize: footSize, weight: .semibold),
            compatibleWith: traitCollection
        )
        summaryLabel.font = footMetrics.scaledFont(
            for: UIFont.monospacedSystemFont(ofSize: footSize, weight: .regular),
            compatibleWith: traitCollection
        )

        let cap2Size = UIFontDescriptor.preferredFontDescriptor(
            withTextStyle: .caption2,
            compatibleWith: traitCollection
        ).pointSize
        let cap2Metrics = UIFontMetrics(forTextStyle: .caption2)
        durationLabel.font = cap2Metrics.scaledFont(
            for: UIFont.monospacedSystemFont(ofSize: cap2Size, weight: .regular),
            compatibleWith: traitCollection
        )

        let cap2Font = weightedFont(UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: traitCollection), .medium)
        outputTitleLabel.font = cap2Font

        var fullConfig = UIButton.Configuration.plain()
        fullConfig.contentInsets = .zero
        fullConfig.baseForegroundColor = .tintColor
        fullConfig.attributedTitle = AttributedString("显示全部", attributes: AttributeContainer([.font: cap2Font]))
        showFullButton.configuration = fullConfig
    }

    func applyCopyButtonStyle() {
        var config = UIButton.Configuration.plain()
        config.contentInsets = .zero
        config.imagePadding = 4
        config.baseForegroundColor = didCopy ? .systemGreen : .secondaryLabel
        let font = weightedFont(UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: traitCollection), .medium)
        config.attributedTitle = AttributedString(didCopy ? "已复制" : "复制", attributes: AttributeContainer([.font: font]))
        config.image = UIImage(
            systemName: didCopy ? "checkmark" : "doc.on.doc",
            withConfiguration: UIImage.SymbolConfiguration(font: font, scale: .small)
        )
        copyButton.configuration = config
    }

    func applyOutputText(_ text: String) {
        let prev = outputTextView.selectedRange
        let hadSelection = outputTextView.isFirstResponder && prev.length > 0
        let built = ChatProseAttributedBuilder.buildToolOutputText(text, traitCollection: traitCollection)
        outputTextView.attributedText = built
        if hadSelection, built.length > 0 {
            let safeLoc = min(prev.location, built.length)
            outputTextView.selectedRange = NSRange(location: safeLoc, length: min(prev.length, max(0, built.length - safeLoc)))
        }
    }

    func formattedDisplayedOutput(rawOutput: String, isTruncated: Bool) -> String {
        if rawOutput.isEmpty { return "（无输出内容）" }
        if isTruncated {
            let head = rawOutput.prefix(6_000)
            let tail = rawOutput.suffix(1_500)
            return "\(head)\n…（已折叠中间内容，共 \(rawOutput.count) 字符）…\n\(tail)"
        }
        return rawOutput
    }

    func measureHeaderHeight() -> CGFloat {
        let textH = max(nameLabel.sizeThatFits(CGSize(width: 200, height: 44)).height, 16)
        return ceil(textH) + Metrics.headerVerticalPadding * 2
    }

    func measureToolbarHeight() -> CGFloat {
        let labelH = ceil(outputTitleLabel.sizeThatFits(CGSize(width: 100, height: 32)).height)
        return PipiSpacing.small + max(18, labelH)
    }

    func measureBodyMetrics(for cardWidth: CGFloat) -> (contentWidth: CGFloat, height: CGFloat) {
        if currentWrapCodeLines {
            let textW = max(1, cardWidth - Metrics.outputPadding * 2)
            let fit = outputTextView.sizeThatFits(CGSize(width: textW, height: .greatestFiniteMagnitude))
            let textH = fit.height.isFinite ? max(16, ceil(fit.height)) : 16
            return (cardWidth, textH + Metrics.outputPadding * 2)
        }
        let fit = outputTextView.sizeThatFits(CGSize(width: Metrics.unwrappedMaxWidth, height: Metrics.unwrappedMaxWidth))
        let naturalW = fit.width.isFinite ? ceil(fit.width) : 0
        let naturalH = fit.height.isFinite ? max(16, ceil(fit.height)) : 16
        return (max(cardWidth, naturalW + Metrics.outputPadding * 2 + 2), naturalH + Metrics.outputPadding * 2)
    }

    private func weightedFont(_ font: UIFont, _ weight: UIFont.Weight) -> UIFont {
        UIFont(
            descriptor: font.fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]]),
            size: font.pointSize
        )
    }
}
