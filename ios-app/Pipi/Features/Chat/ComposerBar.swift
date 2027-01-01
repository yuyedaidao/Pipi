import PipiRuntime
import SwiftUI

/// 底部悬浮双行 Liquid Glass 输入卡片（对标 Antigravity 移动端）。
///
/// 布局约束：
/// - 仅外层卡片应用单层 `.pipiGlass`，内部 `+` 菜单、复合模型芯片与右侧主操作圆钮均不叠加第二层玻璃；
/// - 右侧主操作圆钮**始终唯一**：空闲 `↑`、运行中空框 `■`、运行中有文字 `↑`（轻点排队，长按 0.45s 插话）。
struct ComposerBar: View {
    @Binding var text: String
    @Binding var textSelection: TextSelection?
    var isFocused: FocusState<Bool>.Binding
    let interaction: ComposerInteraction
    let isAborting: Bool
    let haptics: Bool
    let modelChipTitle: String
    let isModelChipEnabled: Bool
    let isModelLoading: Bool
    let isHostOffline: Bool
    let isSending: Bool
    let errorMessage: String?
    let requestStop: () -> Void
    let onTapModelChip: () -> Void
    let onSelectSlashMenu: () -> Void
    let onSelectMentionMenu: () -> Void
    let onDismissError: () -> Void
    let onSend: (ChatDeliveryMode) -> Void

    @GestureState private var pressing = false
    @State private var start: ComposerInteraction?
    @State private var began = Date.distantPast
    @State private var invalidated = false
    @State private var armed = false
    @State private var inside = false
    @State private var showAddMenu = false

    private var hasText: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var enabled: Bool { !isSending && !isAborting && !isHostOffline }
    private var canSend: Bool { enabled && hasText }
    private var showsStopAction: Bool { isAborting || (interaction.running && !hasText && !isSending) }

