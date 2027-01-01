import Foundation
import PipiRuntime
import UIKit

extension ChatCollectionCoordinator: UICollectionViewDelegate {
    // MARK: - 滚动定位、跨页锚点补偿与键盘/旋转响应

    func positionInitialMessagesIfPossible(collectionView: ChatTranscriptCollectionView) {
        guard collectionView.bounds.width > 1, collectionView.bounds.height > 1 else {
            pendingInitialPositioningAfterLayout = true
            return
        }
        hasPositionedInitialMessages = true
        pendingInitialPositioningAfterLayout = false

        performWithoutScrollSideEffects {
            UIView.performWithoutAnimation {
                collectionView.layoutIfNeeded()
                let metrics = currentMetrics(for: collectionView)
                if metrics.isContentOverflowing {
                    scrollToBottomSynchronously(collectionView)
                } else {
                    collectionView.contentOffset.y = CGFloat(metrics.minOffsetY)
                }
            }
        }
        isPinnedToBottom = true
        isNearTop = false
        publishNearBottomIfNeeded(true)
        scheduleAutoBackfillIfNeeded(collectionView: collectionView)
    }

    func applyTwoPassAnchorCompensation(
        anchor: ChatPaginationAnchor,
        indexPath: IndexPath,
        collectionView: ChatTranscriptCollectionView
    ) {
        // Pass 1: 估算定位至目标窗口附近，触发目标区 Cell 自适应测量
        collectionView.layoutIfNeeded()
        if let attr1 = collectionView.layoutAttributesForItem(at: indexPath) {
            let offset1 = targetOffsetY(for: anchor, frame: attr1.frame)
            collectionView.contentOffset.y = clampedOffsetY(offset1, in: collectionView)
        }

        // Pass 2: 目标窗口周围真实高度已落盘，二次校准并停止翻页前残留惯性减速，实现 0.0pt 原位续接
        collectionView.layoutIfNeeded()
        if let attr2 = collectionView.layoutAttributesForItem(at: indexPath) {
            let offset2 = targetOffsetY(for: anchor, frame: attr2.frame)
            let clamped = clampedOffsetY(offset2, in: collectionView)
            collectionView.setContentOffset(CGPoint(x: collectionView.contentOffset.x, y: clamped), animated: false)
        }
    }

    func triggerExplicitScrollToBottom(
        collectionView: ChatTranscriptCollectionView,
        reduceMotion: Bool
    ) {
        isPinnedToBottom = true
        publishNearBottomIfNeeded(true)

        collectionView.layoutIfNeeded()
        let metrics = currentMetrics(for: collectionView)
        guard metrics.isContentOverflowing else {
            performWithoutScrollSideEffects {
                collectionView.setContentOffset(CGPoint(x: 0, y: metrics.minOffsetY), animated: false)
            }
            return
        }

        if reduceMotion {
            performWithoutScrollSideEffects {
                UIView.performWithoutAnimation {
                    scrollToBottomSynchronously(collectionView)
                }
            }
            return
        }

        isProgrammaticScrollingToBottom = true
        if collectionView.numberOfSections > 0 {
            let itemCount = collectionView.numberOfItems(inSection: 0)
            if itemCount > 0 {
                let lastIndexPath = IndexPath(item: itemCount - 1, section: 0)
                collectionView.scrollToItem(at: lastIndexPath, at: .bottom, animated: true)
                return
            }
        }
        collectionView.setContentOffset(CGPoint(x: 0, y: metrics.maxOffsetY), animated: true)
    }

    func handleSafeAreaBottomChanged(deltaBottom: CGFloat) {
        guard let collectionView else { return }
        guard !isUserInteracting(collectionView) else { return }

        let metrics = currentMetrics(for: collectionView)
        if deltaBottom > 0 {
            if isPinnedToBottom {
                performWithoutScrollSideEffects {
                    let targetY = metrics.isContentOverflowing ? metrics.maxOffsetY : metrics.minOffsetY
                    collectionView.contentOffset.y = CGFloat(targetY)
                }
            }
        } else if metrics.needsTopSnap {
            performWithoutScrollSideEffects {
                collectionView.contentOffset.y = CGFloat(metrics.minOffsetY)
            }
        } else if Double(collectionView.contentOffset.y) > metrics.maxOffsetY + 0.5 {
            performWithoutScrollSideEffects {
                collectionView.contentOffset.y = CGFloat(metrics.maxOffsetY)
            }
        }
        refreshEdgeStateWithoutTriggeringPagination(collectionView: collectionView)
        scheduleAutoBackfillIfNeeded(collectionView: collectionView)
    }

