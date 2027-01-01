import PipiRuntime
import UIKit

/// 纯 UIKit 右对齐用户消息气泡 Cell（零 `UIHostingConfiguration` 包装，原生 `UITextView` 支持局部自由划选）。
@MainActor
final class ChatUserBubbleCollectionViewCell: UICollectionViewCell {
    struct Configuration {
        let messageId: String
        let text: String
        let delivery: ChatDeliveryMode
        let timestampMs: Int64
        let topPadding: CGFloat
        let onSelectMessageText: (String) -> Void
    }

    private enum Metrics {
        static let maxBubbleWidth: CGFloat = 320
        static let horizontalPadding: CGFloat = PipiSpacing.large
        static let verticalPadding: CGFloat = PipiSpacing.medium
        static let largeCornerRadius: CGFloat = 20
        static let tailCornerRadius: CGFloat = 6
    }

    override var safeAreaInsets: UIEdgeInsets { .zero }

    private let bubbleContainer = UIView()
    private let bubbleBackgroundLayer = CAShapeLayer()
    private let textView = UITextView()

    private var appliedText: String?
    private var appliedTopPadding: CGFloat = -1
    private var appliedContentSizeCategory: UIContentSizeCategory?
    private var currentMessageId: String?
    private var currentDelivery: ChatDeliveryMode = .prompt
    private var currentTimestampMs: Int64 = 0
    private var onSelectMessageText: ((String) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        insetsLayoutMarginsFromSafeArea = false
        contentView.insetsLayoutMarginsFromSafeArea = false

        bubbleContainer.backgroundColor = .clear
        bubbleContainer.insetsLayoutMarginsFromSafeArea = false
        bubbleBackgroundLayer.fillColor = UIColor.secondarySystemBackground
            .resolvedColor(with: traitCollection)
            .cgColor
        bubbleContainer.layer.insertSublayer(bubbleBackgroundLayer, at: 0)
        contentView.addSubview(bubbleContainer)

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
        bubbleContainer.addSubview(textView)

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.bubbleBackgroundLayer.fillColor = UIColor.secondarySystemBackground
                .resolvedColor(with: self.traitCollection)
                .cgColor
        }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.rebuildAttributedTextIfNeeded()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        if textView.isFirstResponder {
            textView.resignFirstResponder()
        }
        textView.selectedRange = NSRange(location: 0, length: 0)
        appliedText = nil
        appliedTopPadding = -1
        appliedContentSizeCategory = nil
        currentMessageId = nil
        currentDelivery = .prompt
        currentTimestampMs = 0
        onSelectMessageText = nil
    }

    func configure(_ configuration: Configuration) {
        currentMessageId = configuration.messageId
        currentDelivery = configuration.delivery
        currentTimestampMs = configuration.timestampMs
        onSelectMessageText = configuration.onSelectMessageText

        let sizeCategory = traitCollection.preferredContentSizeCategory
        let paddingChanged = appliedTopPadding != configuration.topPadding
        appliedTopPadding = configuration.topPadding

        if appliedText != configuration.text || appliedContentSizeCategory != sizeCategory {
            appliedText = configuration.text
            appliedContentSizeCategory = sizeCategory
            textView.attributedText = ChatProseAttributedBuilder.buildUserBubbleText(
                configuration.text,
                traitCollection: traitCollection
            )
            setNeedsLayout()
        } else if paddingChanged {
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let totalWidth = contentView.bounds.width
        guard totalWidth > 1 else { return }

        let top = max(0, appliedTopPadding)
        let bubbleSize = measureBubbleSize(availableWidth: totalWidth)
        let bubbleFrame = CGRect(
            x: max(0, totalWidth - bubbleSize.width),
            y: top,
            width: bubbleSize.width,
            height: bubbleSize.height
        )
        bubbleContainer.frame = bubbleFrame
        textView.frame = CGRect(
            x: Metrics.horizontalPadding,
            y: Metrics.verticalPadding,
            width: max(1, bubbleFrame.width - Metrics.horizontalPadding * 2),
            height: max(1, bubbleFrame.height - Metrics.verticalPadding * 2)
        )
        bubbleBackgroundLayer.frame = bubbleContainer.bounds
        bubbleBackgroundLayer.path = makeBubblePath(in: bubbleContainer.bounds).cgPath
        bubbleBackgroundLayer.fillColor = UIColor.secondarySystemBackground
            .resolvedColor(with: traitCollection)
            .cgColor
    }

    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        let targetWidth = layoutAttributes.size.width
        let attributes = layoutAttributes.copy() as? UICollectionViewLayoutAttributes ?? layoutAttributes
        guard targetWidth > 0 else { return attributes }
        let top = max(0, appliedTopPadding)
        let bubbleSize = measureBubbleSize(availableWidth: targetWidth)
        let totalHeight = max(1, ceil(bubbleSize.height + top))
        attributes.size = CGSize(width: targetWidth, height: totalHeight)
        return attributes
    }

    private func rebuildAttributedTextIfNeeded() {
        guard let text = appliedText else { return }
        let sizeCategory = traitCollection.preferredContentSizeCategory
        guard appliedContentSizeCategory != sizeCategory else { return }
        appliedContentSizeCategory = sizeCategory
        textView.attributedText = ChatProseAttributedBuilder.buildUserBubbleText(
            text,
            traitCollection: traitCollection
        )
        setNeedsLayout()
    }

    private func measureBubbleSize(availableWidth: CGFloat) -> CGSize {
        let maxBubbleWidth = min(availableWidth, Metrics.maxBubbleWidth)
        let horizontalInset = Metrics.horizontalPadding * 2
        let verticalInset = Metrics.verticalPadding * 2
        let maxTextWidth = max(1, maxBubbleWidth - horizontalInset)
        let fitting = textView.sizeThatFits(CGSize(width: maxTextWidth, height: .greatestFiniteMagnitude))
        let textWidth = fitting.width.isFinite ? min(maxTextWidth, ceil(fitting.width) + 1) : maxTextWidth
        let textHeight = fitting.height.isFinite ? max(1, ceil(fitting.height)) : 20
        let bubbleWidth = min(maxBubbleWidth, max(horizontalInset + 16, textWidth + horizontalInset))
        let bubbleHeight = textHeight + verticalInset
        return CGSize(width: bubbleWidth, height: bubbleHeight)
    }

    /// 绘制与原 SwiftUI `UnevenRoundedRectangle(20, 20, 6, 20)` 对齐的右下小角气泡路径。
    private func makeBubblePath(in rect: CGRect) -> UIBezierPath {
        let width = rect.width
        let height = rect.height
        let maxR = min(width, height) / 2
        let topLeft = min(Metrics.largeCornerRadius, maxR)
        let topRight = min(Metrics.largeCornerRadius, maxR)
        let bottomLeft = min(Metrics.largeCornerRadius, maxR)
        let bottomRight = min(Metrics.tailCornerRadius, maxR)

        let path = UIBezierPath()
        path.move(to: CGPoint(x: topLeft, y: 0))
        path.addLine(to: CGPoint(x: width - topRight, y: 0))
        path.addArc(
            withCenter: CGPoint(x: width - topRight, y: topRight),
            radius: topRight,
            startAngle: -.pi / 2,
            endAngle: 0,
            clockwise: true
        )
        path.addLine(to: CGPoint(x: width, y: height - bottomRight))
        path.addArc(
            withCenter: CGPoint(x: width - bottomRight, y: height - bottomRight),
            radius: bottomRight,
            startAngle: 0,
            endAngle: .pi / 2,
            clockwise: true
        )
        path.addLine(to: CGPoint(x: bottomLeft, y: height))
        path.addArc(
            withCenter: CGPoint(x: bottomLeft, y: height - bottomLeft),
            radius: bottomLeft,
            startAngle: .pi / 2,
            endAngle: .pi,
            clockwise: true
        )
        path.addLine(to: CGPoint(x: 0, y: topLeft))
        path.addArc(
            withCenter: CGPoint(x: topLeft, y: topLeft),
            radius: topLeft,
            startAngle: .pi,
            endAngle: -.pi / 2,
            clockwise: true
        )
        path.close()
        return path
    }
}