    var body: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.xSmall + 2) {
            statusBanner

            VStack(alignment: .leading, spacing: PipiSpacing.xSmall) {
                TextField(
                    "输入消息",
                    text: $text,
                    selection: $textSelection,
                    axis: .vertical
                )
                .font(PipiTypography.body)
                .lineLimit(1 ... 5)
                .textFieldStyle(.plain)
                .padding(.horizontal, PipiSpacing.small)
                .padding(.top, PipiSpacing.xSmall + 2)
                .padding(.bottom, PipiSpacing.xSmall)
                .focused(isFocused)
                .disabled(isSending)

                HStack(alignment: .center, spacing: PipiSpacing.small) {
                    addMenuButton
                    modelChipButton
                    Spacer(minLength: PipiSpacing.xSmall)
                    trailingActionButton
                }
            }
            .padding(.horizontal, PipiSpacing.small + 2)
            .padding(.vertical, PipiSpacing.small)
            .pipiGlass(
                in: RoundedRectangle(cornerRadius: PipiRadius.floatingDock, style: .continuous),
                interactive: false
            )
        }
        .frame(maxWidth: PipiSpacing.maxReadableWidth)
    }

    @ViewBuilder
    private var statusBanner: some View {
        if let errorMessage {
            HStack(spacing: PipiSpacing.small) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(PipiColor.semanticDanger)
                Text(errorMessage)
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.semanticDanger)
                    .lineLimit(2)
                Spacer()
                Button(action: onDismissError) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(PipiColor.textSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭错误提示")
            }
            .padding(.horizontal, PipiSpacing.medium)
            .padding(.vertical, 6)
            .background(
                PipiColor.bgElevated,
                in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                    .strokeBorder(PipiColor.semanticDanger.opacity(0.3), lineWidth: 0.5)
            )
        } else if isHostOffline {
            Text("主机离线，连接后可发送")
                .font(PipiTypography.caption)
                .foregroundStyle(PipiColor.textSecondary)
        } else if armed && pressing && inside {
            Text("松开插话")
                .font(PipiTypography.caption)
                .foregroundStyle(PipiColor.textSecondary)
        }
    }

    private var addMenuButton: some View {
        Button {
            showAddMenu.toggle()
        } label: {
            Image(systemName: "plus")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isHostOffline ? PipiColor.textSecondary.opacity(0.5) : PipiColor.textPrimary)
                .frame(width: 32, height: 32)
                .background(PipiColor.textPrimary.opacity(0.06), in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(isHostOffline || isSending)
        .accessibilityLabel("更多输入操作")
        .popover(
            isPresented: $showAddMenu,
            attachmentAnchor: .rect(.bounds),
            arrowEdge: .bottom
        ) {
            addMenuPopoverContent
                .presentationCompactAdaptation(.popover)
        }
    }

    private var addMenuPopoverContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                showAddMenu = false
                onSelectSlashMenu()
            } label: {
                Label("斜杠命令", systemImage: "terminal")
                    .font(PipiTypography.body)
                    .foregroundStyle(PipiColor.textPrimary)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .padding(.horizontal, PipiSpacing.large)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Divider()
                .padding(.horizontal, PipiSpacing.medium)

            Button {
                showAddMenu = false
                onSelectMentionMenu()
            } label: {
                Label("引用文件", systemImage: "at")
                    .font(PipiTypography.body)
                    .foregroundStyle(PipiColor.textPrimary)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .padding(.horizontal, PipiSpacing.large)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, PipiSpacing.xSmall)
        .frame(minWidth: 184)
    }

    private var modelChipButton: some View {
        Button(action: onTapModelChip) {
            HStack(spacing: 4) {
                Text(modelChipTitle)
                    .font(PipiTypography.caption.weight(.medium))
                    .foregroundStyle(isModelChipEnabled ? PipiColor.textPrimary : PipiColor.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if isModelLoading {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(PipiColor.textSecondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(PipiColor.textPrimary.opacity(0.06), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!isModelChipEnabled)
        .accessibilityLabel("选择模型与思考深度：\(modelChipTitle)")
    }

    @ViewBuilder
    private var trailingActionButton: some View {
        if showsStopAction {
            Button(action: requestStop) {
                Group {
                    if isAborting {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        Image(systemName: "stop.fill").font(.caption.bold())
                    }
                }
                .pipiActionCircle(fill: PipiColor.accent, ink: .white)
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .accessibilityLabel(isAborting ? "正在停止" : "停止当前任务")
        } else {
            sendControl
        }
    }

    private var sendControl: some View {
        Group {
            if isSending {
                ProgressView().controlSize(.small).tint(.white)
            } else {
                Image(systemName: "arrow.up").font(.body.bold())
            }
        }
        .pipiActionCircle(fill: canSend || isSending ? PipiColor.accent : PipiColor.textSecondary.opacity(0.35))
        .gesture(sendGesture, including: canSend ? .all : .none)
        .onChange(of: pressing) {
            if !pressing { resetPress() }
        }
        .onChange(of: interaction) { invalidated = pressing }
        .onChange(of: canSend) { invalidated = pressing }
        .task(id: pressing) {
            guard pressing, interaction.running else { return }
            do {
                try await Task.sleep(for: .seconds(ComposerInteraction.holdDuration))
                if start == interaction && inside && !invalidated { armed = true }
            } catch { return }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: armed) { _, value in value && haptics }
        .accessibilityElement()
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(isSending ? "正在发送" : (interaction.running ? "排队追问" : "发送"))
        .accessibilityAction {
            if canSend { onSend(interaction.running ? .followUp : .prompt) }
        }
        .accessibilityActions {
            if interaction.running && canSend {
                Button("立即插话") { onSend(.steer) }
            }
        }
        .disabled(!canSend)
    }

    private func resetPress() {
        invalidated = false
        start = nil
        armed = false
        inside = false
    }

    private var sendGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($pressing) { _, active, _ in active = true }
            .onChanged { value in
                if start == nil {
                    start = interaction
                    began = value.time
                }
                inside = Self.hitArea.contains(value.location)
            }
            .onEnded { value in
                defer { resetPress() }
                guard !invalidated, let delivery = start?.delivery(
                    endedIn: interaction, inside: Self.hitArea.contains(value.location),
                    held: value.time.timeIntervalSince(began), text: text, enabled: enabled
                ) else { return }
                onSend(delivery)
            }
    }

    private static let hitArea = CGRect(x: 0, y: 0, width: 44, height: 44)
}

// MARK: - Previews

private struct ComposerBarPreviewHost: View {
    @State private var text: String
    @State private var selection: TextSelection?
    @State private var errorMessage: String?
    @FocusState private var isFocused: Bool

    let interaction: ComposerInteraction
    let modelChipTitle: String
    let isAborting: Bool
    let isHostOffline: Bool
    let isSending: Bool

    init(
        text: String = "",
        modelChipTitle: String = "Claude Opus 4.6 · 高",
        running: Bool = false,
        turn: UInt64 = 0,
        isAborting: Bool = false,
        isHostOffline: Bool = false,
        isSending: Bool = false,
        errorMessage: String? = nil
    ) {
        _text = State(initialValue: text)
        _errorMessage = State(initialValue: errorMessage)
        self.modelChipTitle = modelChipTitle
        interaction = ComposerInteraction(running: running, turn: turn)
        self.isAborting = isAborting
        self.isHostOffline = isHostOffline
        self.isSending = isSending
    }

    var body: some View {
        VStack {
            Spacer()
            ComposerBar(
                text: $text,
                textSelection: $selection,
                isFocused: $isFocused,
                interaction: interaction,
                isAborting: isAborting,
                haptics: true,
                modelChipTitle: modelChipTitle,
                isModelChipEnabled: !isHostOffline,
                isModelLoading: false,
                isHostOffline: isHostOffline,
                isSending: isSending,
                errorMessage: errorMessage,
                requestStop: {},
                onTapModelChip: {},
                onSelectSlashMenu: {},
                onSelectMentionMenu: {},
                onDismissError: { errorMessage = nil },
                onSend: { _ in }
            )
            .padding(.horizontal, PipiSpacing.medium)
            .padding(.bottom, PipiSpacing.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PipiColor.bgCanvas.ignoresSafeArea())
    }
}

#Preview("双行输入卡 - 空白（浅色）") {
    ComposerBarPreviewHost()
        .preferredColorScheme(.light)
}

#Preview("双行输入卡 - 运行中空框（停止）") {
    ComposerBarPreviewHost(running: true, turn: 3)
        .preferredColorScheme(.light)
}

#Preview("双行输入卡 - 运行中输入（排队/插话）") {
    ComposerBarPreviewHost(text: "顺便把预览也加上", running: true, turn: 3)
        .preferredColorScheme(.dark)
}
