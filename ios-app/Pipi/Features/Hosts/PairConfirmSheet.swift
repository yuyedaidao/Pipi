import PipiNetwork
import PipiProtocol
import PipiStorage
import SwiftUI

struct PairingRequest: Identifiable {
    enum Source: String {
        case camera = "相机扫码"
        case manual = "手动输入"
        case externalLink = "外部链接"
    }

    let id = UUID()
    let payload: QRPairingPayload
    let source: Source
}

/// 扫码或 `pipi://pair?data=...` 后的端到端加密配对确认浮窗。
struct PairConfirmSheet: View {
    @Environment(AppStore.self) private var appStore

    let request: PairingRequest
    let onDismiss: () -> Void

    @State private var isSubmitting = false
    @State private var errorMessage: String?
    @State private var pairingSuccessTrigger = false

    private var payload: QRPairingPayload { request.payload }

    private var relayValidationError: String? {
        do {
            guard let relayURL = payload.relayUrl else { return "当前仅支持通过 HTTPS 中继配对。" }
            _ = try RelayEndpointBuilder.webSocketURL(base: relayURL)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
              VStack(alignment: .leading, spacing: PipiSpacing.large) {
                hostSummaryCard

                if let errorMessage = errorMessage ?? relayValidationError {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(PipiTypography.caption)
                        .foregroundStyle(PipiColor.semanticDanger)
                        .padding(PipiSpacing.medium)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            PipiColor.semanticDanger.opacity(0.1),
                            in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                        )
                }

                Spacer()

                Button {
                    submitPairing()
                } label: {
                    HStack(spacing: PipiSpacing.small) {
                        if isSubmitting {
                            ProgressView()
                                .tint(.white)
                        }
                        Text(isSubmitting ? "正在协商 E2EE 密钥..." : "确认并完成 E2EE 配对")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .buttonBorderShape(.capsule)
                .tint(PipiColor.accent)
                .disabled(isSubmitting || payload.isExpired() || relayValidationError != nil)
              }
              .padding(PipiSpacing.large)
            }
            .navigationTitle("确认配对主机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onDismiss)
                        .disabled(isSubmitting)
                }
            }
            .sensoryFeedback(.success, trigger: pairingSuccessTrigger)
        }
        .presentationDetents([.medium])
    }

    private var hostSummaryCard: some View {
        VStack(alignment: .leading, spacing: PipiSpacing.medium) {
            HStack(spacing: PipiSpacing.medium) {
                Image(systemName: payload.hostOS == .darwin ? "laptopcomputer" : "server.rack")
                    .font(.title2)
                    .foregroundStyle(PipiColor.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(payload.hostName)
                        .font(PipiTypography.heading2)
                        .foregroundStyle(PipiColor.textPrimary)
                    Text(payload.hostOS == .darwin ? "macOS 宿主机" : "Linux 宿主机")
                        .font(PipiTypography.caption)
                        .foregroundStyle(PipiColor.textSecondary)
                }
            }

            Divider()

            detailRow(label: "来源", value: request.source.rawValue)
            detailRow(label: "中继服务", value: payload.relayUrl ?? "未提供")
            Text("主机公钥（完整）")
                .font(PipiTypography.caption)
            Text(verbatim: groupedHostPublicKey)
                .font(PipiTypography.codeBlock)
                .textSelection(.enabled)
            Text("请与电脑端可信的配对信息核对中继地址和完整公钥。仅凭主机名无法确认身份；不确定来源时请取消并直接扫描电脑上的二维码。")
                .font(PipiTypography.caption)
                .foregroundStyle(PipiColor.textSecondary)
            detailRow(
                label: "配对有效期",
                value: payload.isExpired() ? "已过期（请重新运行 pipid pair）" : formattedExpiry
            )
        }
        .padding(PipiSpacing.large)
        .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PipiRadius.card, style: .continuous)
                .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
        )
    }

    private func detailRow(label: String, value: String) -> some View {
        LabeledContent(label) {
            Text(value)
                .font(PipiTypography.codeBlock)
                .foregroundStyle(PipiColor.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private var groupedHostPublicKey: String {
        let characters = Array(payload.hostPubKey)
        return stride(from: 0, to: characters.count, by: 4).map { offset in
            String(characters[offset..<min(offset + 4, characters.count)])
        }.joined(separator: " ")
    }

    private var formattedExpiry: String {
        let expiry = Date(timeIntervalSince1970: Double(payload.expiresAt) / 1000.0)
        return expiry.formatted(date: .omitted, time: .shortened)
    }

    private func submitPairing() {
        isSubmitting = true
        errorMessage = nil
        Task {
            do {
                _ = try await appStore.completePairing(qrPayload: payload)
                if appStore.preferences.hapticsEnabled {
                    pairingSuccessTrigger.toggle()
                }
                isSubmitting = false
                onDismiss()
            } catch {
                errorMessage = error.localizedDescription
                isSubmitting = false
            }
        }
    }
}

#Preview("配对确认浮窗") {
    PairConfirmSheet(
        request: PairingRequest(payload: QRPairingPayload(
            hostId: "9a1f2b3c-1111-4222-8333-444455556666",
            hostName: "MacBook-Pro",
            hostOS: .darwin,
            relayUrl: "https://relay.pipi.example.com",
            directUrl: nil,
            hostPubKey: "hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo",
            pairCode: String(repeating: "a1", count: 32),
            expiresAt: Int64(Date().addingTimeInterval(300).timeIntervalSince1970 * 1000)
        ), source: .camera),
        onDismiss: {}
    )
    .environment(AppStore.preview())
}
