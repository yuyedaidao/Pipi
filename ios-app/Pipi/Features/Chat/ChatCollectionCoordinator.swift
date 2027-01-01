import Foundation
import PipiProtocol
import PipiRuntime
import PipiStorage
import UIKit

enum ChatTranscriptSection: Int, Sendable {
    case main
}

/// 传入 `ChatCollectionCoordinator` 的值相等输入快照（输入栏打字等无关状态变更 O(1) 短路跳过）。
struct ChatCollectionInput: Equatable {
    let sessionKey: SessionKey
    let streamState: SessionStreamState
    let sessionState: SessionState
    let renderConfig: ChatTranscriptRenderConfig
    let expansionState: ChatTranscriptExpansionState
    let scrollToBottomSignal: Int
    let reduceMotion: Bool
}

/// 由 `MessageListView` 注入的外部行为闭包集合。
@MainActor
struct ChatCollectionActions {
    let onNearBottomChange: (Bool) -> Void
    let onLoadOlder: () -> Void
    let onToggleThinking: (String) -> Void
    let onToggleToolEntry: (String, String?, Bool) -> Void
    let onToggleToolStep: (String) -> Void
    let onShowFullToolOutput: (String) -> Void
    let onSelectMessageText: (String) -> Void
}

/// `UICollectionView` 消息流协调器：管理 `DiffableDataSource<Section, String>`、流式 `O(1)` 局部重配与五分支确定性更新流水线。
@MainActor
final class ChatCollectionCoordinator: NSObject {
    weak var collectionView: ChatTranscriptCollectionView?
    private var dataSource: UICollectionViewDiffableDataSource<ChatTranscriptSection, String>?
    private var cellPools: ChatCollectionCellPools?

    var actions: ChatCollectionActions

    var lastAppliedInput: ChatCollectionInput?
    var orderedIds: [String] = []
    var itemsById: [String: ChatTranscriptItem] = [:]
    var assistantMetaByMessageId: [String: ChatTranscriptAssistantMeta] = [:]

    private var currentSessionKey: SessionKey?
    private var lastPrependGeneration: UInt64 = 0
    private var lastScrollToBottomSignal = 0
    var hasPositionedInitialMessages = false
    var pendingInitialPositioningAfterLayout = false
    private var pendingAnimatedToggleItemId: String?

    var isPinnedToBottom = true
    var lastReportedNearBottom = true
    var isNearTop = false
    var isInsideUpdateUIView = false
    var isSuppressingScrollSideEffects = false
    var isProgrammaticScrollingToBottom = false
    var autoBackfillTask: Task<Void, Never>?
    var autoBackfillAttempts = 0
    var lastAutoBackfillEarliestSeq: UInt64?
    var isAutoBackfillInFlight = false

    init(actions: ChatCollectionActions) {
        self.actions = actions
        super.init()
    }

    func teardown() {
        autoBackfillTask?.cancel()
        autoBackfillTask = nil
        collectionView?.onLayoutBoundsReady = nil
        collectionView?.delegate = nil
    }

    func attach(to collectionView: ChatTranscriptCollectionView) {
        self.collectionView = collectionView
        collectionView.delegate = self

        let callbacks = ChatCollectionCellCallbacks(
            lookupItem: { [weak self] itemId in self?.itemsById[itemId] },
            lookupAssistantMeta: { [weak self] messageId in self?.assistantMetaByMessageId[messageId] },
            onLoadOlder: { [weak self] in self?.requestLoadOlderIfEligible() },
            onToggleThinking: { [weak self] itemId, entryId in
                self?.pendingAnimatedToggleItemId = itemId
                self?.actions.onToggleThinking(entryId)
            },
            onToggleToolEntry: { [weak self] itemId, entryId, singleToolId in
                guard let self else { return }
                let defaultExpanded = self.lastAppliedInput?.renderConfig.toolCardDefaultState == .expanded
                self.pendingAnimatedToggleItemId = itemId
                self.actions.onToggleToolEntry(entryId, singleToolId, defaultExpanded)
            },
            onToggleToolStep: { [weak self] itemId, toolId in
                self?.pendingAnimatedToggleItemId = itemId
                self?.actions.onToggleToolStep(toolId)
            },
            onShowFullToolOutput: { [weak self] itemId, toolId in
                self?.pendingAnimatedToggleItemId = itemId
                self?.actions.onShowFullToolOutput(toolId)
            },
            onSelectMessageText: { [weak self] messageId in
                self?.actions.onSelectMessageText(messageId)
            }
        )
        let pools = ChatCollectionCellPools(callbacks: callbacks)
        cellPools = pools

        dataSource = UICollectionViewDiffableDataSource<ChatTranscriptSection, String>(
            collectionView: collectionView
        ) { [weak self] collectionView, indexPath, itemId in
            pools.dequeueCell(
                in: collectionView,
                indexPath: indexPath,
                itemId: itemId,
                item: self?.itemsById[itemId]
            )
        }

        collectionView.onLayoutBoundsReady = { [weak self] _ in
            self?.handleLayoutBoundsReady()
        }
    }