extension ChatUserBubbleCollectionViewCell: UITextViewDelegate {
    func textView(
        _ textView: UITextView,
        editMenuForTextIn range: NSRange,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        var extraActions: [UIAction] = []

        if currentTimestampMs > 0 {
            let timeText = HomeFormatters.shortTime(timestampMs: currentTimestampMs)
            let subtitle: String
            if let badge = currentDelivery.badgeLabel {
                subtitle = "\(timeText) · \(badge)"
            } else {
                subtitle = timeText
            }
            let infoAction = UIAction(title: subtitle, attributes: .disabled) { _ in }
            extraActions.append(infoAction)
        }

        if let fullText = appliedText, !fullText.isEmpty {
            extraActions.append(
                UIAction(title: "复制整条", image: UIImage(systemName: "doc.on.doc")) { _ in
                    UIPasteboard.general.string = fullText
                }
            )
        }

        if let messageId = currentMessageId, let onSelectMessageText {
            extraActions.append(
                UIAction(title: "选择全文", image: UIImage(systemName: "text.cursor")) { _ in
                    onSelectMessageText(messageId)
                }
            )
        }

        guard !extraActions.isEmpty else {
            return UIMenu(children: suggestedActions)
        }
        let extraMenu = UIMenu(options: .displayInline, children: extraActions)
        return UIMenu(children: suggestedActions + [extraMenu])
    }
}
