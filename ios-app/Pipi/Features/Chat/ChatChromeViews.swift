import PipiProtocol
import PipiRuntime
import SwiftUI

struct ChatPendingPlanBanner: View {
    let review: PendingReviewItem

    var body: some View {
        NavigationLink(value: AppRoute.planReview(PlanReviewTarget(pendingItem: review))) {
            HStack(spacing: PipiSpacing.medium) {
                PipiStatusDot(color: PipiColor.semanticPending, size: 9)
                VStack(alignment: .leading, spacing: 2) {
                    Text("待审阅")
                        .font(PipiTypography.caption.weight(.semibold))
                        .foregroundStyle(PipiColor.textPrimary)
                    Text(review.review.title.isEmpty ? review.projectDisplayName : review.review.title)
                        .font(PipiTypography.caption)
                        .foregroundStyle(PipiColor.textSecondary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(PipiColor.textSecondary)
            }
            .padding(.horizontal, PipiSpacing.medium + 2)
            .padding(.vertical, PipiSpacing.small + 2)
            .pipiGlass(in: RoundedRectangle(cornerRadius: PipiRadius.card, style: .continuous), interactive: true)
        }
        .buttonStyle(.plain)
    }
}

struct ChatScrollToBottomButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.down")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(PipiColor.textPrimary)
                .frame(width: 38, height: 38)
                .pipiGlass(in: Circle(), interactive: true)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("回到底部")
    }
}

struct ReadOnlyHistoricalSessionBar: View {
    let onCreateSession: () -> Void

    var body: some View {
        HStack(spacing: PipiSpacing.medium) {
            Text("历史会话（仅可查看）")
                .font(PipiTypography.caption)
                .foregroundStyle(PipiColor.textSecondary)
            Spacer()
            Button("新建会话", action: onCreateSession)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, PipiSpacing.medium)
        .padding(.vertical, PipiSpacing.small + 2)
        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PipiRadius.card, style: .continuous)
                .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
        )
    }
}
