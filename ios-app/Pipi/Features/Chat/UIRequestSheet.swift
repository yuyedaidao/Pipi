import PipiProtocol
import PipiRuntime
import PipiStorage
import SwiftUI

/// 阻塞型 `session.ui_request` 原生交互弹窗（防远程死锁，`PROTOCOL.md §3.3 C`）。
///
/// 完整覆盖 `confirm` / `select` / `input` 三类交互，严格绑定原始 `(hostId, sessionId, requestId)`，
/// 支持显式取消（`cancelled: true`）、稍后处理与本地超时检测。
struct UIRequestSheet: View {
    @Environment(AppStore.self) private var appStore

    let item: PendingUIRequestItem
    let onDefer: () -> Void
    let onResolved: () -> Void

    @State private var selectedOptionId = ""
    @State private var inputDraft = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?
    @State private var feedbackTrigger = 0

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let nowMs = Int64(context.date.timeIntervalSince1970 * 1000)
            let isExpired = item.isExpired(at: nowMs)
            let remainingSec = item.remainingSeconds(at: nowMs)

            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: PipiSpacing.large) {
                        headerMeta(remainingSeconds: remainingSec, isExpired: isExpired)

                        if !item.request.title.isEmpty {
                            Text(item.request.title)
                                .font(PipiTypography.heading2)
                                .foregroundStyle(PipiColor.textPrimary)
                        }

                        if !item.request.message.isEmpty {
                            requestMessageView(item.request.message)
                        }

                        interactionBody(isExpired: isExpired)

                        if let errorMessage {
                            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                                .font(PipiTypography.caption)
                                .foregroundStyle(PipiColor.semanticDanger)
                        }

                        if isExpired {
                            Label(
                                PipiErrorCode.uiRequestExpired.localizedRecoveryHint,
                                systemImage: "clock.badge.exclamationmark"
                            )
                            .font(PipiTypography.caption)
                            .foregroundStyle(PipiColor.semanticPending)
                        }
                    }
                    .padding(PipiSpacing.large)
                }
                .navigationTitle("阻塞确认交互")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("稍后", action: onDefer)
                            .disabled(isSubmitting)
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("取消请求", role: .destructive) {
                            submitResponse(cancelled: true, value: .null)
                        }
                        .disabled(isSubmitting || isExpired)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            initializeDrafts()
        }
        .sensoryFeedback(.success, trigger: feedbackTrigger)
    }

    private func headerMeta(remainingSeconds: Int?, isExpired: Bool) -> some View {
        HStack(spacing: PipiSpacing.small) {
            Text(kindLabel)
                .font(PipiTypography.caption.weight(.semibold))
                .foregroundStyle(PipiColor.semanticPending)
                .padding(.horizontal, PipiSpacing.small)
                .padding(.vertical, 3)
                .background(
                    PipiColor.semanticPending.opacity(0.14),
                    in: .rect(cornerRadius: PipiRadius.badge, style: .continuous)
                )

            Text("\(item.hostName) · \(item.projectName)")
                .font(PipiTypography.codeBlock)
                .foregroundStyle(PipiColor.textSecondary)
                .lineLimit(1)

            Spacer()

            if isExpired {
                Text("已超时")
                    .font(PipiTypography.caption.weight(.semibold))
                    .foregroundStyle(PipiColor.semanticDanger)
            } else if let remainingSeconds {
                Text("剩余 \(remainingSeconds)s")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(PipiColor.textSecondary)
            }
        }
    }

    @ViewBuilder
    private func interactionBody(isExpired: Bool) -> some View {
        switch item.request.kind {
        case "confirm":
            confirmControls(isExpired: isExpired)
        case "select":
            selectControls(isExpired: isExpired)
        default:
            inputControls(isExpired: isExpired)
        }
    }

    private func confirmControls(isExpired: Bool) -> some View {
        HStack(spacing: PipiSpacing.medium) {
            Button {
                submitResponse(cancelled: false, value: .bool(false))
            } label: {
                Text("拒绝")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .buttonBorderShape(.capsule)
            .disabled(isSubmitting || isExpired)

            Button {
                submitResponse(cancelled: false, value: .bool(true))
            } label: {
                Text("确认执行")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .buttonBorderShape(.capsule)
            .tint(PipiColor.accent)
            .disabled(isSubmitting || isExpired)
        }
        .padding(.top, PipiSpacing.small)
    }

    private func selectControls(isExpired: Bool) -> some View {
        VStack(alignment: .leading, spacing: PipiSpacing.medium) {
            VStack(spacing: PipiSpacing.small) {
                ForEach(item.request.options) { option in
                    let isSelected = selectedOptionId == option.id
                    Button {
                        selectedOptionId = option.id
                    } label: {
                        HStack(alignment: .top, spacing: PipiSpacing.medium) {
                            Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(isSelected ? PipiColor.accent : PipiColor.textSecondary)
                                .padding(.top, 2)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.label)
                                    .font(PipiTypography.secondary.weight(.semibold))
                                    .foregroundStyle(PipiColor.textPrimary)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                if let desc = option.description, !desc.isEmpty {
                                    Text(desc)
                                        .font(PipiTypography.caption)
                                        .foregroundStyle(PipiColor.textSecondary)
                                        .multilineTextAlignment(.leading)
                                }
                            }
                            Spacer()
                        }
                        .padding(PipiSpacing.medium)
                        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                                .strokeBorder(
                                    isSelected ? PipiColor.accent : PipiColor.borderSubtle,
                                    lineWidth: isSelected ? 1.5 : 0.5
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(isSubmitting || isExpired)
                }
            }

            Button {
                submitResponse(cancelled: false, value: .string(selectedOptionId))
            } label: {
                Text(isSubmitting ? "正在提交…" : "提交选择")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .buttonBorderShape(.capsule)
            .tint(PipiColor.accent)
            .disabled(isSubmitting || isExpired || selectedOptionId.isEmpty)
        }
    }

    private func inputControls(isExpired: Bool) -> some View {
        VStack(alignment: .leading, spacing: PipiSpacing.medium) {
            TextField("请输入回复内容…", text: $inputDraft, axis: .vertical)
                .lineLimit(3 ... 6)
                .padding(PipiSpacing.medium)
                .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                        .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
                )
                .disabled(isSubmitting || isExpired)

            Button {
                submitResponse(cancelled: false, value: .string(inputDraft))
            } label: {
                Text(isSubmitting ? "正在提交…" : "提交回复")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .buttonBorderShape(.capsule)
            .tint(PipiColor.accent)
            .disabled(isSubmitting || isExpired)
        }
    }

    private var kindLabel: String {
        switch item.request.kind {
        case "confirm":
            return "确认弹窗"
        case "select":
            return "单选确认"
        default:
            return "文本输入"
        }
    }

    @ViewBuilder
    private func requestMessageView(_ message: String) -> some View {
        if message.contains("\n") {
            ScrollView(.horizontal, showsIndicators: false) {
                Text(message)
                    .font(PipiTypography.codeBlock)
                    .foregroundStyle(PipiColor.textPrimary)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(PipiSpacing.medium)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                    .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
            )
        } else {
            Text(message)
                .font(PipiTypography.secondary)
                .foregroundStyle(PipiColor.textSecondary)
                .lineSpacing(4)
                .textSelection(.enabled)
        }
    }

    private func initializeDrafts() {
        if let defaultString = item.request.defaultValue?.stringValue {
            inputDraft = defaultString
            if item.request.options.contains(where: { $0.id == defaultString }) {
                selectedOptionId = defaultString
            }
        }
        if selectedOptionId.isEmpty, let first = item.request.options.first {
            selectedOptionId = first.id
        }
    }

    private func submitResponse(cancelled: Bool, value: JSONValue) {
        guard !isSubmitting else { return }
        isSubmitting = true
        errorMessage = nil
        Task {
            do {
                try await appStore.respondToUIRequest(item, cancelled: cancelled, value: value)
                if appStore.preferences.hapticsEnabled {
                    feedbackTrigger += 1
                }
                isSubmitting = false
                onResolved()
            } catch let WorkspaceCoordinatorError.protocolError(code, _) where code == .uiRequestExpired {
                isSubmitting = false
                onResolved()
            } catch WorkspaceCoordinatorError.uiRequestExpired {
                isSubmitting = false
                onResolved()
            } catch {
                isSubmitting = false
                errorMessage = error.localizedDescription
            }
        }
    }
}

#Preview("阻塞确认弹窗 - Confirm") {
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    let item = PendingUIRequestItem(
        hostId: "host-1",
        hostName: "MacBook-Pro",
        sessionId: "sess-1",
        projectName: "Pipi",
        request: SessionUIRequestPayload(
            requestId: "ui_01",
            kind: "confirm",
            title: "确认执行数据库迁移",
            message: "将对本地 SQLite 执行 0012_refresh_grace.sql，在手机回复前远程会话将保持等待。",
            options: [],
            defaultValue: nil,
            timeoutMs: 300_000
        ),
        receivedAtMs: nowMs
    )
    UIRequestSheet(item: item, onDefer: {}, onResolved: {})
        .environment(AppStore.preview(withSampleHosts: true))
}
