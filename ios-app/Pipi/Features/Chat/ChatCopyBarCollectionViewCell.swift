import UIKit

/// 已完成助手回复底部的纯 UIKit 双按钮操作条 Cell（「复制」+「选择文本」）。
@MainActor
final class ChatCopyBarCollectionViewCell: ChatTranscriptBaseCell {
    struct Configuration {
        let messageId: String
        let copyableText: String
        let hapticsEnabled: Bool
        let topPadding: CGFloat
        let onSelectMessageText: (String) -> Void
    }

    private enum Metrics {
        static let extraTopOffset: CGFloat = 2
        static let minButtonHeight: CGFloat = 24
        static let horizontalSpacing: CGFloat = PipiSpacing.large
    }

    private let copyButton = UIButton(type: .system)
    private let selectTextButton = UIButton(type: .system)

    private var currentMessageId: String?
    private var currentCopyableText: String = ""
    private var currentHapticsEnabled = true
    private var onSelectMessageText: ((String) -> Void)?
    private var copyResetTask: Task<Void, Never>?
    private var didCopy = false
    private let feedbackGenerator = UISelectionFeedbackGenerator()

    override init(frame: CGRect) {
        super.init(frame: frame)
        appliedTopPadding = -1

        copyButton.addTarget(self, action: #selector(handleCopyTapped), for: .touchUpInside)
        copyButton.accessibilityLabel = "复制整段回复"
        selectTextButton.addTarget(self, action: #selector(handleSelectTextTapped), for: .touchUpInside)
        selectTextButton.accessibilityLabel = "选择回复中的任意文本"

        contentView.addSubview(copyButton)
        contentView.addSubview(selectTextButton)
        applyCopyButtonStyle()
        applySelectButtonStyle()

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.applyCopyButtonStyle()
            self.applySelectButtonStyle()
            self.setNeedsLayout()
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        copyResetTask?.cancel()
        copyResetTask = nil
        didCopy = false
        currentMessageId = nil
        currentCopyableText = ""
        currentHapticsEnabled = true
        onSelectMessageText = nil
        appliedTopPadding = -1
        applyCopyButtonStyle()
    }

    func configure(_ configuration: Configuration) {
        let messageChanged = currentMessageId != configuration.messageId
        currentMessageId = configuration.messageId
        currentCopyableText = configuration.copyableText
        currentHapticsEnabled = configuration.hapticsEnabled
        onSelectMessageText = configuration.onSelectMessageText

        if messageChanged && didCopy {
            copyResetTask?.cancel()
            copyResetTask = nil
            didCopy = false
            applyCopyButtonStyle()
        }

        if appliedTopPadding != configuration.topPadding {
            appliedTopPadding = configuration.topPadding
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let topOffset = max(0, appliedTopPadding) + Metrics.extraTopOffset
        let copySize = measuredSize(for: copyButton)
        let selectSize = measuredSize(for: selectTextButton)
        let rowHeight = max(Metrics.minButtonHeight, max(copySize.height, selectSize.height))

        copyButton.frame = CGRect(
            x: 0,
            y: topOffset + (rowHeight - copySize.height) / 2,
            width: copySize.width,
            height: copySize.height
        )
        selectTextButton.frame = CGRect(
            x: copyButton.frame.maxX + Metrics.horizontalSpacing,
            y: topOffset + (rowHeight - selectSize.height) / 2,
            width: selectSize.width,
            height: selectSize.height
        )
    }

    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        let targetWidth = layoutAttributes.size.width
        guard targetWidth > 0 else { return layoutAttributes }
        let copyHeight = measuredSize(for: copyButton).height
        let selectHeight = measuredSize(for: selectTextButton).height
        let rowHeight = max(Metrics.minButtonHeight, max(copyHeight, selectHeight))
        let totalHeight = max(0, appliedTopPadding) + Metrics.extraTopOffset + rowHeight
        return makeSizedAttributes(layoutAttributes, width: targetWidth, height: totalHeight)
    }

    @objc private func handleCopyTapped() {
        guard !currentCopyableText.isEmpty else { return }
        UIPasteboard.general.string = currentCopyableText
        didCopy = true
        copyButton.accessibilityLabel = "已复制回复"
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
            self.copyButton.accessibilityLabel = "复制整段回复"
            self.applyCopyButtonStyle()
        }
    }

    @objc private func handleSelectTextTapped() {
        guard let messageId = currentMessageId else { return }
        onSelectMessageText?(messageId)
    }

    private func applyCopyButtonStyle() {
        let color: UIColor = didCopy ? .systemGreen : .secondaryLabel
        let title = didCopy ? "已复制" : "复制"
        let symbol = didCopy ? "checkmark" : "doc.on.doc"
        copyButton.configuration = makeActionConfiguration(title: title, symbolName: symbol, tintColor: color)
    }

    private func applySelectButtonStyle() {
        selectTextButton.configuration = makeActionConfiguration(
            title: "选择文本",
            symbolName: "text.cursor",
            tintColor: .secondaryLabel
        )
    }

    private func makeActionConfiguration(
        title: String,
        symbolName: String,
        tintColor: UIColor
    ) -> UIButton.Configuration {
        var config = UIButton.Configuration.plain()
        config.contentInsets = .zero
        config.imagePadding = 4
        config.baseForegroundColor = tintColor
        let font = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traitCollection)
        config.attributedTitle = AttributedString(title, attributes: AttributeContainer([.font: font]))
        let symbolConfig = UIImage.SymbolConfiguration(font: font, scale: .small)
        config.image = UIImage(systemName: symbolName, withConfiguration: symbolConfig)
        return config
    }

    private func measuredSize(for button: UIButton) -> CGSize {
        let size = button.sizeThatFits(CGSize(width: 240, height: 64))
        return CGSize(width: ceil(size.width), height: ceil(size.height))
    }
}
