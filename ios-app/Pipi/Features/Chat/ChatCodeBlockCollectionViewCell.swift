import PipiMarkdown
import PipiRuntime
import UIKit

/// 纯 UIKit 语法高亮代码块 Cell（零 `UIHostingConfiguration`，支持横滑/换行偏好、一键复制与局部蓝点划选）。
@MainActor
final class ChatCodeBlockCollectionViewCell: ChatTranscriptBaseCell {
    struct Configuration {
        let messageId: String
        let language: String?
        let code: String
        let tokens: [CodeToken]
        let wrapLines: Bool
        let hapticsEnabled: Bool
        let topPadding: CGFloat
        let resolveMeta: (String) -> ChatTranscriptAssistantMeta?
        let onSelectMessageText: (String) -> Void
    }

    private enum Metrics {
        static let headerHorizontalPadding: CGFloat = PipiSpacing.medium
        static let headerVerticalPadding: CGFloat = 6
        static let minHeaderHeight: CGFloat = 30
        static let dividerThickness: CGFloat = 0.5
        static let bodyPadding: CGFloat = PipiSpacing.medium
        static let unwrappedMaxWidth: CGFloat = 100_000
    }

    private let cardView = ChatCardSurfaceView()
    private let headerView = UIView()
    private let languageLabel = UILabel()
    private let copyButton = UIButton(type: .system)
    private let dividerView = UIView()
    private let scrollView = UIScrollView()
    private let textView = UITextView()

    private var menuDriver: ChatAssistantContextMenuDriver?
    private var currentMessageId: String?
    private var currentLanguage: String?
    private var currentCode: String = ""
    private var currentTokens: [CodeToken] = []
    private var currentWrapLines = false
    private var currentHapticsEnabled = true
    private var appliedContentSizeCategory: UIContentSizeCategory?
    private var resolveMeta: ((String) -> ChatTranscriptAssistantMeta?)?
    private var onSelectMessageText: ((String) -> Void)?

    private var copyResetTask: Task<Void, Never>?
    private var didCopy = false
    private let feedbackGenerator = UISelectionFeedbackGenerator()

