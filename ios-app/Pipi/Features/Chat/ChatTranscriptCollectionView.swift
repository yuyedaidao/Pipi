import UIKit

/// 消息列表专用自测量 Cell：彻底隔离安全区透传并整点化高度，杜绝 `UIHostingConfiguration` 在安全区边缘高度震荡引发 100 层布局死循环。
@MainActor
final class ChatTranscriptCell: UICollectionViewCell {
    override var safeAreaInsets: UIEdgeInsets { .zero }

    override init(frame: CGRect) {
        super.init(frame: frame)
        insetsLayoutMarginsFromSafeArea = false
        contentView.insetsLayoutMarginsFromSafeArea = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        let targetWidth = layoutAttributes.size.width
        let attributes = super.preferredLayoutAttributesFitting(layoutAttributes)
        if targetWidth > 0 {
            attributes.size.width = targetWidth
        }
        let height = attributes.size.height
        attributes.size.height = height.isFinite ? max(1, ceil(height)) : 64
        return attributes
    }
}

/// 对话消息流专用 `UICollectionView`（自适应 680pt 居中阅读列、底部穿透 Liquid Glass 输入栏、精确管理底部安全区留白与旋转变化）。
@MainActor
final class ChatTranscriptCollectionView: UICollectionView {
    var onLayoutBoundsReady: ((CGSize) -> Void)?
    private(set) var isInsideLayoutSubviews = false

    private var lastReportedBoundsSize: CGSize = .zero

    init() {
        super.init(frame: .zero, collectionViewLayout: Self.makeCompositionalLayout())
        backgroundColor = .clear
        allowsSelection = false
        allowsMultipleSelection = false
        alwaysBounceVertical = true
        keyboardDismissMode = .interactive
        // 底部安全区（含悬浮 ComposerBar 高度与 Home 指示条/键盘边界）由 SwiftUI 外层实测差值显式注入，
        // 避免 UIViewRepresentable 漏收 .safeAreaInset(edge: .bottom) 导致底部被输入框遮挡或双重叠加。
        contentInsetAdjustmentBehavior = .never
        // 所有高度变化（流式增量、思考/工具卡片展开、切换换行）均通过 DiffableDataSource.reconfigureItems 显式驱动；
        // 禁用自动约束级 selfSizingInvalidation，避免 UIHostingConfiguration 内部子视图在 _updateVisibleCellsNow 期间反复触发布局失效导致 100 层递归崩溃。
        selfSizingInvalidation = .disabled
        accessibilityIdentifier = "pipi.chat.collectionView"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// 同步底部内容与滚动条边距，返回变化量（正值表示底部遮挡增高，负值表示降低）。
    @discardableResult
    func updateBottomContentInset(_ inset: CGFloat) -> CGFloat {
        let clamped = max(0, inset)
        let delta = clamped - contentInset.bottom
        guard abs(delta) > 0.5 else { return 0 }
        contentInset.bottom = clamped
        verticalScrollIndicatorInsets.bottom = clamped
        return delta
    }

    override func layoutSubviews() {
        isInsideLayoutSubviews = true
        super.layoutSubviews()
        isInsideLayoutSubviews = false

        let currentSize = bounds.size
        guard currentSize.width > 1, currentSize.height > 1 else { return }
        let widthChanged = abs(currentSize.width - lastReportedBoundsSize.width) > 0.5
        let heightChanged = abs(currentSize.height - lastReportedBoundsSize.height) > 0.5
        guard widthChanged || heightChanged else { return }
        lastReportedBoundsSize = currentSize
        DispatchQueue.main.async { [weak self] in
            self?.onLayoutBoundsReady?(currentSize)
        }
    }

    private static func makeCompositionalLayout() -> UICollectionViewCompositionalLayout {
        let config = UICollectionViewCompositionalLayoutConfiguration()
        config.scrollDirection = .vertical
        config.contentInsetsReference = .none

        return UICollectionViewCompositionalLayout(
            sectionProvider: { _, environment in
                let itemSize = NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(1.0),
                    heightDimension: .estimated(64)
                )
                let item = NSCollectionLayoutItem(layoutSize: itemSize)
                let groupSize = NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(1.0),
                    heightDimension: .estimated(64)
                )
                // 单列垂直列表使用 horizontal(repeatingSubitem:count:1) 严格保证每组恰含 1 个 Item，
                // 避免 vertical(subitems:) 在短 Cell 小于估算高度时跨组重排。
                let group = NSCollectionLayoutGroup.horizontal(
                    layoutSize: groupSize,
                    repeatingSubitem: item,
                    count: 1
                )
                let section = NSCollectionLayoutSection(group: group)
                section.interGroupSpacing = 0

                let safeWidth = max(0, environment.container.effectiveContentSize.width)
                let extraMargin = max(0, (safeWidth - PipiSpacing.maxReadableWidth) / 2)
                let horizontalInset = safeWidth > 2
                    ? min(extraMargin + PipiSpacing.large, (safeWidth - 1) / 2)
                    : 0
                section.contentInsets = NSDirectionalEdgeInsets(
                    top: PipiSpacing.large,
                    leading: horizontalInset,
                    bottom: PipiSpacing.medium,
                    trailing: horizontalInset
                )
                return section
            },
            configuration: config
        )
    }
}
