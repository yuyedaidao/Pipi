import PipiRuntime
import SwiftUI

/// 底部悬浮 Liquid Glass 输入胶囊（Composer Pill，`docs/ios-design.md §2.4 & §2.6`）。
struct ComposerBar: View {
    @Binding var text: String
    let interaction: ComposerInteraction
    let isAborting: Bool
    let haptics: Bool
    let requestStop: () -> Void
    let isHostOffline: Bool
    let isSending: Bool
    let errorMessage: String?
    let onDismissError: () -> Void
    let onSend: (ChatDeliveryMode) -> Void
    @GestureState private var pressing = false
    @State private var start: ComposerInteraction?
    @State private var began = Date.distantPast
    @State private var invalidated = false
    @State private var armed = false
    @State private var inside = false

    private var hasText: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var enabled: Bool { !isSending && !isAborting && !isHostOffline }
    private var canSend: Bool { enabled && hasText }

    var body: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.xSmall + 2) {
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

            HStack(alignment: .bottom, spacing: PipiSpacing.small) {
                TextField(
                    "输入消息",
                    text: $text,
                    axis: .vertical
                )
                .font(PipiTypography.secondary)
                .lineLimit(1 ... 5)
                .textFieldStyle(.plain)
                .padding(.horizontal, PipiSpacing.small)
                .padding(.vertical, 8)
                .disabled(isSending)

                if interaction.running || isAborting {
                    Button(action: requestStop) {
                        Group {
                            if isAborting {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "stop.fill")
                            }
                        }
                        .pipiActionCircle(
                            fill: hasText ? PipiColor.bgSurface : PipiColor.accent,
                            ink: hasText ? PipiColor.textPrimary : .white
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!enabled)
                    .accessibilityLabel(isAborting ? "正在停止" : "停止当前任务")
                }
                if !interaction.running || hasText || isSending {
                    sendControl
                }
            }
            .padding(.horizontal, PipiSpacing.small + 2)
            .padding(.vertical, PipiSpacing.small)
            .pipiGlass(
                in: RoundedRectangle(cornerRadius: PipiRadius.floatingDock, style: .continuous),
                interactive: true
            )
        }
        .frame(maxWidth: PipiSpacing.maxReadableWidth)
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
