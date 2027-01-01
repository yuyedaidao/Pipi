import PipiRuntime
import UIKit

/// 纯 UIKit 思考过程折叠 Cell（收起极简标题行，展开原生 TextKit 2 可划选引文 + 左侧竖条）。
@MainActor
final class ChatThinkingCollectionViewCell: ChatTranscriptBaseCell {
    struct Configuration {
        let messageId: String
        let text: String
        let isStreaming: Bool
        let isExpanded: Bool
        let topPadding: CGFloat
        let resolveMeta: (String) -> ChatTranscriptAssistantMeta?
        let onToggle: () -> Void
        let onSelectMessageText: (String) -> Void
    }

    private enum Metrics {
        static let headerVerticalPadding: CGFloat = 2
        static let headerContentSpacing: CGFloat = 6
        static let expandedTopSpacing: CGFloat = PipiSpacing.small
        static let quoteLeadingInset: CGFloat = 4
        static let quoteBarWidth: CGFloat = 2.5
        static let quoteTextGap: CGFloat = PipiSpacing.medium
    }

    private let headerControl = UIControl()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let sparklesImageView = UIImageView()
    private let titleLabel = UILabel()
    private let chevronImageView = UIImageView()

    private let expandedContainer = UIView()
    private let quoteBarView = UIView()
    private let textView = UITextView()

    private var menuDriver: ChatAssistantContextMenuDriver?
    private var currentMessageId: String?
    private var resolveMeta: ((String) -> ChatTranscriptAssistantMeta?)?
    private var onToggle: (() -> Void)?
    private var onSelectMessageText: ((String) -> Void)?

    private var appliedText: String?
    private var appliedIsStreaming = false
    private var appliedIsExpanded = false
    private var appliedContentSizeCategory: UIContentSizeCategory?

    override init(frame: CGRect) {
        super.init(frame: frame)
        appliedTopPadding = -1

        setupHeader()
        setupExpandedArea()

        let driver = ChatAssistantContextMenuDriver { [weak self] in
            guard let self, let messageId = self.currentMessageId else { return nil }
            return Self.makeAssistantContextMenu(
                messageId: messageId,
                resolveMeta: self.resolveMeta,
                onSelectMessageText: self.onSelectMessageText
            )
        }
        menuDriver = driver
        headerControl.addInteraction(UIContextMenuInteraction(delegate: driver))

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.refreshTypography()
            if self.appliedIsExpanded, let text = self.appliedText {
                self.appliedContentSizeCategory = self.traitCollection.preferredContentSizeCategory
                self.textView.attributedText = ChatProseAttributedBuilder.buildThinkingText(
                    text,
                    traitCollection: self.traitCollection
                )
            }
            self.setNeedsLayout()
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        if textView.isFirstResponder {
            textView.resignFirstResponder()
        }
        textView.selectedRange = NSRange(location: 0, length: 0)
        textView.attributedText = nil
        spinner.stopAnimating()
        appliedText = nil
        appliedIsStreaming = false
        appliedIsExpanded = false
        appliedContentSizeCategory = nil
        appliedTopPadding = -1
        currentMessageId = nil
        resolveMeta = nil
        onToggle = nil
        onSelectMessageText = nil
    }

