import PipiProtocol
import SwiftUI
import UIKit

/// 设置页「关于」分组对应的 3 个原生详情 Sheet。
enum SettingsInfoSheetKind: String, Identifiable {
    case about
    case feedback
    case privacy

    var id: String {
        rawValue
    }
}

struct SettingsInfoSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppStore.self) private var appStore

    let kind: SettingsInfoSheetKind
    @State private var copiedEnvironment = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: PipiSpacing.large) {
                    switch kind {
                    case .about:
                        aboutContent
                    case .feedback:
                        feedbackContent
                    case .privacy:
                        privacyContent
                    }
                }
                .padding(PipiSpacing.large)
                .frame(maxWidth: PipiSpacing.maxReadableWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle(sheetTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sensoryFeedback(.selection, trigger: copiedEnvironment)
        }
        .presentationDetents([.medium, .large])
    }

    private var sheetTitle: String {
        switch kind {
        case .about: return "关于 Pipi"
        case .feedback: return "问题反馈与建议"
        case .privacy: return "隐私政策"
        }
    }

    private var aboutContent: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.medium) {
            infoCard {
                infoRow("应用名称", "Pipi")
                infoRow("版本号", "\(shortVersion) (\(buildNumber))")
                infoRow("Bundle ID", PipiProtocolConstants.bundleID)
                infoRow("通信协议", "Protocol v\(PipiProtocolConstants.protocolVersion)")
                infoRow("加密套件", "X25519 + HKDF-SHA256 + AES-256-GCM")
            }

            Button {
                UIPasteboard.general.string = appStore.buildRedactedDiagnosticsSummary()
                copiedEnvironment.toggle()
            } label: {
                Label("复制环境信息（已脱敏）", systemImage: "doc.on.doc")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(PipiColor.accent)
        }
    }

    private var feedbackContent: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.medium) {
            Text("遇到连接异常、审批交互问题或有功能建议时，可先复制脱敏诊断摘要，再前往项目 Issues 提交。")
                .font(PipiTypography.body)
                .foregroundStyle(PipiColor.textSecondary)
                .lineSpacing(5)

            Button {
                UIPasteboard.general.string = appStore.buildRedactedDiagnosticsSummary()
                copiedEnvironment.toggle()
            } label: {
                Label("复制脱敏反馈模板", systemImage: "doc.on.doc")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
    }

    private var privacyContent: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.medium) {
            privacyPoint(
                title: "端到端加密（零知识中继）",
                body: "所有提示词、代码输出、工具日志与 Plan 审阅内容仅在你的电脑与手机端之间加密传输，中继服务器无法解密或留存明文。"
            )
            privacyPoint(
                title: "脱敏锁屏推送",
                body: "APNs 推送仅传递主机名、项目名与事件类型，绝不经推送网关传输业务正文。"
            )
            privacyPoint(
                title: "硬件隔离密钥存储",
                body: "设备私钥、会话对称密钥、中继令牌与防重放 epoch 严格保存在本机 Keychain（AfterFirstUnlockThisDeviceOnly），绝不同步至 iCloud。"
            )
            privacyPoint(
                title: "零第三方埋点",
                body: "Pipi 不集成任何第三方统计、广告或行为追踪 SDK。"
            )
        }
    }

    private func privacyPoint(title: String, body: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(PipiTypography.heading3)
                .foregroundStyle(PipiColor.textPrimary)
            Text(body)
                .font(PipiTypography.secondary)
                .foregroundStyle(PipiColor.textSecondary)
                .lineSpacing(4)
        }
        .padding(PipiSpacing.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.card, style: .continuous))
    }

    private func infoCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: PipiSpacing.medium) {
            content()
        }
        .padding(PipiSpacing.large)
        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.card, style: .continuous))
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        LabeledContent(label) {
            Text(value)
                .font(PipiTypography.codeBlock)
                .foregroundStyle(PipiColor.textPrimary)
        }
    }

    private var shortVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
    }

    private var buildNumber: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
    }
}