    func applyBottomInset(_ inset: CGFloat, to collectionView: ChatTranscriptCollectionView) {
        isInsideUpdateUIView = true
        defer { isInsideUpdateUIView = false }
        let delta = collectionView.updateBottomContentInset(inset)
        guard abs(delta) > 0.5 else { return }
        handleSafeAreaBottomChanged(deltaBottom: delta)
    }

    func apply(input: ChatCollectionInput) {
        guard let collectionView, let dataSource else { return }
        guard input != lastAppliedInput else { return }

        isInsideUpdateUIView = true
        defer { isInsideUpdateUIView = false }

        let previousInput = lastAppliedInput
        let isSessionSwitch = currentSessionKey != input.sessionKey
        let isPrepend = !isSessionSwitch && input.streamState.prependGeneration != lastPrependGeneration
        let scrollSignalIncremented = !isSessionSwitch && input.scrollToBottomSignal != lastScrollToBottomSignal

        lastAppliedInput = input
        lastScrollToBottomSignal = input.scrollToBottomSignal

        if isSessionSwitch {
            applySessionSwitch(input: input, collectionView: collectionView, dataSource: dataSource)
            return
        }

        let previousIds = orderedIds
        let previousItemsById = itemsById
        let plan = ChatTranscriptProjector.planUpdate(
            previousIds: previousIds,
            previousItemsById: previousItemsById,
            context: ChatTranscriptProjectionContext(
                stream: input.streamState,
                sessionState: input.sessionState,
                config: input.renderConfig,
                expansion: input.expansionState
            )
        )

        if isPrepend {
            lastPrependGeneration = input.streamState.prependGeneration
            applyPrependedPage(
                plan: plan,
                previousIds: previousIds,
                previousItemsById: previousItemsById,
                collectionView: collectionView,
                dataSource: dataSource
            )
            return
        }

        let hadMessages = !(previousInput?.streamState.messages.isEmpty ?? true)
        let hasMessagesNow = !input.streamState.messages.isEmpty
        if !hadMessages && hasMessagesNow && !hasPositionedInitialMessages {
            applyInitialMessages(plan: plan, collectionView: collectionView, dataSource: dataSource)
            return
        }

        applyIncrementalUpdate(
            plan: plan,
            reduceMotion: input.reduceMotion,
            scrollSignalIncremented: scrollSignalIncremented,
            collectionView: collectionView,
            dataSource: dataSource
        )
    }

    private func applySessionSwitch(
        input: ChatCollectionInput,
        collectionView: ChatTranscriptCollectionView,
        dataSource: UICollectionViewDiffableDataSource<ChatTranscriptSection, String>
    ) {
        currentSessionKey = input.sessionKey
        lastPrependGeneration = input.streamState.prependGeneration
        lastScrollToBottomSignal = input.scrollToBottomSignal
        hasPositionedInitialMessages = false
        pendingInitialPositioningAfterLayout = false
        pendingAnimatedToggleItemId = nil
        isPinnedToBottom = true
        isNearTop = false
        isProgrammaticScrollingToBottom = false
        autoBackfillTask?.cancel()
        autoBackfillTask = nil
        autoBackfillAttempts = 0
        lastAutoBackfillEarliestSeq = nil
        isAutoBackfillInFlight = false

        let plan = ChatTranscriptProjector.planUpdate(
            previousIds: [],
            previousItemsById: [:],
            context: ChatTranscriptProjectionContext(
                stream: input.streamState,
                sessionState: input.sessionState,
                config: input.renderConfig,
                expansion: input.expansionState
            )
        )
        storePlan(plan)

        let snapshot = makeSnapshot(ids: plan.orderedIds, reconfiguredIds: [], dataSource: dataSource)
        performWithoutScrollSideEffects {
            UIView.performWithoutAnimation {
                dataSource.applySnapshotUsingReloadData(snapshot)
            }
        }

        if !input.streamState.messages.isEmpty {
            positionInitialMessagesIfPossible(collectionView: collectionView)
        } else {
            publishNearBottomIfNeeded(true)
        }
    }

    private func applyInitialMessages(
        plan: ChatTranscriptUpdatePlan,
        collectionView: ChatTranscriptCollectionView,
        dataSource: UICollectionViewDiffableDataSource<ChatTranscriptSection, String>
    ) {
        storePlan(plan)
        let snapshot = makeSnapshot(ids: plan.orderedIds, reconfiguredIds: [], dataSource: dataSource)
        performWithoutScrollSideEffects {
            UIView.performWithoutAnimation {
                dataSource.applySnapshotUsingReloadData(snapshot)
            }
        }
        positionInitialMessagesIfPossible(collectionView: collectionView)
    }

