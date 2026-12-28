import PipiNetwork
import PipiProtocol
import PipiStorage
import SwiftUI
import UIKit

/// 独立二级页：应用设置（严格对齐 `docs/ios-design.md §2.6` 6 大极简分组）。
struct SettingsView: View {
    @Environment(AppStore.self) private var appStore

    @State private var activeInfoSheet: SettingsInfoSheetKind?
    @State private var isEditingDeviceName = false
    @State private var deviceNameDraft = ""
    @State private var isConfirmingClearDrafts = false
    @State private var copiedFeedback = false

    var body: some View {
        List {
            appearanceSection
            reviewAndInteractionSection
            notificationsSection
            securityAndDataSection
            diagnosticsSection
            aboutSection
        }
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $activeInfoSheet) { kind in
            SettingsInfoSheet(kind: kind)
        }
        .alert("修改本机设备名", isPresented: $isEditingDeviceName) {
            TextField("设备名称", text: $deviceNameDraft)
            Button("取消", role: .cancel) {}
            Button("保存") {
                let trimmed = deviceNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    appStore.updatePreferences { $0.deviceName = String(trimmed.prefix(64)) }
                }
            }
        }
        .confirmationDialog(
            "清空全部本地草稿？",
            isPresented: $isConfirmingClearDrafts,
            titleVisibility: .visible
        ) {
            Button("清空 \(appStore.draftSummary.count) 条草稿", role: .destructive) {
                Task { await appStore.clearAllDrafts() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除所有主机与会话尚未发送的本地暂存草稿，此操作不可恢复。")
        }
        .sensoryFeedback(.selection, trigger: copiedFeedback)
    }

    // MARK: - 1. 外观与阅读

    private var appearanceSection: some View {
        Section("外观与阅读") {
            Picker("外观模式", selection: appearanceBinding) {
                ForEach(AppearancePreference.allCases) { option in
                    Text(option.displayName).tag(option)
                }
            }

            Toggle("代码块自动换行", isOn: wrapCodeLinesBinding)

            Toggle("触觉反馈", isOn: hapticsBinding)
        }
    }

    // MARK: - 2. 审批与交互习惯

    private var reviewAndInteractionSection: some View {
        Section("审批与交互习惯") {
            Toggle("「批准执行」二次确认", isOn: confirmApproveBinding)

            Picker("工具调用卡片", selection: toolCardDefaultBinding) {
                ForEach(ToolCardDefaultState.allCases) { state in
                    Text(state.displayName).tag(state)
                }
            }

            Toggle(isOn: defaultPlanOnlyBinding) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("新建任务默认 Plan-Only")
                    Text("外出派活防误改代码，仅读取分析并输出计划")
                        .font(PipiTypography.caption)
                        .foregroundStyle(PipiColor.textSecondary)
                }
            }

            Picker("代码审阅反馈默认发送方式", selection: runningSendModeBinding) {
                ForEach(RunningSendMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
        }
    }

    // MARK: - 3. 通知与锁屏提醒（APNs）

    private var notificationsSection: some View {
        Section {
            APNsStatusSummaryRow(
                state: appStore.apnsState,
                environmentName: AppStore.currentAPNsEnvironmentDisplayName,
                onReRegister: {
                    Task { await appStore.reRegisterAPNs() }
                }
            )

            Toggle("Plan 待审批（含独立审批）", isOn: notifyPlanReviewBinding)
            Toggle("阻塞型 UI 确认弹窗", isOn: notifyUIRequestBinding)
            Toggle("长任务完成与异常报错", isOn: notifyTaskDoneBinding)
        } header: {
            Text("通知与锁屏提醒（APNs）")
        }
    }

    // MARK: - 4. 安全、设备与本地数据

    private var securityAndDataSection: some View {
        Section("安全、设备与本地数据") {
            Button {
                deviceNameDraft = appStore.preferences.deviceName
                isEditingDeviceName = true
            } label: {
                HStack {
                    Text("本机设备名")
                        .foregroundStyle(PipiColor.textPrimary)
                    Spacer()
                    Text(appStore.preferences.deviceName)
                        .foregroundStyle(PipiColor.textSecondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(PipiColor.textSecondary)
                }
            }

            LabeledContent("设备指纹") {
                Text(String(appStore.deviceId.prefix(12)))
                    .font(PipiTypography.codeBlock)
                    .foregroundStyle(PipiColor.textSecondary)
            }

            LabeledContent("密钥硬件隔离") {
                Text("仅本机 Keychain · 不进 iCloud")
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.semanticSuccess)
            }

            Toggle("Face ID 应用锁", isOn: appLockBinding)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("本地离线草稿")
                        .foregroundStyle(PipiColor.textPrimary)
                    Text(
                        appStore.draftSummary.isEmpty
                            ? "暂无未发送草稿"
                            : "\(appStore.draftSummary.count) 条草稿 · \(appStore.draftSummary.formattedSize)"
                    )
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.textSecondary)
                }
                Spacer()
                Button(appStore.draftSummary.isEmpty ? "已空" : "清空", role: .destructive) {
                    isConfirmingClearDrafts = true
                }
                .font(PipiTypography.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .disabled(appStore.draftSummary.isEmpty)
            }
        }
    }

    // MARK: - 5. 连接与诊断

    private var diagnosticsSection: some View {
        Section("连接与诊断") {
            Button {
                Task { await appStore.runRelayDiagnostics() }
            } label: {
                HStack {
                    Text("中继连通性自检（iOS Doctor）")
                        .foregroundStyle(PipiColor.textPrimary)
                    Spacer()
                    if appStore.isRunningHealthCheck {
                        ProgressView()
                    } else if let result = appStore.latestHealthCheck {
                        Text("\(result.rttMs) ms")
                            .font(PipiTypography.codeBlock)
                            .foregroundStyle(result.health.isOK ? PipiColor.semanticSuccess : PipiColor.semanticDanger)
                    } else {
                        Text("开始检测")
                            .font(PipiTypography.caption)
                            .foregroundStyle(PipiColor.accent)
                    }
                }
            }
            .disabled(appStore.isRunningHealthCheck)

            Button {
                UIPasteboard.general.string = appStore.buildRedactedDiagnosticsSummary()
                if appStore.preferences.hapticsEnabled {
                    copiedFeedback.toggle()
                }
            } label: {
                HStack {
                    Text("复制脱敏诊断摘要")
                        .foregroundStyle(PipiColor.textPrimary)
                    Spacer()
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(PipiColor.textSecondary)
                }
            }
        }
    }

    // MARK: - 6. 关于（极简三行等高列表，docs/ios-design.md §2.6）

    private var aboutSection: some View {
        Section("关于") {
            Button {
                activeInfoSheet = .about
            } label: {
                HStack {
                    Text("Pipi")
                        .foregroundStyle(PipiColor.textPrimary)
                    Spacer()
                    Text(appVersionDisplay)
                        .foregroundStyle(PipiColor.textSecondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(PipiColor.textSecondary)
                }
            }

            Button {
                activeInfoSheet = .feedback
            } label: {
                HStack {
                    Text("问题反馈与建议")
                        .foregroundStyle(PipiColor.textPrimary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(PipiColor.textSecondary)
                }
            }

            Button {
                activeInfoSheet = .privacy
            } label: {
                HStack {
                    Text("隐私政策")
                        .foregroundStyle(PipiColor.textPrimary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(PipiColor.textSecondary)
                }
            }
        }
    }

    private var appVersionDisplay: String {
        let shortVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(shortVersion) (\(buildNumber))"
    }

    // MARK: - Bindings

    private var appearanceBinding: Binding<AppearancePreference> {
        Binding(
            get: { appStore.preferences.appearance },
            set: { value in appStore.updatePreferences { $0.appearance = value } }
        )
    }

    private var wrapCodeLinesBinding: Binding<Bool> {
        Binding(
            get: { appStore.preferences.wrapCodeLines },
            set: { value in appStore.updatePreferences { $0.wrapCodeLines = value } }
        )
    }

    private var hapticsBinding: Binding<Bool> {
        Binding(
            get: { appStore.preferences.hapticsEnabled },
            set: { value in appStore.updatePreferences { $0.hapticsEnabled = value } }
        )
    }

    private var confirmApproveBinding: Binding<Bool> {
        Binding(
            get: { appStore.preferences.confirmBeforeApprove },
            set: { value in appStore.updatePreferences { $0.confirmBeforeApprove = value } }
        )
    }

    private var toolCardDefaultBinding: Binding<ToolCardDefaultState> {
        Binding(
            get: { appStore.preferences.toolCardDefaultState },
            set: { value in appStore.updatePreferences { $0.toolCardDefaultState = value } }
        )
    }

    private var defaultPlanOnlyBinding: Binding<Bool> {
        Binding(
            get: { appStore.preferences.defaultPlanOnly },
            set: { value in appStore.updatePreferences { $0.defaultPlanOnly = value } }
        )
    }

    private var runningSendModeBinding: Binding<RunningSendMode> {
        Binding(
            get: { appStore.preferences.runningSendMode },
            set: { value in appStore.updatePreferences { $0.runningSendMode = value } }
        )
    }

    private var appLockBinding: Binding<Bool> {
        Binding(
            get: { appStore.preferences.appLockEnabled },
            set: { value in appStore.updatePreferences { $0.appLockEnabled = value } }
        )
    }

    private var notifyPlanReviewBinding: Binding<Bool> {
        Binding(
            get: { appStore.preferences.notifyPlanReview },
            set: { value in appStore.updatePreferences { $0.notifyPlanReview = value } }
        )
    }

    private var notifyUIRequestBinding: Binding<Bool> {
        Binding(
            get: { appStore.preferences.notifyUIRequest },
            set: { value in appStore.updatePreferences { $0.notifyUIRequest = value } }
        )
    }

    private var notifyTaskDoneBinding: Binding<Bool> {
        Binding(
            get: { appStore.preferences.notifyTaskDone },
            set: { value in appStore.updatePreferences { $0.notifyTaskDone = value } }
        )
    }
}

/// 设置页第 3 分组 APNs 状态与重新注册行。
private struct APNsStatusSummaryRow: View {
    let state: APNsRegistrationState
    let environmentName: String
    let onReRegister: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.small) {
            HStack {
                Label {
                    Text(state.statusLabel)
                        .font(PipiTypography.secondary.weight(.semibold))
                        .foregroundStyle(PipiColor.textPrimary)
                } icon: {
                    Image(systemName: statusIconName)
                        .foregroundStyle(statusColor)
                }
                Spacer()
                Text(environmentName)
                    .font(.caption.monospaced().weight(.medium))
                    .foregroundStyle(statusColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(statusColor.opacity(0.14), in: .rect(cornerRadius: 6, style: .continuous))
            }

            HStack {
                Text(syncSubtitle)
                    .font(PipiTypography.caption)
                    .foregroundStyle(PipiColor.textSecondary)
                Spacer()
                if state == .permissionDenied {
                    Button("系统设置") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .font(PipiTypography.caption.weight(.semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(PipiColor.accent)
                } else {
                    Button("重新注册", action: onReRegister)
                        .font(PipiTypography.caption.weight(.semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(PipiColor.accent)
                        .disabled(isRegistering)
                }
            }

            Text("隐私边界：锁屏推送仅含脱敏主机/项目名与事件类型，代码与 Plan 正文永不离开 E2EE。")
                .font(PipiTypography.caption)
                .foregroundStyle(PipiColor.textSecondary)
                .lineSpacing(3)
        }
        .padding(.vertical, 2)
    }

    private var isRegistering: Bool {
        state == .requestingPermission || state == .registeringWithRelay
    }

    private var statusIconName: String {
        switch state {
        case .registered:
            return "bell.badge.fill"
        case .permissionDenied, .failed:
            return "bell.slash.fill"
        case .idle, .requestingPermission, .registeringWithRelay:
            return "bell"
        }
    }

    private var statusColor: Color {
        switch state {
        case .registered:
            return PipiColor.semanticSuccess
        case .permissionDenied, .failed:
            return PipiColor.semanticDanger
        case .idle, .requestingPermission, .registeringWithRelay:
            return PipiColor.semanticPending
        }
    }

    private var syncSubtitle: String {
        switch state {
        case let .registered(hostCount, syncedAt):
            let rel = syncedAt.formatted(.relative(presentation: .named))
            return hostCount > 0 ? "最近上报：\(rel)（\(hostCount) 台主机）" : "已获取设备令牌，配对主机后自动上报"
        case let .failed(message):
            return message
        case .permissionDenied:
            return "请在系统设置中开启通知权限"
        case .requestingPermission, .registeringWithRelay:
            return "正在与 Apple / 中继同步…"
        case .idle:
            return "尚未同步到中继"
        }
    }
}

#Preview("应用设置（浅色）") {
    NavigationStack {
        SettingsView()
    }
    .environment(AppStore.preview(withSampleHosts: true))
    .preferredColorScheme(.light)
}

#Preview("应用设置（深色）") {
    NavigationStack {
        SettingsView()
    }
    .environment(AppStore.preview(withSampleHosts: true))
    .preferredColorScheme(.dark)
}
