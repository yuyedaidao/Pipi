import PipiRuntime
import UIKit

/// 纯 UIKit 辅助信息条 Cell（历史加载头、同步提示条、空态占位、可划选错误条、底部流式状态脚）。
@MainActor
final class ChatChromeCollectionViewCell: ChatTranscriptBaseCell {
    enum Mode: Equatable {
        case historyHeader(hasMore: Bool, isLoading: Bool, error: String?)
        case notice(text: String, icon: String, tone: ChatTranscriptNoticeTone)
        case emptyPlaceholder(isInitialSyncing: Bool)
        case systemError(text: String)
        case streamingFooter(statusText: String)
        case hidden
    }

    let cardView = ChatCardSurfaceView()
    let spinner = UIActivityIndicatorView(style: .medium)
    let iconImageView = UIImageView()
    let primaryLabel = UILabel()
    let secondaryLabel = UILabel()
    let actionButton = UIButton(type: .system)
    let errorTextView = UITextView()

    var currentMode: Mode = .hidden
    private var onLoadOlder: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        appliedTopPadding = -1
        setupSubviews()

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.reapplyCurrentModeStyling()
            self.setNeedsLayout()
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        if errorTextView.isFirstResponder {
            errorTextView.resignFirstResponder()
        }
        errorTextView.selectedRange = NSRange(location: 0, length: 0)
        spinner.stopAnimating()
        currentMode = .hidden
        onLoadOlder = nil
        appliedTopPadding = -1
    }

    func configure(mode: Mode, topPadding: CGFloat, onLoadOlder: @escaping () -> Void) {
        self.onLoadOlder = onLoadOlder
        let modeChanged = currentMode != mode
        let paddingChanged = appliedTopPadding != topPadding
        currentMode = mode
        appliedTopPadding = topPadding
        if modeChanged {
            reapplyCurrentModeStyling()
        }
        if modeChanged || paddingChanged {
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = contentView.bounds.width
        guard width > 1 else { return }
        let topOffset = max(0, appliedTopPadding)

        switch currentMode {
        case let .historyHeader(hasMore, isLoading, error):
            layoutHistoryHeader(width: width, topOffset: topOffset, hasMore: hasMore, isLoading: isLoading, error: error)
        case .notice:
            layoutNotice(width: width, topOffset: topOffset)
        case let .emptyPlaceholder(isInitialSyncing):
            layoutEmptyPlaceholder(width: width, topOffset: topOffset, isInitialSyncing: isInitialSyncing)
        case .systemError:
            layoutSystemError(width: width, topOffset: topOffset)
        case .streamingFooter:
            layoutStreamingFooter(width: width, topOffset: topOffset)
        case .hidden:
            break
        }
    }

    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        let targetWidth = layoutAttributes.size.width
        guard targetWidth > 0 else { return layoutAttributes }
        let contentHeight = measureContentHeight(for: targetWidth)
        return makeSizedAttributes(layoutAttributes, width: targetWidth, height: max(0, appliedTopPadding) + contentHeight)
    }

    @objc private func handleActionTapped() {
        onLoadOlder?()
    }

    private func setupSubviews() {
        contentView.addSubview(cardView)

        spinner.hidesWhenStopped = true
        spinner.color = .secondaryLabel
        contentView.addSubview(spinner)

        iconImageView.contentMode = .scaleAspectFit
        contentView.addSubview(iconImageView)

        primaryLabel.numberOfLines = 0
        contentView.addSubview(primaryLabel)

        secondaryLabel.numberOfLines = 0
        secondaryLabel.textAlignment = .center
        contentView.addSubview(secondaryLabel)

        actionButton.addTarget(self, action: #selector(handleActionTapped), for: .touchUpInside)
        contentView.addSubview(actionButton)

        errorTextView.isEditable = false
        errorTextView.isSelectable = true
        errorTextView.isScrollEnabled = false
        errorTextView.backgroundColor = .clear
        errorTextView.textContainerInset = .zero
        errorTextView.textContainer.lineFragmentPadding = 0
        errorTextView.dataDetectorTypes = []
        errorTextView.adjustsFontForContentSizeCategory = true
        errorTextView.insetsLayoutMarginsFromSafeArea = false
        contentView.addSubview(errorTextView)
    }

    private func hideAllSubviews() {
        cardView.isHidden = true
        spinner.stopAnimating()
        spinner.transform = .identity
        iconImageView.isHidden = true
        primaryLabel.isHidden = true
        primaryLabel.textAlignment = .left
        primaryLabel.numberOfLines = 0
        secondaryLabel.isHidden = true
        actionButton.isHidden = true
        errorTextView.isHidden = true
    }

    private func reapplyCurrentModeStyling() {
        hideAllSubviews()
        let captionFont = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traitCollection)
        let bodyFont = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traitCollection)

        switch currentMode {
        case let .historyHeader(hasMore, isLoading, error):
            applyHistoryHeaderStyle(hasMore: hasMore, isLoading: isLoading, error: error, captionFont: captionFont)
        case let .notice(text, icon, tone):
            cardView.isHidden = false
            cardView.updateStyle(fillColor: .secondarySystemBackground, strokeColor: nil, strokeWidth: 0)
            iconImageView.isHidden = false
            iconImageView.tintColor = tone == .pending ? .systemOrange : .tintColor
            iconImageView.image = UIImage(
                systemName: icon,
                withConfiguration: UIImage.SymbolConfiguration(font: mediumFont(captionFont), scale: .small)
            )
            primaryLabel.isHidden = false
            primaryLabel.font = captionFont
            primaryLabel.textColor = .secondaryLabel
            primaryLabel.text = text
        case let .emptyPlaceholder(isInitialSyncing):
            applyEmptyPlaceholderStyle(isInitialSyncing: isInitialSyncing, captionFont: captionFont, bodyFont: bodyFont)
        case let .systemError(text):
            cardView.isHidden = false
            cardView.updateStyle(
                fillColor: UIColor.systemRed.withAlphaComponent(0.11),
                strokeColor: UIColor.systemRed.withAlphaComponent(0.28),
                strokeWidth: 0.5
            )
            iconImageView.isHidden = false
            iconImageView.tintColor = .systemRed
            iconImageView.image = UIImage(
                systemName: "exclamationmark.triangle.fill",
                withConfiguration: UIImage.SymbolConfiguration(font: bodyFont, scale: .medium)
            )
            errorTextView.isHidden = false
            errorTextView.attributedText = NSAttributedString(
                string: text,
                attributes: [.font: bodyFont, .foregroundColor: UIColor.systemRed]
            )
        case let .streamingFooter(statusText):
            spinner.transform = CGAffineTransform(scaleX: 0.78, y: 0.78)
            spinner.startAnimating()
            primaryLabel.isHidden = false
            primaryLabel.font = captionFont
            primaryLabel.textColor = .secondaryLabel
            primaryLabel.text = statusText
        case .hidden:
            break
        }
    }

    private func applyHistoryHeaderStyle(hasMore: Bool, isLoading: Bool, error: String?, captionFont: UIFont) {
        if isLoading {
            spinner.transform = CGAffineTransform(scaleX: 0.78, y: 0.78)
            spinner.startAnimating()
            primaryLabel.isHidden = false
            primaryLabel.font = captionFont
            primaryLabel.textColor = .secondaryLabel
            primaryLabel.text = "正在加载更早消息…"
        } else if let error {
            cardView.isHidden = false
            cardView.updateStyle(fillColor: .secondarySystemBackground, strokeColor: nil, strokeWidth: 0)
            iconImageView.isHidden = false
            iconImageView.tintColor = .systemRed
            iconImageView.image = UIImage(
                systemName: "exclamationmark.triangle.fill",
                withConfiguration: UIImage.SymbolConfiguration(font: captionFont, scale: .small)
            )
            primaryLabel.isHidden = false
            primaryLabel.font = captionFont
            primaryLabel.textColor = .systemRed
            primaryLabel.numberOfLines = 2
            primaryLabel.text = error
            var config = UIButton.Configuration.tinted()
            config.buttonSize = .mini
            config.cornerStyle = .medium
            config.attributedTitle = AttributedString(
                "重试",
                attributes: AttributeContainer([.font: mediumFont(captionFont)])
            )
            actionButton.configuration = config
            actionButton.isHidden = false
        } else if hasMore {
            var config = UIButton.Configuration.filled()
            config.baseBackgroundColor = .secondarySystemBackground
            config.baseForegroundColor = .secondaryLabel
            config.cornerStyle = .capsule
            config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)
            config.imagePadding = 5
            let font = mediumFont(captionFont)
            config.attributedTitle = AttributedString(
                "加载更早消息",
                attributes: AttributeContainer([.font: font])
            )
            config.image = UIImage(
                systemName: "arrow.up.circle",
                withConfiguration: UIImage.SymbolConfiguration(font: font, scale: .small)
            )
            actionButton.configuration = config
            actionButton.isHidden = false
        }
    }

    private func applyEmptyPlaceholderStyle(isInitialSyncing: Bool, captionFont: UIFont, bodyFont: UIFont) {
        if isInitialSyncing {
            spinner.startAnimating()
            primaryLabel.isHidden = false
            primaryLabel.font = captionFont
            primaryLabel.textColor = .secondaryLabel
            primaryLabel.textAlignment = .center
            primaryLabel.text = "正在同步会话…"
        } else {
            iconImageView.isHidden = false
            iconImageView.tintColor = .secondaryLabel.withAlphaComponent(0.6)
            iconImageView.image = UIImage(
                systemName: "bubble.left.and.text.bubble.right",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 36, weight: .regular)
            )
            primaryLabel.isHidden = false
            primaryLabel.font = UIFont.preferredFont(forTextStyle: .headline, compatibleWith: traitCollection)
            primaryLabel.textColor = .label
            primaryLabel.textAlignment = .center
            primaryLabel.text = "会话已就绪"
            secondaryLabel.isHidden = false
            secondaryLabel.font = bodyFont
            secondaryLabel.textColor = .secondaryLabel
            secondaryLabel.text = "在下方输入指令开始对话"
        }
    }

    private func mediumFont(_ font: UIFont) -> UIFont {
        let descriptor = font.fontDescriptor.addingAttributes([
            .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.medium],
        ])
        return UIFont(descriptor: descriptor, size: font.pointSize)
    }
}
