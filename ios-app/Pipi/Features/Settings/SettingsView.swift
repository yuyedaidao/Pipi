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
    @State private var confirmClear = false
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
        }
    }

    // MARK: - 3. 通知与锁屏提醒（APNs）

    private var notificationsSection: some View {
        Section {
            LabeledContent("推送通道状态", value: "将于 M1-10 启用 APNs")
            Text("锁屏通知仅携带主机名、项目名与事件类型，绝不经推送网关传输代码或计划正文；点击通知解锁后直达原生审阅页。")
                .font(PipiTypography.caption)
                .foregroundStyle(PipiColor.textSecondary)
        } header: {
            Text("通知与锁屏提醒")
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
            Button(role: .destructive) {
                confirmClear = true
            } label: {
                LabeledContent("清空离线草稿", value: "\(appStore.drafts.count) 条")
            }
            .disabled(appStore.drafts.isEmpty)
            .confirmationDialog("清空所有主机的本机草稿？", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("清空草稿", role: .destructive) { Task { await appStore.clearDrafts() } }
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

    private var appLockBinding: Binding<Bool> {
        Binding(
            get: { appStore.preferences.appLockEnabled },
            set: { value in appStore.updatePreferences { $0.appLockEnabled = value } }
        )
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
