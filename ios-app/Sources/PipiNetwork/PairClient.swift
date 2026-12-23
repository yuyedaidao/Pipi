import Foundation
import OSLog
import PipiCrypto
import PipiProtocol
import PipiStorage

/// 执行 iOS 端 E2EE 扫码配对握手客户端（严格对齐 `PROTOCOL.md §2.2` 与 `relay/internal/pair/pair.go`）。
public struct PairClient: Sendable {
    private static let logger = Logger(subsystem: PipiProtocolConstants.bundleID, category: "PairClient")

    private let httpTransport: any HTTPTransport
    private let nowProvider: @Sendable () -> Date

    public init(
        httpTransport: any HTTPTransport = URLSessionHTTPTransport(),
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.httpTransport = httpTransport
        self.nowProvider = nowProvider
    }

    /// 向 `pipi-relay` 提交配对声明、等待宿主机验证 `proof` 放行，并在本机独立派生双向 E2EE 密钥写入 Keychain。
    public func claimPairing(
        qrPayload: QRPairingPayload,
        deviceName: String,
        hostStore: HostStore
    ) async throws -> PairedHostRecord {
        try qrPayload.validate()

        let now = nowProvider()
        if qrPayload.isExpired(at: now) {
            throw PipiNetworkError.pairingExpired
        }
        guard let relayUrl = qrPayload.relayUrl, !relayUrl.isEmpty else {
            throw PipiNetworkError.missingRelayURL
        }

        let deviceId = try await hostStore.loadOrCreateDeviceId()
        let keyPair = E2EEKeyPair()
        let request = try buildClaimHTTPRequest(
            qrPayload: qrPayload,
            relayUrl: relayUrl,
            deviceId: deviceId,
            deviceName: deviceName,
            keyPair: keyPair
        )

        Self.logger.info("submitting pair claim for host \(qrPayload.hostId, privacy: .private)")
        let claimResp = try await performClaimRequest(request, expectedHostId: qrPayload.hostId, expectedDeviceId: deviceId)

        let hostPubKey = try E2EEKeyDerivation.parsePublicKey(base64URL: qrPayload.hostPubKey)
        let sessionKeys = try E2EEKeyDerivation.deriveSessionKeys(
            localPrivateKey: keyPair.privateKey,
            peerPublicKey: hostPubKey,
            pairCode: qrPayload.pairCode
        )

        let pairedAtMs = Int64(now.timeIntervalSince1970 * 1000)
        let record = PairedHostRecord(
            hostId: qrPayload.hostId,
            hostName: qrPayload.hostName,
            hostOS: qrPayload.hostOS,
            relayUrl: relayUrl,
            directUrl: qrPayload.directUrl,
            hostPubKey: qrPayload.hostPubKey,
            pairedAt: pairedAtMs,
            lastSeenAt: pairedAtMs
        )
        let secrets = PairedHostSecrets(
            devicePrivKey: keyPair.rawPrivateKeyData,
            keyC2H: sessionKeys.keyC2H,
            keyH2C: sessionKeys.keyH2C,
            relayDeviceToken: claimResp.relayDeviceToken
        )

        try await hostStore.savePairedHost(record: record, secrets: secrets)
        Self.logger.info("pairing persisted successfully for host \(record.hostId, privacy: .private)")
        return record
    }

    private func buildClaimHTTPRequest(
        qrPayload: QRPairingPayload,
        relayUrl: String,
        deviceId: String,
        deviceName: String,
        keyPair: E2EEKeyPair
    ) throws -> URLRequest {
        let claimURL = try RelayEndpointBuilder.httpURL(base: relayUrl, path: "/v1/pair/claim")
        let pairCodeHash = try E2EEKeyDerivation.hashPairCode(qrPayload.pairCode)
        let proof = try E2EEKeyDerivation.computePairingProof(
            pairCode: qrPayload.pairCode,
            hostId: qrPayload.hostId,
            deviceId: deviceId,
            devicePubKeyBase64URL: keyPair.publicKeyBase64URL
        )

        let trimmedName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = trimmedName.isEmpty ? "iPhone" : String(trimmedName.prefix(64))

        let requestBody = PairClaimRequest(
            hostId: qrPayload.hostId,
            pairCodeHash: pairCodeHash,
            deviceId: deviceId,
            deviceName: effectiveName,
            bundleId: PipiProtocolConstants.bundleID,
            devicePubKey: keyPair.publicKeyBase64URL,
            proof: proof
        )

        var request = URLRequest(url: claimURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 35
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(requestBody)
        return request
    }

    private func performClaimRequest(
        _ request: URLRequest,
        expectedHostId: String,
        expectedDeviceId: String
    ) async throws -> PairClaimResponse {
        let (responseData, httpResponse) = try await httpTransport.send(request)

        guard httpResponse.statusCode == 200 else {
            let apiError = try? JSONDecoder().decode(RelayAPIErrorBody.self, from: responseData)
            Self.logger.warning(
                "pair claim rejected status=\(httpResponse.statusCode) code=\(apiError?.code ?? "unknown", privacy: .public)"
            )
            throw PipiNetworkError.httpError(
                statusCode: httpResponse.statusCode,
                code: apiError?.code,
                message: apiError?.message ?? "配对请求被中继拒绝"
            )
        }

        let claimResp: PairClaimResponse
        do {
            claimResp = try JSONDecoder().decode(PairClaimResponse.self, from: responseData)
        } catch {
            throw PipiNetworkError.invalidResponse("无法解析配对响应: \(error.localizedDescription)")
        }

        guard claimResp.hostId == expectedHostId,
              claimResp.deviceId == expectedDeviceId,
              !claimResp.relayDeviceToken.isEmpty
        else {
            throw PipiNetworkError.invalidResponse("配对响应身份字段与请求不匹配")
        }
        return claimResp
    }
}
