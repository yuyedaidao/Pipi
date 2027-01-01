import SwiftUI

/// 思考过程块：收起为极简无框文字行（固定标题防流式抖动），展开为左竖线引文风格。
struct ThinkingBlockView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let text: String
    let isStreaming: Bool
    var externalExpanded: Bool?
    var onToggle: (() -> Void)?

    @State private var localExpanded = false

    private var isExpanded: Bool {
        externalExpanded ?? localExpanded
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.small) {
            Button {
                if let onToggle {
                    onToggle()
                } else {
                    withAnimation(PipiMotion.standard(reduceMotion: reduceMotion)) {
                        localExpanded.toggle()
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    if isStreaming {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "sparkles")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(PipiColor.textSecondary)
                    }

                    Text(isStreaming ? "正在思考…" : "思考过程")
                        .font(PipiTypography.caption.weight(.medium))
                        .foregroundStyle(PipiColor.textSecondary)

                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(PipiColor.textSecondary.opacity(0.75))
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isStreaming ? "正在思考" : (isExpanded ? "收起思考过程" : "展开思考过程"))

            if isExpanded {
                Text(text)
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.textSecondary)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, PipiSpacing.medium + 2.5)
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(PipiColor.borderSubtle)
                            .frame(width: 2.5)
                    }
                    .padding(.leading, 4)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