    override init(frame: CGRect) {
        super.init(frame: frame)
        appliedTopPadding = -1

        cardView.updateStyle(fillColor: .secondarySystemBackground, strokeColor: .separator, strokeWidth: 0.5)
        contentView.addSubview(cardView)

        cardView.addSubview(headerView)
        languageLabel.textColor = .secondaryLabel
        languageLabel.numberOfLines = 1
        headerView.addSubview(languageLabel)

        copyButton.addTarget(self, action: #selector(handleCopyTapped), for: .touchUpInside)
        headerView.addSubview(copyButton)

        dividerView.backgroundColor = .separator
        cardView.addSubview(dividerView)

        scrollView.showsHorizontalScrollIndicator = true
        scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceVertical = false
        scrollView.alwaysBounceHorizontal = false
        scrollView.bounces = true
        scrollView.insetsLayoutMarginsFromSafeArea = false
        cardView.addSubview(scrollView)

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
        scrollView.addSubview(textView)

        let driver = ChatAssistantContextMenuDriver { [weak self] in
            guard let self, let messageId = self.currentMessageId else { return nil }
            return Self.makeAssistantContextMenu(
                messageId: messageId,
                resolveMeta: self.resolveMeta,
                onSelectMessageText: self.onSelectMessageText
            )
        }
        menuDriver = driver
        headerView.addInteraction(UIContextMenuInteraction(delegate: driver))

        refreshHeaderTypography()
        applyCopyButtonStyle()

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.refreshHeaderTypography()
            self.applyCopyButtonStyle()
            self.rebuildCodeAttributedText()
            self.setNeedsLayout()
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        copyResetTask?.cancel()
        copyResetTask = nil
        didCopy = false
        if textView.isFirstResponder {
            textView.resignFirstResponder()
        }
        textView.selectedRange = NSRange(location: 0, length: 0)
        textView.attributedText = nil
        scrollView.setContentOffset(.zero, animated: false)
        currentMessageId = nil
        currentLanguage = nil
        currentCode = ""
        currentTokens = []
        currentWrapLines = false
        currentHapticsEnabled = true
        appliedContentSizeCategory = nil
        appliedTopPadding = -1
        resolveMeta = nil
        onSelectMessageText = nil
        applyCopyButtonStyle()
    }

    func configure(_ configuration: Configuration) {
        let codeIdentityChanged = currentCode != configuration.code
        currentMessageId = configuration.messageId
        currentHapticsEnabled = configuration.hapticsEnabled
        resolveMeta = configuration.resolveMeta
        onSelectMessageText = configuration.onSelectMessageText

        if codeIdentityChanged && didCopy {
            copyResetTask?.cancel()
            copyResetTask = nil
            didCopy = false
            applyCopyButtonStyle()
        }

        let sizeCategory = traitCollection.preferredContentSizeCategory
        let paddingChanged = appliedTopPadding != configuration.topPadding
        let wrapChanged = currentWrapLines != configuration.wrapLines
        let headerChanged = currentLanguage != configuration.language || wrapChanged
        let codeChanged = codeIdentityChanged
            || currentTokens != configuration.tokens
            || appliedContentSizeCategory != sizeCategory

        appliedTopPadding = configuration.topPadding
        currentLanguage = configuration.language
        currentCode = configuration.code
        currentTokens = configuration.tokens
        currentWrapLines = configuration.wrapLines
        appliedContentSizeCategory = sizeCategory

        if headerChanged {
            let base = configuration.language ?? "code"
            languageLabel.text = configuration.wrapLines ? "\(base) · 自动换行" : base
        }
        if codeChanged {
            rebuildCodeAttributedText()
        }
        if headerChanged || codeChanged || wrapChanged || paddingChanged {
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = contentView.bounds.width
        guard width > 1 else { return }

        let topOffset = max(0, appliedTopPadding)
        let headerHeight = measureHeaderHeight(for: width)
        let bodyMetrics = measureBodyMetrics(for: width)
        let cardHeight = headerHeight + Metrics.dividerThickness + bodyMetrics.height

        cardView.frame = CGRect(x: 0, y: topOffset, width: width, height: cardHeight)
        headerView.frame = CGRect(x: 0, y: 0, width: width, height: headerHeight)

        let copySize = copyButton.sizeThatFits(CGSize(width: 120, height: headerHeight))
        let copyWidth = ceil(copySize.width)
        let copyHeight = ceil(copySize.height)
        copyButton.frame = CGRect(
            x: max(Metrics.headerHorizontalPadding, width - Metrics.headerHorizontalPadding - copyWidth),
            y: (headerHeight - copyHeight) / 2,
            width: copyWidth,
            height: copyHeight
        )

        let maxLabelWidth = max(1, copyButton.frame.minX - Metrics.headerHorizontalPadding - 8)
        let labelHeight = ceil(languageLabel.sizeThatFits(CGSize(width: maxLabelWidth, height: headerHeight)).height)
        languageLabel.frame = CGRect(
            x: Metrics.headerHorizontalPadding,
            y: (headerHeight - labelHeight) / 2,
            width: maxLabelWidth,
            height: labelHeight
        )

        dividerView.frame = CGRect(x: 0, y: headerHeight, width: width, height: Metrics.dividerThickness)
        scrollView.frame = CGRect(
            x: 0,
            y: headerHeight + Metrics.dividerThickness,
            width: width,
            height: bodyMetrics.height
        )
        scrollView.isScrollEnabled = !currentWrapLines && bodyMetrics.contentWidth > width + 0.5
        scrollView.contentSize = CGSize(width: bodyMetrics.contentWidth, height: bodyMetrics.height)
        textView.frame = CGRect(
            x: Metrics.bodyPadding,
            y: Metrics.bodyPadding,
            width: max(1, bodyMetrics.contentWidth - Metrics.bodyPadding * 2),
            height: max(1, bodyMetrics.height - Metrics.bodyPadding * 2)
        )
    }

    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        let targetWidth = layoutAttributes.size.width
        guard targetWidth > 0 else { return layoutAttributes }
        let headerHeight = measureHeaderHeight(for: targetWidth)
        let bodyMetrics = measureBodyMetrics(for: targetWidth)
        let totalHeight = max(0, appliedTopPadding) + headerHeight + Metrics.dividerThickness + bodyMetrics.height
        return makeSizedAttributes(layoutAttributes, width: targetWidth, height: totalHeight)
    }

    @objc private func handleCopyTapped() {
        UIPasteboard.general.string = currentCode
        didCopy = true
        applyCopyButtonStyle()
        if currentHapticsEnabled {
            feedbackGenerator.selectionChanged()
        }
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(1.5))
            } catch {
                return
            }
            guard let self else { return }
            self.didCopy = false
            self.applyCopyButtonStyle()
        }
    }

    private func rebuildCodeAttributedText() {
        let previousSelection = textView.selectedRange
        let hadSelection = textView.isFirstResponder && previousSelection.length > 0
        let built = ChatProseAttributedBuilder.buildCodeBlockText(
            code: currentCode,
            tokens: currentTokens,
            traitCollection: traitCollection
        )
        textView.attributedText = built
        if hadSelection, built.length > 0 {
            let safeLocation = min(previousSelection.location, built.length)
            let safeLength = min(previousSelection.length, max(0, built.length - safeLocation))
            textView.selectedRange = NSRange(location: safeLocation, length: safeLength)
        }
    }

    private func measureHeaderHeight(for width: CGFloat) -> CGFloat {
        let labelHeight = ceil(languageLabel.sizeThatFits(CGSize(width: max(1, width - 96), height: 44)).height)
        let copyHeight = ceil(copyButton.sizeThatFits(CGSize(width: 120, height: 44)).height)
        return max(Metrics.minHeaderHeight, max(labelHeight, copyHeight) + Metrics.headerVerticalPadding * 2)
    }

    private func measureBodyMetrics(for cardWidth: CGFloat) -> (contentWidth: CGFloat, height: CGFloat) {
        if currentWrapLines {
            let textWidth = max(1, cardWidth - Metrics.bodyPadding * 2)
            let fitting = textView.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude))
            let textHeight = fitting.height.isFinite ? max(16, ceil(fitting.height)) : 16
            return (cardWidth, textHeight + Metrics.bodyPadding * 2)
        }
        let fitting = textView.sizeThatFits(
            CGSize(width: Metrics.unwrappedMaxWidth, height: Metrics.unwrappedMaxWidth)
        )
        let naturalWidth = fitting.width.isFinite ? ceil(fitting.width) : 0
        let naturalHeight = fitting.height.isFinite ? max(16, ceil(fitting.height)) : 16
        let contentWidth = max(cardWidth, naturalWidth + Metrics.bodyPadding * 2 + 2)
        return (contentWidth, naturalHeight + Metrics.bodyPadding * 2)
    }

    private func refreshHeaderTypography() {
        let baseSize = UIFontDescriptor.preferredFontDescriptor(
            withTextStyle: .caption2,
            compatibleWith: traitCollection
        ).pointSize
        let rawFont = UIFont.monospacedSystemFont(ofSize: baseSize, weight: .regular)
        languageLabel.font = UIFontMetrics(forTextStyle: .caption2).scaledFont(
            for: rawFont,
            compatibleWith: traitCollection
        )
    }

    private func applyCopyButtonStyle() {
        var config = UIButton.Configuration.plain()
        config.contentInsets = .zero
        config.imagePadding = 4
        let color: UIColor = didCopy ? .systemGreen : .secondaryLabel
        config.baseForegroundColor = color
        let baseFont = UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: traitCollection)
        let descriptor = baseFont.fontDescriptor.addingAttributes([
            .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.medium],
        ])
        let font = UIFont(descriptor: descriptor, size: baseFont.pointSize)
        config.attributedTitle = AttributedString(
            didCopy ? "已复制" : "复制",
            attributes: AttributeContainer([.font: font])
        )
        let symbolConfig = UIImage.SymbolConfiguration(font: font, scale: .small)
        config.image = UIImage(systemName: didCopy ? "checkmark" : "doc.on.doc", withConfiguration: symbolConfig)
        copyButton.configuration = config
    }
}

extension ChatCodeBlockCollectionViewCell: UITextViewDelegate {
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
