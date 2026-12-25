import PipiMarkdown
import SwiftUI

/// 段落批注编辑半屏 Sheet（对齐 `docs/pipi-ios-design-prototype.html`）。
struct PlanCommentSheet: View {
    @Environment(\.dismiss) private var dismiss

    let block: PlanBlock
    let initialComment: String
    let onSave: (String) -> Void
    let onDelete: () -> Void

    @State private var draft = ""
    @FocusState private var isEditorFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: PipiSpacing.large) {
                Text(block.plainText)
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.textSecondary)
                    .lineLimit(3)
                    .padding(.vertical, PipiSpacing.small)
                    .padding(.leading, PipiSpacing.medium)
                    .padding(.trailing, PipiSpacing.small)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(PipiColor.semanticPending)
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
                        Text("输入对该段落的修改意见，提交退回时将自动结构化附带…")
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
                        Text("保存批注")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .tint(PipiColor.accent)
                }

                Spacer(minLength: 0)
            }
            .padding(PipiSpacing.large)
            .navigationTitle("段落批注")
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
}

/// 批准执行防误触二次确认半屏 Sheet（联动 Settings「批准执行二次确认」开关，可附带 `note`）。
struct ApproveConfirmSheet: View {
    @Environment(\.dismiss) private var dismiss

    let hostName: String
    let isSubmitting: Bool
    @Binding var note: String
    let onConfirm: () -> Void

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: PipiSpacing.large) {
                Text("防误触确认（可在设置中关闭）")
                    .font(PipiTypography.caption.weight(.semibold))
                    .foregroundStyle(PipiColor.semanticSuccess)
                    .padding(.horizontal, PipiSpacing.small)
                    .padding(.vertical, 4)
                    .background(
                        PipiColor.semanticSuccess.opacity(0.14),
                        in: .rect(cornerRadius: PipiRadius.badge, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: PipiSpacing.small) {
                    Text("批准此计划并放行执行？")
                        .font(PipiTypography.heading2)
                        .foregroundStyle(PipiColor.textPrimary)

                    Text("放行后远程主机 \(hostName) 上的 Agent 将解除阻塞并按计划开始执行。")
                        .font(PipiTypography.secondary)
                        .foregroundStyle(PipiColor.textSecondary)
                        .lineSpacing(4)
                }

                TextField("可选：附带一句执行指导备注（note）…", text: $note)
                    .font(PipiTypography.secondary)
                    .padding(.horizontal, PipiSpacing.medium)
                    .padding(.vertical, PipiSpacing.medium)
                    .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                            .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
                    )

                HStack(spacing: PipiSpacing.medium) {
                    Button {
                        dismiss()
                    } label: {
                        Text("再看看")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    Button {
                        onConfirm()
                    } label: {
                        Group {
                            if isSubmitting {
                                ProgressView()
                            } else {
                                Text("确认批准执行")
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .tint(PipiColor.semanticSuccess)
                    .disabled(isSubmitting)
                }

                Spacer(minLength: 0)
            }
            .padding(PipiSpacing.large)
            .navigationTitle("批准执行")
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
}

/// 退回修改总评与提交确认 Sheet（附带已收集的段落批注与 `:::question` 回答）。
struct DenyReviewSheet: View {
    @Environment(\.dismiss) private var dismiss

    let commentCount: Int
    let answeredQuestionCount: Int
    let isSubmitting: Bool
    @Binding var summary: String
    let onSubmit: () -> Void

    private var canSubmit: Bool {
        let hasSummary = !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return !isSubmitting && (hasSummary || commentCount > 0 || answeredQuestionCount > 0)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: PipiSpacing.large) {
                HStack(spacing: PipiSpacing.small) {
                    Label("\(commentCount) 条段落批注", systemImage: "text.bubble")
                    Text("·")
                    Label("\(answeredQuestionCount) 项问题回答", systemImage: "checklist")
                }
                .font(PipiTypography.caption.weight(.semibold))
                .foregroundStyle(PipiColor.semanticPending)

                VStack(alignment: .leading, spacing: PipiSpacing.small) {
                    Text(commentCount > 0 || answeredQuestionCount > 0 ? "补充总评（可选）" : "退回修改说明（必填）")
                        .font(PipiTypography.secondary.weight(.semibold))
                        .foregroundStyle(PipiColor.textPrimary)

                    TextField("例如：请调整第 2 步并发策略并补充测试覆盖", text: $summary, axis: .vertical)
                        .lineLimit(3...6)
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
                            Text("提交退回修改")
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
            .navigationTitle("退回修改")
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
}
