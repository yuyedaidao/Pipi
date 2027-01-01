import PipiRuntime
import UIKit

/// 消息列表 8 类纯 UIKit Cell 的统一基类。
///
/// 职责边界：
/// - 彻底阻断 `safeAreaInsets` 透传，避免布局抖动与递归；
/// - 统一提供宽度锁定 + `ceil` 整点取整的 `preferredLayoutAttributesFitting` 辅助方法；
/// - 统一封装助手消息原生上下文菜单与 `UITextView` 编辑菜单扩展动作。
@MainActor
class ChatTranscriptBaseCell: UICollectionViewCell {
    override var safeAreaInsets: UIEdgeInsets { .zero }

    var appliedTopPadding: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        insetsLayoutMarginsFromSafeArea = false
        contentView.insetsLayoutMarginsFromSafeArea = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func makeSizedAttributes(
        _ layoutAttributes: UICollectionViewLayoutAttributes,
        width: CGFloat,
        height: CGFloat
    ) -> UICollectionViewLayoutAttributes {
        let attributes = layoutAttributes.copy() as? UICollectionViewLayoutAttributes ?? layoutAttributes
        let safeHeight = height.isFinite ? max(1, ceil(height)) : 64
        attributes.size = CGSize(width: max(0, width), height: safeHeight)
        return attributes
    }

    static func makeAssistantContextMenu(
        messageId: String,
        resolveMeta: ((String) -> ChatTranscriptAssistantMeta?)?,
        extraActions: [UIAction] = [],
        onSelectMessageText: ((String) -> Void)?
    ) -> UIMenu? {
        var actions: [UIAction] = []

        if let meta = resolveMeta?(messageId) {
            if meta.timestampMs > 0 {
                let timeText = HomeFormatters.shortTime(timestampMs: meta.timestampMs)
                actions.append(UIAction(title: timeText, attributes: .disabled) { _ in })
            }
            actions.append(contentsOf: extraActions)
            if !meta.copyableResponseText.isEmpty {
                let copyAllText = meta.copyableResponseText
                actions.append(
                    UIAction(title: "复制回复", image: UIImage(systemName: "doc.on.doc")) { _ in
                        UIPasteboard.general.string = copyAllText
                    }
                )
            }
        } else {
            actions.append(contentsOf: extraActions)
        }

        if let onSelectMessageText {
            actions.append(
                UIAction(title: "选择全文", image: UIImage(systemName: "text.cursor")) { _ in
                    onSelectMessageText(messageId)
                }
            )
        }

        guard !actions.isEmpty else { return nil }
        return UIMenu(children: actions)
    }

    static func makeAssistantEditMenu(
        suggestedActions: [UIMenuElement],
        messageId: String?,
        resolveMeta: ((String) -> ChatTranscriptAssistantMeta?)?,
        onSelectMessageText: ((String) -> Void)?
    ) -> UIMenu {
        guard let messageId else {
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
}

/// 连续圆角卡片表面（自动随浅/深色切换动态刷新 `layer.borderColor`）。
@MainActor
final class ChatCardSurfaceView: UIView {
    private var currentFillColor: UIColor = .secondarySystemBackground
    private var currentStrokeColor: UIColor? = .separator
    private var currentStrokeWidth: CGFloat = 0.5

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = PipiRadius.codeBlock
        layer.cornerCurve = .continuous
        clipsToBounds = true
        insetsLayoutMarginsFromSafeArea = false
        applyAppearance()

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.applyAppearance()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func updateStyle(fillColor: UIColor, strokeColor: UIColor?, strokeWidth: CGFloat) {
        currentFillColor = fillColor
        currentStrokeColor = strokeColor
        currentStrokeWidth = strokeWidth
        applyAppearance()
    }

    private func applyAppearance() {
        backgroundColor = currentFillColor
        if let currentStrokeColor, currentStrokeWidth > 0 {
            layer.borderWidth = currentStrokeWidth
            layer.borderColor = currentStrokeColor.resolvedColor(with: traitCollection).cgColor
        } else {
            layer.borderWidth = 0
            layer.borderColor = nil
        }
    }
}

/// 供非可编辑卡片区域复用的 `UIContextMenuInteraction` 适配器。
@MainActor
final class ChatAssistantContextMenuDriver: NSObject, UIContextMenuInteractionDelegate {
    private let menuProvider: () -> UIMenu?

    init(menuProvider: @escaping () -> UIMenu?) {
        self.menuProvider = menuProvider
        super.init()
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction,
        configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard menuProvider() != nil else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            self?.menuProvider()
        }
    }
}
