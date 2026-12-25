import SwiftUI

/// 底部悬浮 Liquid Glass 输入胶囊（Composer Pill，`docs/ios-design.md §2.4 & §2.6`）。
///
/// - 空闲发送 `prompt`，运行中切换为琥珀色「插话 (`steer`)」；
/// - 离线或编辑中自动显示本地草稿暂存提示，发送失败时保留文本并展示内联错误。
struct ComposerBar: View {
    @Binding var text: String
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
            } else if isHostOffline || hasSavedDraft {
                HStack(spacing: 6) {
                    PipiStatusDot(
                        color: isHostOffline ? PipiColor.semanticDanger : PipiColor.semanticPending,
                        size: 6
                    )
                    Text(
                        isHostOffline
                            ? "主机当前离线，输入内容已自动暂存为本地草稿"
                            : "草稿已自动本地保存"
                    )
                    .font(.caption2)
                    .foregroundStyle(isHostOffline ? PipiColor.semanticDanger : PipiColor.semanticPending)
                }
                .padding(.horizontal, PipiSpacing.medium)
            }

            HStack(alignment: .bottom, spacing: PipiSpacing.small) {
                TextField(
                    isRunning ? "运行中：输入立即插话 (steer)…" : "向 Pi 发送指令…",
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
                            Image(systemName: "arrow.up")
                                .font(.caption.weight(.bold))
                        }
                        Text(isRunning ? "插话" : "发送")
                            .font(PipiTypography.caption.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, PipiSpacing.medium)
                    .frame(height: 34)
                    .background(sendButtonColor, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!canSubmit)
                .accessibilityLabel(isRunning ? "立即插话发送" : "发送指令")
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

    private var canSubmit: Bool {
        !isSending && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var sendButtonColor: Color {
        if !canSubmit {
            return PipiColor.textSecondary.opacity(0.45)
        }
        return isRunning ? PipiColor.semanticPending : PipiColor.accent
    }
}
