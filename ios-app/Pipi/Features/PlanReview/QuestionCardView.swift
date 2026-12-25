import PipiMarkdown
import SwiftUI

/// `:::question` 原生单选/多选确认卡片（严格对齐 `docs/pipi-ios-design-prototype.html`）。
struct QuestionCardView: View {
    let question: PlanQuestion
    let selectedOptionIds: Set<String>
    @Binding var note: String
    let hapticsEnabled: Bool
    let onToggleOption: (PlanQuestionOption) -> Void

    @State private var selectionFeedbackTrigger = 0

    var body: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.medium) {
            HStack {
                Text(":::question")
                    .font(.caption.monospaced().weight(.semibold))
                    .foregroundStyle(PipiColor.accent)
                    .padding(.horizontal, PipiSpacing.small)
                    .padding(.vertical, 3)
                    .background(PipiColor.accent.opacity(0.12), in: .rect(cornerRadius: 6, style: .continuous))

                Spacer()

                Text(question.selectionMode == .single ? "单选确认" : "多选确认")
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.textSecondary)
            }

            Text(question.prompt)
                .font(PipiTypography.secondary.weight(.semibold))
                .foregroundStyle(PipiColor.textPrimary)
                .lineSpacing(3)

            VStack(spacing: PipiSpacing.small) {
                ForEach(question.options) { option in
                    optionRow(option)
                }
            }

            TextField("可选：附带补充说明…", text: $note)
                .font(PipiTypography.caption)
                .padding(.horizontal, PipiSpacing.medium)
                .padding(.vertical, PipiSpacing.small + 2)
                .background(PipiColor.bgCanvas, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                        .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
                )
        }
        .padding(PipiSpacing.large)
        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PipiRadius.card, style: .continuous)
                .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
        )
        .sensoryFeedback(.selection, trigger: selectionFeedbackTrigger)
    }

    private func optionRow(_ option: PlanQuestionOption) -> some View {
        let isSelected = selectedOptionIds.contains(option.id)
        return Button {
            if hapticsEnabled {
                selectionFeedbackTrigger += 1
            }
            onToggleOption(option)
        } label: {
            HStack(alignment: .top, spacing: PipiSpacing.medium) {
                selectionIndicator(isSelected: isSelected)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(option.title)
                            .font(PipiTypography.secondary.weight(.semibold))
                            .foregroundStyle(PipiColor.textPrimary)
                            .multilineTextAlignment(.leading)

                        if option.isRecommended {
                            Text("Recommended")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(PipiColor.semanticSuccess)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    PipiColor.semanticSuccess.opacity(0.14),
                                    in: .rect(cornerRadius: 5, style: .continuous)
                                )
                        }
                    }

                    if let detail = option.detail, !detail.isEmpty {
                        Text(detail)
                            .font(PipiTypography.caption)
                            .foregroundStyle(PipiColor.textSecondary)
                            .lineSpacing(3)
                            .multilineTextAlignment(.leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(PipiSpacing.medium)
            .background(PipiColor.bgCanvas, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                    .strokeBorder(
                        isSelected ? PipiColor.accent : PipiColor.borderSubtle,
                        lineWidth: isSelected ? 1.5 : 0.75
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func selectionIndicator(isSelected: Bool) -> some View {
        if question.selectionMode == .single {
            ZStack {
                Circle()
                    .strokeBorder(isSelected ? PipiColor.accent : PipiColor.textSecondary, lineWidth: 1.5)
                    .background(Circle().fill(isSelected ? PipiColor.accent : Color.clear))
                    .frame(width: 18, height: 18)
                if isSelected {
                    Circle()
                        .fill(.white)
                        .frame(width: 6, height: 6)
                }
            }
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(isSelected ? PipiColor.accent : PipiColor.textSecondary, lineWidth: 1.5)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(isSelected ? PipiColor.accent : Color.clear)
                    )
                    .frame(width: 18, height: 18)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                }
            }
        }
    }
}