    func handleLayoutBoundsReady() {
        guard let collectionView else { return }
        if pendingInitialPositioningAfterLayout && !orderedIds.isEmpty {
            positionInitialMessagesIfPossible(collectionView: collectionView)
            return
        }
        guard !isUserInteracting(collectionView) else { return }
        let metrics = currentMetrics(for: collectionView)
        if !metrics.isContentOverflowing && metrics.needsTopSnap {
            performWithoutScrollSideEffects {
                collectionView.contentOffset.y = CGFloat(metrics.minOffsetY)
            }
        } else if isPinnedToBottom && metrics.isContentOverflowing {
            performWithoutScrollSideEffects {
                collectionView.contentOffset.y = CGFloat(metrics.maxOffsetY)
            }
        }
        scheduleAutoBackfillIfNeeded(collectionView: collectionView)
    }

    func scheduleAutoBackfillIfNeeded(collectionView: ChatTranscriptCollectionView) {
        guard collectionView.bounds.width > 1,
              collectionView.bounds.height > 1,
              let input = lastAppliedInput
        else {
            return
        }
        let metrics = currentMetrics(for: collectionView)
        guard metrics.shouldAutoBackfillUnderfilledViewport(
            stream: input.streamState,
            attempts: autoBackfillAttempts,
            lastAttemptEarliestSeq: lastAutoBackfillEarliestSeq
        ) else {
            autoBackfillTask?.cancel()
            autoBackfillTask = nil
            return
        }

        let targetSessionKey = input.sessionKey
        let targetEarliestSeq = input.streamState.earliestLoadedSeq
        autoBackfillTask?.cancel()
        autoBackfillTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(180))
            } catch {
                return
            }
            guard let self,
                  let collectionView = self.collectionView,
                  let latest = self.lastAppliedInput,
                  latest.sessionKey == targetSessionKey,
                  latest.streamState.earliestLoadedSeq == targetEarliestSeq,
                  !self.isUserInteracting(collectionView)
            else {
                return
            }
            self.autoBackfillTask = nil
            collectionView.layoutIfNeeded()
            let freshMetrics = self.currentMetrics(for: collectionView)
            guard freshMetrics.shouldAutoBackfillUnderfilledViewport(
                stream: latest.streamState,
                attempts: self.autoBackfillAttempts,
                lastAttemptEarliestSeq: self.lastAutoBackfillEarliestSeq
            ) else {
                return
            }
            self.autoBackfillAttempts += 1
            self.lastAutoBackfillEarliestSeq = targetEarliestSeq
            self.isAutoBackfillInFlight = true
            self.actions.onLoadOlder()
        }
    }

    // MARK: - UIScrollViewDelegate

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        isProgrammaticScrollingToBottom = false
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard let collectionView,
              !isSuppressingScrollSideEffects,
              !collectionView.isInsideLayoutSubviews
        else { return }
        let metrics = currentMetrics(for: collectionView)
        let userActive = isUserInteracting(collectionView)

        if userActive {
            isPinnedToBottom = metrics.isNearBottom
            publishNearBottomIfNeeded(metrics.isNearBottom)
        } else if !isProgrammaticScrollingToBottom {
            if metrics.needsTopSnap {
                performWithoutScrollSideEffects {
                    collectionView.contentOffset.y = CGFloat(metrics.minOffsetY)
                }
            }
            isPinnedToBottom = metrics.isNearBottom
            publishNearBottomIfNeeded(metrics.isNearBottom)
        }

        let enteredTop = !isNearTop && metrics.isNearTop
        isNearTop = metrics.isNearTop
        if enteredTop, userActive {
            requestLoadOlderIfEligible()
        }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard !decelerate, let collectionView else { return }
        finalizeScrollInteraction(collectionView: collectionView)
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard let collectionView else { return }
        finalizeScrollInteraction(collectionView: collectionView)
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        guard let collectionView else { return }
        let wasScrollingToBottom = isProgrammaticScrollingToBottom
        isProgrammaticScrollingToBottom = false
        if wasScrollingToBottom {
            performWithoutScrollSideEffects {
                collectionView.layoutIfNeeded()
                let metrics = currentMetrics(for: collectionView)
                let exactY = metrics.isContentOverflowing ? metrics.maxOffsetY : metrics.minOffsetY
                if abs(Double(collectionView.contentOffset.y) - exactY) > 1 {
                    collectionView.setContentOffset(CGPoint(x: 0, y: exactY), animated: false)
                }
            }
            isPinnedToBottom = true
            publishNearBottomIfNeeded(true)
        }
    }

    // MARK: - 内部几何与状态辅助

    func collectVisibleAnchorCandidates(
        collectionView: ChatTranscriptCollectionView,
        previousIds: [String],
        previousItemsById: [String: ChatTranscriptItem]
    ) -> [ChatVisibleAnchorCandidate] {
        let offsetY = collectionView.contentOffset.y
        return collectionView.indexPathsForVisibleItems.sorted().compactMap { indexPath in
            guard indexPath.item < previousIds.count else { return nil }
            let itemId = previousIds[indexPath.item]
            guard let item = previousItemsById[itemId],
                  let attrs = collectionView.layoutAttributesForItem(at: indexPath)
            else {
                return nil
            }
            return ChatVisibleAnchorCandidate(
                itemId: itemId,
                anchorGroupId: item.anchorGroupId,
                screenMinY: Double(attrs.frame.minY - offsetY),
                screenMaxY: Double(attrs.frame.maxY - offsetY)
            )
        }
    }

    func requestLoadOlderIfEligible() {
        guard let stream = lastAppliedInput?.streamState,
              stream.hasMoreHistory || stream.historyError != nil,
              !stream.isLoadingHistory
        else {
            return
        }
        actions.onLoadOlder()
    }

    func refreshEdgeStateWithoutTriggeringPagination(collectionView: ChatTranscriptCollectionView) {
        let metrics = currentMetrics(for: collectionView)
        isPinnedToBottom = metrics.isNearBottom
        isNearTop = metrics.isNearTop
        publishNearBottomIfNeeded(metrics.isNearBottom)
    }

    func currentMetrics(for collectionView: ChatTranscriptCollectionView) -> ChatScrollMetrics {
        ChatScrollMetrics(
            boundsHeight: Double(collectionView.bounds.height),
            contentHeight: Double(collectionView.collectionViewLayout.collectionViewContentSize.height),
            contentOffsetY: Double(collectionView.contentOffset.y),
            adjustedInsetTop: Double(collectionView.adjustedContentInset.top),
            adjustedInsetBottom: Double(collectionView.adjustedContentInset.bottom)
        )
    }

    func isUserInteracting(_ collectionView: ChatTranscriptCollectionView) -> Bool {
        collectionView.isTracking || collectionView.isDragging || collectionView.isDecelerating
    }

    func performWithoutScrollSideEffects(_ work: () -> Void) {
        let previous = isSuppressingScrollSideEffects
        isSuppressingScrollSideEffects = true
        work()
        isSuppressingScrollSideEffects = previous
    }

    func publishNearBottomIfNeeded(_ newValue: Bool) {
        guard lastReportedNearBottom != newValue else { return }
        lastReportedNearBottom = newValue
        Task { @MainActor [weak self] in
            self?.actions.onNearBottomChange(newValue)
        }
    }

    func scrollToBottomSynchronously(_ collectionView: ChatTranscriptCollectionView) {
        guard collectionView.numberOfSections > 0 else { return }
        let itemCount = collectionView.numberOfItems(inSection: 0)
        guard itemCount > 0 else { return }
        let lastIndexPath = IndexPath(item: itemCount - 1, section: 0)
        collectionView.scrollToItem(at: lastIndexPath, at: .bottom, animated: false)
        collectionView.layoutIfNeeded()
        let exactMax1 = currentMetrics(for: collectionView).maxOffsetY
        collectionView.contentOffset.y = CGFloat(exactMax1)
        collectionView.layoutIfNeeded()
        let exactMax2 = currentMetrics(for: collectionView).maxOffsetY
        collectionView.contentOffset.y = CGFloat(exactMax2)
    }

    private func targetOffsetY(for anchor: ChatPaginationAnchor, frame: CGRect) -> CGFloat {
        switch anchor {
        case let .preserveMinY(_, targetScreenMinY):
            return frame.minY - CGFloat(targetScreenMinY)
        case let .preserveMaxY(_, targetScreenMaxY):
            return frame.maxY - CGFloat(targetScreenMaxY)
        }
    }

    private func clampedOffsetY(_ rawOffsetY: CGFloat, in collectionView: ChatTranscriptCollectionView) -> CGFloat {
        let metrics = currentMetrics(for: collectionView)
        return min(max(rawOffsetY, CGFloat(metrics.minOffsetY)), CGFloat(metrics.maxOffsetY))
    }

    private func finalizeScrollInteraction(collectionView: ChatTranscriptCollectionView) {
        let metrics = currentMetrics(for: collectionView)
        if metrics.needsTopSnap {
            performWithoutScrollSideEffects {
                collectionView.setContentOffset(CGPoint(x: 0, y: metrics.minOffsetY), animated: true)
            }
        }
        isPinnedToBottom = metrics.isNearBottom
        isNearTop = metrics.isNearTop
        publishNearBottomIfNeeded(metrics.isNearBottom)
    }
}