    func configure(_ configuration: Configuration) {
        currentMessageId = configuration.messageId
        resolveMeta = configuration.resolveMeta
        onToggle = configuration.onToggle
        onSelectMessageText = configuration.onSelectMessageText

        let sizeCategory = traitCollection.preferredContentSizeCategory
        let headerChanged = appliedIsStreaming != configuration.isStreaming
            || appliedIsExpanded != configuration.isExpanded
            || appliedContentSizeCategory != sizeCategory
        let paddingChanged = appliedTopPadding != configuration.topPadding
        appliedTopPadding = configuration.topPadding

        if headerChanged {
            appliedIsStreaming = configuration.isStreaming
            appliedIsExpanded = configuration.isExpanded
            updateHeaderState(isStreaming: configuration.isStreaming, isExpanded: configuration.isExpanded)
        }

        expandedContainer.isHidden = !configuration.isExpanded
        if configuration.isExpanded {
            let textChanged = appliedText != configuration.text || appliedContentSizeCategory != sizeCategory
            appliedText = configuration.text
            appliedContentSizeCategory = sizeCategory
            if textChanged {
                applyThinkingText(configuration.text)
            }
        } else {
            appliedText = configuration.text
            appliedContentSizeCategory = sizeCategory
            if textView.isFirstResponder {
                textView.resignFirstResponder()
            }
            textView.selectedRange = NSRange(location: 0, length: 0)
            if textView.attributedText?.length ?? 0 > 0 {
                textView.attributedText = nil
            }
        }

        if headerChanged || paddingChanged {
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = contentView.bounds.width
        guard width > 1 else { return }
        let topOffset = max(0, appliedTopPadding)

        let iconSize: CGFloat = 14
        let titleSize = titleLabel.sizeThatFits(CGSize(width: max(1, width - 48), height: 44))
        let chevronSize = chevronImageView.sizeThatFits(CGSize(width: 16, height: 16))
        let headerHeight = max(20, ceil(max(iconSize, max(titleSize.height, chevronSize.height))))
            + Metrics.headerVerticalPadding * 2

        headerControl.frame = CGRect(x: 0, y: topOffset, width: width, height: headerHeight)
        let centerY = headerHeight / 2

        spinner.center = CGPoint(x: iconSize / 2, y: centerY)
        sparklesImageView.frame = CGRect(x: 0, y: centerY - iconSize / 2, width: iconSize, height: iconSize)

        let titleOriginX = iconSize + Metrics.headerContentSpacing
        titleLabel.frame = CGRect(
            x: titleOriginX,
            y: centerY - titleSize.height / 2,
            width: ceil(titleSize.width),
            height: ceil(titleSize.height)
        )

        chevronImageView.frame = CGRect(
            x: titleLabel.frame.maxX + Metrics.headerContentSpacing,
            y: centerY - chevronSize.height / 2,
            width: ceil(chevronSize.width),
            height: ceil(chevronSize.height)
        )

        guard appliedIsExpanded else { return }
        let containerTop = topOffset + headerHeight + Metrics.expandedTopSpacing
        let textOriginX = Metrics.quoteLeadingInset + Metrics.quoteBarWidth + Metrics.quoteTextGap
        let textWidth = max(1, width - textOriginX)
        let textHeight = measureExpandedTextHeight(for: textWidth)

        expandedContainer.frame = CGRect(x: 0, y: containerTop, width: width, height: textHeight)
        quoteBarView.frame = CGRect(
            x: Metrics.quoteLeadingInset,
            y: 0,
            width: Metrics.quoteBarWidth,
            height: textHeight
        )
        textView.frame = CGRect(x: textOriginX, y: 0, width: textWidth, height: textHeight)
    }

    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        let targetWidth = layoutAttributes.size.width
        guard targetWidth > 0 else { return layoutAttributes }
        let titleSize = titleLabel.sizeThatFits(CGSize(width: max(1, targetWidth - 48), height: 44))
        let headerHeight = max(20, ceil(titleSize.height)) + Metrics.headerVerticalPadding * 2
        var totalHeight = max(0, appliedTopPadding) + headerHeight
        if appliedIsExpanded {
            let textOriginX = Metrics.quoteLeadingInset + Metrics.quoteBarWidth + Metrics.quoteTextGap
            let textWidth = max(1, targetWidth - textOriginX)
            totalHeight += Metrics.expandedTopSpacing + measureExpandedTextHeight(for: textWidth)
        }
        return makeSizedAttributes(layoutAttributes, width: targetWidth, height: totalHeight)
    }

    @objc private func handleHeaderTapped() {
        onToggle?()
    }

