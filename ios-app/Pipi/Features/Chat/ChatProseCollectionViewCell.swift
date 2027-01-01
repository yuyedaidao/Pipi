import PipiMarkdown
import PipiRuntime
import UIKit

/// 纯 TextKit 2 不可编辑可自由划选正文视图（绘制引用 3pt 圆角左竖条与 0.5pt 全宽分割线）。
///
/// 严禁访问旧版 `.layoutManager` 属性，确保始终停留在原生 TextKit 2 路径。
@MainActor
final class ChatProseTextView: UITextView {
    private let decorationLayer = CAShapeLayer()
    private var lastDecorationBounds: CGRect = .zero

    init(scrollable: Bool) {
        super.init(frame: .zero, textContainer: nil)
        isEditable = false
        isSelectable = true
        isScrollEnabled = scrollable
        backgroundColor = .clear
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        dataDetectorTypes = []
        adjustsFontForContentSizeCategory = true
        insetsLayoutMarginsFromSafeArea = false
        linkTextAttributes = [
            .foregroundColor: UIColor.tintColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        decorationLayer.fillColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
        layer.insertSublayer(decorationLayer, at: 0)

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.decorationLayer.fillColor = UIColor.separator.resolvedColor(with: self.traitCollection).cgColor
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var attributedText: NSAttributedString? {
        didSet {
            lastDecorationBounds = .zero
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds != lastDecorationBounds {
            lastDecorationBounds = bounds
            updateDecorations()
        }
    }

    func updateDecorations() {
        guard let attributed = attributedText,
              attributed.length > 0,
              let textLayoutManager,
              let textContentStorage = textLayoutManager.textContentManager as? NSTextContentStorage
        else {
            decorationLayer.path = nil
            return
        }

        let inset = textContainerInset
        let contentWidth = max(0, bounds.width - inset.left - inset.right)
        var blockquoteBoundsByGroup: [Int: CGRect] = [:]
        var breakMidYs: [CGFloat] = []

        textLayoutManager.enumerateTextLayoutFragments(
            from: textLayoutManager.documentRange.location,
            options: [.ensuresLayout]
        ) { fragment in
            let range = fragment.rangeInElement
            let locationOffset = textContentStorage.offset(
                from: textContentStorage.documentRange.location,
                to: range.location
            )
            guard locationOffset >= 0, locationOffset < attributed.length else {
                return true
            }
            let frame = fragment.layoutFragmentFrame

            if let groupId = attributed.attribute(.pipiBlockquoteGroup, at: locationOffset, effectiveRange: nil) as? Int {
                let shifted = CGRect(
                    x: frame.minX + inset.left,
                    y: frame.minY + inset.top,
                    width: frame.width,
                    height: frame.height
                )
                if let existing = blockquoteBoundsByGroup[groupId] {
                    blockquoteBoundsByGroup[groupId] = existing.union(shifted)
                } else {
                    blockquoteBoundsByGroup[groupId] = shifted
                }
            }

            if attributed.attribute(.pipiThematicBreak, at: locationOffset, effectiveRange: nil) as? Bool == true {
                breakMidYs.append(frame.midY + inset.top)
            }
            return true
        }

        let path = UIBezierPath()
        for rect in blockquoteBoundsByGroup.values {
            let barHeight = max(6, rect.height - 4)
            let barRect = CGRect(x: inset.left, y: rect.minY + 2, width: 3, height: barHeight)
            path.append(UIBezierPath(roundedRect: barRect, cornerRadius: 1.5))
        }
        for midY in breakMidYs where contentWidth > 0 {
            let lineRect = CGRect(x: inset.left, y: floor(midY), width: contentWidth, height: 0.5)
            path.append(UIBezierPath(rect: lineRect))
        }

        decorationLayer.frame = CGRect(
            origin: .zero,
            size: CGSize(
                width: max(bounds.width, contentSize.width),
                height: max(bounds.height, contentSize.height)
            )
        )
        decorationLayer.fillColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
        decorationLayer.path = path.isEmpty ? nil : path.cgPath
    }
}

/// 纯 UIKit 助手连续正文 Cell（零 `UIHostingConfiguration` 包装，原生蓝点跨段划选，同步整点高度测量）。
@MainActor
final class ChatProseCollectionViewCell: UICollectionViewCell {
    enum Content: Equatable {
        case blocks([ChatMarkdownBlock])
        case fallback(String)
    }

    struct Configuration {
        let messageId: String
        let content: Content
        let topPadding: CGFloat
        let resolveMeta: (String) -> ChatTranscriptAssistantMeta?
        let onSelectMessageText: (String) -> Void
    }

    override var safeAreaInsets: UIEdgeInsets { .zero }

    private let textView = ChatProseTextView(scrollable: false)
    private var topConstraint: NSLayoutConstraint?

    private var appliedContent: Content?
    private var appliedTopPadding: CGFloat = -1
    private var appliedContentSizeCategory: UIContentSizeCategory?
    private var currentMessageId: String?
    private var resolveMeta: ((String) -> ChatTranscriptAssistantMeta?)?
    private var onSelectMessageText: ((String) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        insetsLayoutMarginsFromSafeArea = false
        contentView.insetsLayoutMarginsFromSafeArea = false

        textView.delegate = self
        textView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(textView)

        let top = textView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 0)
        topConstraint = top
        NSLayoutConstraint.activate([
            top,
            textView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            textView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])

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
        appliedContent = nil
        appliedTopPadding = -1
        appliedContentSizeCategory = nil
        currentMessageId = nil
        resolveMeta = nil
        onSelectMessageText = nil
    }

    func configure(_ configuration: Configuration) {
        currentMessageId = configuration.messageId
        resolveMeta = configuration.resolveMeta
        onSelectMessageText = configuration.onSelectMessageText

        let sizeCategory = traitCollection.preferredContentSizeCategory
        if appliedTopPadding != configuration.topPadding {
            appliedTopPadding = configuration.topPadding
            topConstraint?.constant = configuration.topPadding
        }

        if appliedContent == configuration.content,
           appliedContentSizeCategory == sizeCategory {
            return
        }

        appliedContent = configuration.content
        appliedContentSizeCategory = sizeCategory
        applyAttributedText(for: configuration.content)
    }

    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        let targetWidth = layoutAttributes.size.width
        let attributes = layoutAttributes.copy() as? UICollectionViewLayoutAttributes ?? layoutAttributes
        guard targetWidth > 0 else { return attributes }
        let fitting = textView.sizeThatFits(CGSize(width: targetWidth, height: .greatestFiniteMagnitude))
        let top = max(0, appliedTopPadding)
        let height = fitting.height.isFinite ? max(1, ceil(fitting.height + top)) : 64
        attributes.size = CGSize(width: targetWidth, height: height)
        return attributes
    }

    private func rebuildAttributedTextIfNeeded() {
        guard let content = appliedContent else { return }
        let sizeCategory = traitCollection.preferredContentSizeCategory
        guard appliedContentSizeCategory != sizeCategory else { return }
        appliedContentSizeCategory = sizeCategory
        applyAttributedText(for: content)
    }

    private func applyAttributedText(for content: Content) {
        let previousSelection = textView.selectedRange
        let hadSelection = textView.isFirstResponder && previousSelection.length > 0

        let built: NSAttributedString
        switch content {
        case let .blocks(blocks):
            built = ChatProseAttributedBuilder.buildProse(
                blocks: blocks,
                traitCollection: traitCollection
            )
        case let .fallback(rawText):
            built = ChatProseAttributedBuilder.buildFallback(
                rawText: rawText,
                traitCollection: traitCollection
            )
        }

        textView.attributedText = built
        if hadSelection, built.length > 0 {
            let safeLocation = min(previousSelection.location, built.length)
            let safeLength = min(previousSelection.length, max(0, built.length - safeLocation))
            textView.selectedRange = NSRange(location: safeLocation, length: safeLength)
        }
        textView.updateDecorations()
    }
}

extension ChatProseCollectionViewCell: UITextViewDelegate {
    func textView(
        _ textView: UITextView,
        editMenuForTextIn range: NSRange,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        guard let messageId = currentMessageId else {
            return UIMenu(children: suggestedActions)
        }

        var extraActions: [UIAction] = []
        if let meta = resolveMeta?(messageId), !meta.copyableResponseText.isEmpty {
            let copyAllText = meta.copyableResponseText
            extraActions.append(
                UIAction(title: "复制整条回复", image: UIImage(systemName: "doc.on.doc")) { _ in
                    UIPasteboard.general.string = copyAllText
                }
            )
        }

        if let onSelectMessageText {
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

    func textView(
        _ textView: UITextView,
        primaryActionFor textItem: UITextItem,
        defaultAction: UIAction
    ) -> UIAction? {
        if case let .link(url) = textItem.content {
            let scheme = url.scheme?.lowercased()
            if scheme == "http" || scheme == "https" || scheme == "mailto" {
                return defaultAction
            }
            return nil
        }
        return defaultAction
    }
}
