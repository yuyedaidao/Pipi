import SwiftUI

/// 消息列表顶部的向上分页控件（加载态 / 错误重试 / 点击加载更早消息）。
struct ChatHistoryHeaderView: View {
    let hasMoreHistory: Bool
    let isLoadingHistory: Bool
    let historyError: String?
    let onLoadOlder: () -> Void

    var body: some View {
        if isLoadingHistory {
            HStack(spacing: PipiSpacing.small) {
                ProgressView()
                    .controlSize(.small)
                Text("正在加载更早消息…")
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, PipiSpacing.xSmall)
        } else if let historyError {
            HStack(spacing: PipiSpacing.small) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(PipiColor.semanticDanger)
                Text(historyError)
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.semanticDanger)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button("重试", action: onLoadOlder)
                    .font(PipiTypography.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }
            .padding(.horizontal, PipiSpacing.medium)
            .padding(.vertical, PipiSpacing.small)
            .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
        } else if hasMoreHistory {
            HStack {
                Spacer()
                Button(action: onLoadOlder) {
                    Label("加载更早消息", systemImage: "arrow.up.circle")
                        .font(PipiTypography.caption.weight(.medium))
                        .foregroundStyle(PipiColor.textSecondary)
                        .padding(.horizontal, PipiSpacing.medium)
                        .padding(.vertical, 6)
                        .background(PipiColor.bgSurface, in: Capsule())
                }
                .buttonStyle(.plain)
                Spacer()
            }
            .padding(.vertical, PipiSpacing.xSmall)
        } else {
            Color.clear.frame(height: 1)
        }
    }
}