    private func setupHeader() {
        headerControl.addTarget(self, action: #selector(handleHeaderTapped), for: .touchUpInside)
        headerControl.isAccessibilityElement = true
        headerControl.accessibilityTraits = .button
        contentView.addSubview(headerControl)

        spinner.transform = CGAffineTransform(scaleX: 0.65, y: 0.65)
        spinner.hidesWhenStopped = true
        spinner.color = .secondaryLabel
        headerControl.addSubview(spinner)

        sparklesImageView.contentMode = .scaleAspectFit
        sparklesImageView.tintColor = .secondaryLabel
        headerControl.addSubview(sparklesImageView)

        titleLabel.textColor = .secondaryLabel
        titleLabel.numberOfLines = 1
        headerControl.addSubview(titleLabel)

        chevronImageView.contentMode = .scaleAspectFit
        chevronImageView.tintColor = .secondaryLabel.withAlphaComponent(0.75)
        headerControl.addSubview(chevronImageView)

        refreshTypography()
    }

    private func setupExpandedArea() {
        expandedContainer.isHidden = true
        contentView.addSubview(expandedContainer)

        quoteBarView.backgroundColor = .separator
        quoteBarView.layer.cornerRadius = 1.25
        quoteBarView.layer.cornerCurve = .continuous
        expandedContainer.addSubview(quoteBarView)

        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.dataDetectorTypes = []
        textView.adjustsFontForContentSizeCategory = true
        textView.insetsLayoutMarginsFromSafeArea = false
        textView.delegate = self
        expandedContainer.addSubview(textView)
    }

    private func refreshTypography() {
        let baseCaption = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traitCollection)
        let titleDescriptor = baseCaption.fontDescriptor.addingAttributes([
            .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.medium],
        ])
        titleLabel.font = UIFont(descriptor: titleDescriptor, size: baseCaption.pointSize)

        let sparklesConfig = UIImage.SymbolConfiguration(font: titleLabel.font, scale: .small)
        sparklesImageView.image = UIImage(systemName: "sparkles", withConfiguration: sparklesConfig)

        let chevronFont = UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: traitCollection)
        let chevronDescriptor = chevronFont.fontDescriptor.addingAttributes([
            .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.semibold],
        ])
        let chevronConfig = UIImage.SymbolConfiguration(
            font: UIFont(descriptor: chevronDescriptor, size: chevronFont.pointSize),
            scale: .small
        )
        let chevronName = appliedIsExpanded ? "chevron.down" : "chevron.right"
        chevronImageView.image = UIImage(systemName: chevronName, withConfiguration: chevronConfig)
    }

    private func updateHeaderState(isStreaming: Bool, isExpanded: Bool) {
        if isStreaming {
            sparklesImageView.isHidden = true
            spinner.startAnimating()
            titleLabel.text = "正在思考…"
            headerControl.accessibilityLabel = "正在思考"
        } else {
            spinner.stopAnimating()
            sparklesImageView.isHidden = false
            titleLabel.text = "思考过程"
            headerControl.accessibilityLabel = isExpanded ? "收起思考过程" : "展开思考过程"
        }
        refreshTypography()
    }

    private func applyThinkingText(_ text: String) {
        let previousSelection = textView.selectedRange
        let hadSelection = textView.isFirstResponder && previousSelection.length > 0
        let built = ChatProseAttributedBuilder.buildThinkingText(text, traitCollection: traitCollection)
        textView.attributedText = built
        if hadSelection, built.length > 0 {
            let safeLocation = min(previousSelection.location, built.length)
            let safeLength = min(previousSelection.length, max(0, built.length - safeLocation))
            textView.selectedRange = NSRange(location: safeLocation, length: safeLength)
        }
    }

    private func measureExpandedTextHeight(for width: CGFloat) -> CGFloat {
        let fitting = textView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return fitting.height.isFinite ? max(16, ceil(fitting.height)) : 16
    }
}

extension ChatThinkingCollectionViewCell: UITextViewDelegate {
    func textView(
        _ textView: UITextView,
        editMenuForTextIn range: NSRange,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        Self.makeAssistantEditMenu(
            suggestedActions: suggestedActions,
            messageId: currentMessageId,
            resolveMeta: resolveMeta,
            onSelectMessageText: onSelectMessageText
        )
    }
}