    private func applyPrependedPage(
        plan: ChatTranscriptUpdatePlan,
        previousIds: [String],
        previousItemsById: [String: ChatTranscriptItem],
        collectionView: ChatTranscriptCollectionView,
        dataSource: UICollectionViewDiffableDataSource<ChatTranscriptSection, String>
    ) {
        let visibleCandidates = collectVisibleAnchorCandidates(
            collectionView: collectionView,
            previousIds: previousIds,
            previousItemsById: previousItemsById
        )
        let newItems = plan.orderedIds.compactMap { plan.itemsById[$0] }
        let anchor = ChatTranscriptProjector.resolvePaginationAnchor(
            visibleCandidates: visibleCandidates,
            oldItemsById: previousItemsById,
            newItems: newItems,
            newItemsById: plan.itemsById
        )

        let wasAutoBackfill = isAutoBackfillInFlight
        isAutoBackfillInFlight = false
        let wasPinned = isPinnedToBottom

        storePlan(plan)
        let snapshot = makeSnapshot(ids: plan.orderedIds, reconfiguredIds: plan.reconfiguredIds, dataSource: dataSource)

        performWithoutScrollSideEffects {
            UIView.performWithoutAnimation {
                dataSource.apply(snapshot, animatingDifferences: false)
                if wasAutoBackfill && wasPinned && !isUserInteracting(collectionView) {
                    collectionView.layoutIfNeeded()
                    let metrics = currentMetrics(for: collectionView)
                    if metrics.isContentOverflowing {
                        scrollToBottomSynchronously(collectionView)
                    } else {
                        collectionView.contentOffset.y = CGFloat(metrics.minOffsetY)
                    }
                } else if let anchor, let indexPath = dataSource.indexPath(for: anchor.itemId) {
                    applyTwoPassAnchorCompensation(
                        anchor: anchor,
                        indexPath: indexPath,
                        collectionView: collectionView
                    )
                }
            }
        }

        refreshEdgeStateWithoutTriggeringPagination(collectionView: collectionView)
        scheduleAutoBackfillIfNeeded(collectionView: collectionView)
    }

    private func applyIncrementalUpdate(
        plan: ChatTranscriptUpdatePlan,
        reduceMotion: Bool,
        scrollSignalIncremented: Bool,
        collectionView: ChatTranscriptCollectionView,
        dataSource: UICollectionViewDiffableDataSource<ChatTranscriptSection, String>
    ) {
        let toggledItemId = pendingAnimatedToggleItemId
        pendingAnimatedToggleItemId = nil

        let wasPinned = isPinnedToBottom
        let userInteracting = isUserInteracting(collectionView)

        storePlan(plan)

        let shouldAnimateToggle = toggledItemId != nil
            && plan.isStructureUnchanged
            && !reduceMotion
            && !plan.reconfiguredIds.isEmpty

        let snapshot = makeSnapshot(ids: plan.orderedIds, reconfiguredIds: plan.reconfiguredIds, dataSource: dataSource)
        performWithoutScrollSideEffects {
            if shouldAnimateToggle {
                dataSource.apply(snapshot, animatingDifferences: true)
            } else {
                UIView.performWithoutAnimation {
                    dataSource.apply(snapshot, animatingDifferences: false)
                }
            }
        }

        if scrollSignalIncremented {
            triggerExplicitScrollToBottom(collectionView: collectionView, reduceMotion: reduceMotion)
            return
        }

        guard toggledItemId == nil else {
            refreshEdgeStateWithoutTriggeringPagination(collectionView: collectionView)
            return
        }

        if wasPinned && !userInteracting && !isProgrammaticScrollingToBottom {
            performWithoutScrollSideEffects {
                UIView.performWithoutAnimation {
                    collectionView.layoutIfNeeded()
                    let metrics = currentMetrics(for: collectionView)
                    let targetY = metrics.isContentOverflowing ? metrics.maxOffsetY : metrics.minOffsetY
                    if abs(Double(collectionView.contentOffset.y) - targetY) > 0.5 {
                        collectionView.contentOffset.y = CGFloat(targetY)
                    }
                }
            }
            isPinnedToBottom = true
            publishNearBottomIfNeeded(true)
        } else {
            refreshEdgeStateWithoutTriggeringPagination(collectionView: collectionView)
        }
        scheduleAutoBackfillIfNeeded(collectionView: collectionView)
    }

    private func storePlan(_ plan: ChatTranscriptUpdatePlan) {
        orderedIds = plan.orderedIds
        itemsById = plan.itemsById
        assistantMetaByMessageId = plan.assistantMetaByMessageId
    }

    private func makeSnapshot(
        ids: [String],
        reconfiguredIds: [String],
        dataSource: UICollectionViewDiffableDataSource<ChatTranscriptSection, String>
    ) -> NSDiffableDataSourceSnapshot<ChatTranscriptSection, String> {
        var snapshot = NSDiffableDataSourceSnapshot<ChatTranscriptSection, String>()
        snapshot.appendSections([.main])
        snapshot.appendItems(ids, toSection: .main)
        if !reconfiguredIds.isEmpty {
            let existing = Set(dataSource.snapshot().itemIdentifiers)
            let incoming = Set(ids)
            let validReconfigured = reconfiguredIds.filter { existing.contains($0) && incoming.contains($0) }
            if !validReconfigured.isEmpty {
                snapshot.reconfigureItems(validReconfigured)
            }
        }
        return snapshot
    }
}
