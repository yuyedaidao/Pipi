import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

/// 单行 Diff 评论编辑半屏 Sheet（视觉对齐 `PlanCommentSheet`）。
struct DiffLineCommentSheet: View {
    @Environment(\.dismiss) private var dismiss

    let anchor: DiffLineAnchor
    let initialComment: String
    let onSave: (String) -> Void
    let onDelete: () -> Void

    @State private var draft = ""
    @FocusState private var isEditorFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: PipiSpacing.large) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(anchor.filePath) · \(anchor.lineLabel)")
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(lineAccentColor)
                        .lineLimit(1)
                        .truncationMode(.head)

                    Text(anchor.content.isEmpty ? "（空行）" : anchor.content)
                        .font(PipiTypography.codeBlock)
                        .foregroundStyle(PipiColor.textSecondary)
                        .lineLimit(3)
                }
                .padding(.vertical, PipiSpacing.small)
                .padding(.leading, PipiSpacing.medium)
                .padding(.trailing, PipiSpacing.small)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(lineAccentColor)
                        .frame(width: 3)
                }

                ZStack(alignment: .topLeading) {
                    TextEditor(text: $draft)
                        .font(PipiTypography.secondary)
                        .focused($isEditorFocused)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 110)
                        .padding(PipiSpacing.small)

                    if draft.isEmpty {
                        Text("输入对该行代码的修改建议，提交时将按文件与行号结构化发送…")
                            .font(PipiTypography.secondary)
                            .foregroundStyle(PipiColor.textSecondary.opacity(0.6))
                            .padding(.horizontal, PipiSpacing.medium)
                            .padding(.vertical, PipiSpacing.medium + 2)
                            .allowsHitTesting(false)
                    }
                }
                .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                        .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
                )

                HStack(spacing: PipiSpacing.medium) {
                    if !initialComment.isEmpty {
                        Button("删除", role: .destructive) {
                            onDelete()
                            dismiss()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                    }

                    Button {
                        onSave(draft)
                        dismiss()
                    } label: {
                        Text("保存评论")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .tint(PipiColor.accent)
                }

                Spacer(minLength: 0)
            }
            .padding(PipiSpacing.large)
            .navigationTitle("行级评论")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium])
        .onAppear {
            draft = initialComment
            isEditorFocused = true
        }
    }

    private var lineAccentColor: Color {
        switch anchor.kind {
        case .add:
            return PipiColor.semanticSuccess
        case .del:
            return PipiColor.semanticDanger
        case .context:
            return PipiColor.semanticPending
        }
    }
}

/// 提交 Diff 审阅评论与总评确认半屏 Sheet（视觉对齐 `DenyReviewSheet`）。
struct SubmitDiffReviewSheet: View {
    @Environment(\.dismiss) private var dismiss

    let commentCount: Int
    let isSessionRunning: Bool
    let isSubmitting: Bool
    @Binding var summary: String
    @Binding var runningSendMode: RunningSendMode
    let onSubmit: () -> Void

    private var canSubmit: Bool {
        let hasSummary = !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return !isSubmitting && (hasSummary || commentCount > 0)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: PipiSpacing.large) {
                HStack(spacing: PipiSpacing.small) {
                    Label("\(commentCount) 条行级评论", systemImage: "text.bubble")
                        .font(PipiTypography.caption.weight(.semibold))
                        .foregroundStyle(PipiColor.semanticPending)

                    Spacer()

                    if isSessionRunning {
                        runningModeSwitcher
                    }
                }

                VStack(alignment: .leading, spacing: PipiSpacing.small) {
                    Text(commentCount > 0 ? "补充总评（可选）" : "审阅修改意见（必填）")
                        .font(PipiTypography.secondary.weight(.semibold))
                        .foregroundStyle(PipiColor.textPrimary)

                    TextField("例如：请补齐错误处理并运行相关单元测试", text: $summary, axis: .vertical)
                        .lineLimit(3 ... 6)
                        .font(PipiTypography.secondary)
                        .padding(PipiSpacing.medium)
                        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                                .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
                        )
                }

                Button {
                    onSubmit()
                } label: {
                    Group {
                        if isSubmitting {
                            ProgressView()
                        } else {
                            Text("发送审阅意见给 Agent")
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .tint(PipiColor.semanticPending)
                .disabled(!canSubmit)

                Spacer(minLength: 0)
            }
            .padding(PipiSpacing.large)
            .navigationTitle("提交 Diff 评论")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var runningModeSwitcher: some View {
        HStack(spacing: 4) {
            modePill(.steer, label: "立即插话", activeColor: PipiColor.semanticPending)
            modePill(.followUp, label: "排队追问", activeColor: PipiColor.accent)
        }
        .padding(3)
        .background(PipiColor.bgSurface, in: Capsule())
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
    }
}
