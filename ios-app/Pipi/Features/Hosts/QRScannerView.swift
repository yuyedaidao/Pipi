import PipiProtocol
import SwiftUI
import UIKit
import Vision
import VisionKit

/// 扫码配对页面：原生 `VisionKit` `DataScannerViewController` 相机扫码 + 底部「粘贴配对链接 / JSON」手动兜底入口。
struct QRScannerView: View {
    @Environment(\.dismiss) private var dismiss

    let onDecoded: (PairingRequest) -> Void

    @State private var isShowingManualInput = false
    @State private var manualText = ""
    @State private var parseErrorMessage: String?
    @State private var cameraErrorMessage: String?
    @State private var scannerID = UUID()
    @State private var manualErrorMessage: String?
    @State private var manualPairing: PairingRequest?

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                cameraContentLayer
                    .ignoresSafeArea(edges: .bottom)

                bottomManualOverlay
            }
            .navigationTitle("扫描配对二维码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .sheet(isPresented: $isShowingManualInput, onDismiss: {
                if let manualPairing { onDecoded(manualPairing) }
                manualPairing = nil
                manualErrorMessage = nil
                scannerID = UUID()
            }) {
                manualInputSheet
            }
            .alert("二维码无法识别", isPresented: parseErrorBinding) {
                Button("重新扫描", role: .cancel) {
                    scannerID = UUID()
                }
            } message: {
                Text(parseErrorMessage ?? "")
            }
        }
    }

    @ViewBuilder
    private var cameraContentLayer: some View {
        if let cameraErrorMessage {
            ContentUnavailableView("无法启动相机扫码", systemImage: "camera.viewfinder", description: Text(cameraErrorMessage))
        } else if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
            if !isShowingManualInput {
                QRDataScannerRepresentable { rawValue in
                    do {
                        let payload = try PipiDeepLink.parsePairingInput(rawValue)
                        onDecoded(PairingRequest(payload: payload, source: .camera))
                    } catch {
                        parseErrorMessage = error.localizedDescription
                    }
                } onError: { message in
                    cameraErrorMessage = message
                }
                .id(scannerID)
            }
        } else {
            ContentUnavailableView(
                "当前设备不支持实时相机扫码",
                systemImage: "camera.viewfinder",
                description: Text("在模拟器或未授权相机时，可直接点击下方按钮粘贴电脑端输出的 pipi://p/... 配对链接或 JSON。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var bottomManualOverlay: some View {
        VStack(spacing: PipiSpacing.small) {
            Text("请对准 /pipi pair 或 pipid pair 生成的二维码")
                .font(PipiTypography.caption)
                .foregroundStyle(PipiColor.textSecondary)
                .padding(.horizontal, PipiSpacing.medium)
                .padding(.vertical, 6)
                .pipiGlass(in: Capsule(), interactive: false)

            Button {
                isShowingManualInput = true
            } label: {
                Label("粘贴配对链接或 JSON", systemImage: "doc.on.clipboard")
            }
            .buttonStyle(.glass)
            .controlSize(.large)
            .buttonBorderShape(.capsule)
        }
        .padding(.bottom, PipiSpacing.xLarge)
    }

    private var manualInputSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: PipiSpacing.medium) {
                Text("粘贴 `pipi://p/...`、`pipi://pair?data=...` 或 JSON")
                    .font(PipiTypography.secondary)
                    .foregroundStyle(PipiColor.textSecondary)

                TextEditor(text: $manualText)
                    .font(PipiTypography.codeBlock)
                    .frame(minHeight: 160)
                    .padding(PipiSpacing.small)
                    .background(PipiColor.bgSurface, in: .rect(cornerRadius: PipiRadius.codeBlock, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: PipiRadius.codeBlock, style: .continuous)
                            .strokeBorder(PipiColor.borderSubtle, lineWidth: 0.5)
                    )

                HStack {
                    Button {
                        if let pasteboard = UIPasteboard.general.string {
                            manualText = pasteboard
                        }
                    } label: {
                        Label("从剪贴板粘贴", systemImage: "doc.on.clipboard")
                    }
                    .buttonStyle(.bordered)

                    Spacer()

                    Button("解析并继续") {
                        do {
                            let payload = try PipiDeepLink.parsePairingInput(manualText)
                            manualPairing = PairingRequest(payload: payload, source: .manual)
                            isShowingManualInput = false
                        } catch {
                            manualErrorMessage = error.localizedDescription
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(PipiColor.accent)
                    .disabled(manualText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let manualErrorMessage {
                    Text(manualErrorMessage)
                        .foregroundStyle(PipiColor.semanticDanger)
                }
                Spacer()
            }
            .padding(PipiSpacing.large)
            .navigationTitle("手动输入配对信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { isShowingManualInput = false }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var parseErrorBinding: Binding<Bool> {
        Binding(
            get: { parseErrorMessage != nil },
            set: {
                if !$0 {
                    parseErrorMessage = nil
                }
            }
        )
    }
}

/// `VisionKit` `DataScannerViewController` 的最小 SwiftUI 桥接封装（严格 `@MainActor` 隔离）。
@MainActor
private struct QRDataScannerRepresentable: UIViewControllerRepresentable {
    let onScanQR: (String) -> Void
    let onError: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onScanQR: onScanQR)
    }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let controller = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: true
        )
        controller.delegate = context.coordinator
        do {
            try controller.startScanning()
        } catch {
            let message = error.localizedDescription
            Task { @MainActor in onError(message) }
        }
        return controller
    }

    func updateUIViewController(_: DataScannerViewController, context _: Context) {}

    static func dismantleUIViewController(_ uiViewController: DataScannerViewController, coordinator _: Coordinator) {
        uiViewController.stopScanning()
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let onScanQR: (String) -> Void
        private var hasDelivered = false

        init(onScanQR: @escaping (String) -> Void) {
            self.onScanQR = onScanQR
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            didAdd addedItems: [RecognizedItem],
            allItems _: [RecognizedItem]
        ) {
            guard !hasDelivered else { return }
            for item in addedItems {
                guard case .barcode(let barcode) = item, let payload = barcode.payloadStringValue, !payload.isEmpty
                else { continue }
                hasDelivered = true
                dataScanner.stopScanning()
                onScanQR(payload)
                return
            }
        }
    }
}

#Preview("扫码配对（模拟降级态）") {
    QRScannerView { _ in }
}
