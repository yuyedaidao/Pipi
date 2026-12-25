import PipiStorage
import SwiftUI

/// 底部悬浮 Liquid Glass 输入胶囊（Composer Pill，`docs/ios-design.md §2.4 & §2.6`）。
///
/// - 空闲发送 `prompt`，运行中支持在「立即插话 (`steer`)」与「排队追问 (`follow_up`)」间一键切换；
/// - 离线或编辑中自动显示本地草稿暂存提示，发送失败时保留文本并展示内联错误。
struct ComposerBar: View {
    @Binding var text: String
    @Binding var runningSendMode: RunningSendMode
    let isRunning: Bool
    let isHostOffline: Bool
    let hasSavedDraft: Bool
    let isSending: Bool
    let errorMessage: String?
    let onDismissError: () -> Void
    let onSend: () -> Void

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
            } else if isRunning || isHostOffline || hasSavedDraft {
                HStack(spacing: PipiSpacing.small) {
                    if isRunning {
                        runningModeSwitcher
                    }
                    Spacer(minLength: 4)
                    if isHostOffline || hasSavedDraft {
                        HStack(spacing: 5) {
                            PipiStatusDot(
                                color: isHostOffline ? PipiColor.semanticDanger : PipiColor.semanticPending,
                                size: 6
                            )
                            Text(
                                isHostOffline
                                    ? "离线 · 草稿已暂存"
                                    : "草稿已保存"
                            )
                            .font(.caption2)
                            .foregroundStyle(isHostOffline ? PipiColor.semanticDanger : PipiColor.semanticPending)
                            .lineLimit(1)
                        }
                    }
                }
                .padding(.horizontal, PipiSpacing.xSmall)
            }

            HStack(alignment: .bottom, spacing: PipiSpacing.small) {
                TextField(
                    isRunning ? "运行中：输入\(runningSendMode.displayName)…" : "向 Pi 发送指令…",
                    text: $text,
                    axis: .vertical
                )
                .font(PipiTypography.secondary)
                .lineLimit(1 ... 5)
                .textFieldStyle(.plain)
                .padding(.horizontal, PipiSpacing.small)
                .padding(.vertical, 8)
                .disabled(isSending)

                Button(action: onSend) {
                    HStack(spacing: 4) {
                        if isSending {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                        } else {
                            Image(systemName: isRunning && runningSendMode == .followUp ? "text.append" : "arrow.up")
                                .font(.caption.weight(.bold))
                        }
                        Text(isRunning ? runningSendMode.shortLabel : "发送")
                            .font(PipiTypography.caption.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, PipiSpacing.medium)
                    .frame(height: 34)
                    .background(sendButtonColor, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!canSubmit)
                .accessibilityLabel(isRunning ? runningSendMode.displayName : "发送指令")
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

    private var runningModeSwitcher: some View {
        HStack(spacing: 4) {
            modePill(.steer, label: "立即插话", activeColor: PipiColor.semanticPending)
            modePill(.followUp, label: "排队追问", activeColor: PipiColor.accent)
        }
        .padding(3)
        .pipiGlass(in: Capsule(), interactive: true)
    }

    private func modePill(_ mode: RunningSendMode, label: String, activeColor: Color) -> some View {
        let isSelected = runningSendMode == mode
        return Button {
            runningSendMode = mode
        } label: {
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(isSelected ? .white : PipiColor.textSecondary)
                .padding(.horizontal, PipiSpacing.small + 2)
                .padding(.vertical, 4)
                .background(isSelected ? activeColor : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("切换为\(mode.displayName)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var canSubmit: Bool {
        !isSending && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var sendButtonColor: Color {
        if !canSubmit {
            return PipiColor.textSecondary.opacity(0.45)
        }
        guard isRunning else { return PipiColor.accent }
        return runningSendMode == .steer ? PipiColor.semanticPending : PipiColor.accent
    }
}
