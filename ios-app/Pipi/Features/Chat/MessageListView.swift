import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI
import UIKit

/// 极简通栏消息列表（底层 `UICollectionView` + `UIHostingConfiguration` 块级真复用，严禁使用玻璃材质，
/// 底部穿透悬浮 `ComposerBar` 产生 Liquid Glass 折射并通过实测差值注入精确底边距，向上阅读绝不抢滚动条，跨页 0.0pt 锚点保位）。
struct MessageListView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let sessionKey: SessionKey
    let streamState: SessionStreamState
    let sessionState: SessionState
    let renderConfig: ChatTranscriptRenderConfig
    let expansionState: ChatTranscriptExpansionState
    @Binding var isNearBottom: Bool
    let scrollToBottomSignal: Int
    let onLoadOlder: () -> Void
    let onToggleThinking: (String) -> Void
    let onToggleToolEntry: (String, String?, Bool) -> Void
    let onToggleToolStep: (String) -> Void
    let onShowFullToolOutput: (String) -> Void
    let onSelectMessageText: (String) -> Void

    @State private var safeHeight: CGFloat = 0
    @State private var extendedHeight: CGFloat = 0

    private var bottomContentInset: CGFloat {
        guard safeHeight > 1, extendedHeight > 1 else { return 0 }
        return max(0, extendedHeight - safeHeight)
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.clear
                .allowsHitTesting(false)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newValue in
                    if abs(safeHeight - newValue) > 0.5 {
                        safeHeight = newValue
                    }
                }

            ChatCollectionRepresentable(
                input: ChatCollectionInput(
                    sessionKey: sessionKey,
                    streamState: streamState,
                    sessionState: sessionState,
                    renderConfig: renderConfig,
                    expansionState: expansionState,
                    scrollToBottomSignal: scrollToBottomSignal,
                    reduceMotion: reduceMotion
                ),
                bottomContentInset: bottomContentInset,
                actions: ChatCollectionActions(
                    onNearBottomChange: { newValue in
                        if isNearBottom != newValue {
                            isNearBottom = newValue
                        }
                    },
                    onLoadOlder: onLoadOlder,
                    onToggleThinking: onToggleThinking,
                    onToggleToolEntry: onToggleToolEntry,
                    onToggleToolStep: onToggleToolStep,
                    onShowFullToolOutput: onShowFullToolOutput,
                    onSelectMessageText: onSelectMessageText
                )
            )
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newValue in
                if abs(extendedHeight - newValue) > 0.5 {
                    extendedHeight = newValue
                }
            }
            .ignoresSafeArea(.container, edges: .bottom)
        }
    }
}

private struct ChatCollectionRepresentable: UIViewRepresentable {
    let input: ChatCollectionInput
    let bottomContentInset: CGFloat
    let actions: ChatCollectionActions

    func makeCoordinator() -> ChatCollectionCoordinator {
        ChatCollectionCoordinator(actions: actions)
    }

    func makeUIView(context: Context) -> ChatTranscriptCollectionView {
        let collectionView = ChatTranscriptCollectionView()
        context.coordinator.attach(to: collectionView)
        context.coordinator.applyBottomInset(bottomContentInset, to: collectionView)
        context.coordinator.apply(input: input)
        return collectionView
    }

    func updateUIView(_ uiView: ChatTranscriptCollectionView, context: Context) {
        context.coordinator.actions = actions
        context.coordinator.applyBottomInset(bottomContentInset, to: uiView)
        context.coordinator.apply(input: input)
    }

    static func dismantleUIView(_ uiView: ChatTranscriptCollectionView, coordinator: ChatCollectionCoordinator) {
        coordinator.teardown()
    }
}
