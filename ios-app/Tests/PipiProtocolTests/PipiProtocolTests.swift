import Foundation
import PipiProtocol
import Testing

private struct ProtocolVectorFile: Decodable {
    let version: Int
    let qrPairing: QRPairingPayload
    let compactPairingLink: String
    let innerMessages: [ProtocolVectorInnerItem]
    let apnsPayload: APNsPayload
}

private struct ProtocolVectorInnerItem: Decodable {
    let name: String
    let message: InnerEnvelope
}

private struct QRPairingWrapper: Decodable {
    let qrPairing: QRPairingPayload
}

private func locateProtocolFile(_ relativePath: String) throws -> URL {
    var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    for _ in 0 ..< 8 {
        let candidate = dir.appendingPathComponent("protocol").appendingPathComponent(relativePath)
        if FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        dir.deleteLastPathComponent()
    }
    throw CocoaError(.fileNoSuchFile)
}

@Suite("PipiProtocol 黄金向量与 Schema 对齐测试")
struct PipiProtocolTests {
    @Test("枚举与 envelope.schema.json 的 36 个消息类型 100% 一致")
    func messageTypesMatchEnvelopeSchema() throws {
        let schemaURL = try locateProtocolFile("schemas/envelope.schema.json")
        let data = try Data(contentsOf: schemaURL)
        let root = try JSONDecoder().decode(JSONValue.self, from: data)

        guard let defs = root.objectValue?["$defs"]?.objectValue,
              let inner = defs["innerEnvelope"]?.objectValue,
              let props = inner["properties"]?.objectValue,
              let typeProp = props["type"]?.objectValue,
              case let .array(enumValues) = typeProp["enum"]
        else {
            throw PipiProtocolError.invalidDeepLink("无法读取 envelope.schema.json 中的 type enum")
        }

        let schemaTypes = Set(enumValues.compactMap(\.stringValue))
        let swiftTypes = Set(InnerMessageType.allCases.map(\.rawValue))
        #expect(swiftTypes == schemaTypes)
        #expect(PipiErrorCode.allCases.count == 17)
    }

    @Test("protocol_frames.json 全量往返编解码（QR / 全部内层消息 / APNs Payload）")
    func goldenProtocolFramesRoundTrip() throws {
        let vectorURL = try locateProtocolFile("test-vectors/protocol_frames.json")
        let rawData = try Data(contentsOf: vectorURL)

        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        let vector = try decoder.decode(ProtocolVectorFile.self, from: rawData)
        #expect(vector.version == PipiProtocolConstants.protocolVersion)

        try vector.qrPairing.validate()
        let qrEncoded = try encoder.encode(vector.qrPairing)
        let qrDecoded = try decoder.decode(QRPairingPayload.self, from: qrEncoded)
        #expect(qrDecoded == vector.qrPairing)
        #expect(qrDecoded.relayUrl == "https://relay.pipi.example.com")
        #expect(qrDecoded.directUrl == nil)

        // Compact Pairing Link v2 黄金向量精确字节对齐校验
        let compactEncoded = try CompactPairingCodec.encode(vector.qrPairing)
        #expect(compactEncoded == vector.compactPairingLink)
        let compactDecoded = try CompactPairingCodec.decode(vector.compactPairingLink)
        #expect(compactDecoded == vector.qrPairing)
        #expect(try PipiDeepLink.parsePairingInput(vector.compactPairingLink) == vector.qrPairing)
        let compactURL = try #require(URL(string: vector.compactPairingLink))
        #expect(try PipiDeepLink.parse(url: compactURL) == .pair(vector.qrPairing))

        #expect(vector.innerMessages.count >= 12)
        for item in vector.innerMessages {
            try item.message.validate()
            let reEncoded = try encoder.encode(item.message)
            let reDecoded = try decoder.decode(InnerEnvelope.self, from: reEncoded)
            #expect(reDecoded == item.message, "往返不一致: \(item.name)")
            try verifyTypedPayloadRoundTrip(item.message)
        }

        let apnsEncoded = try encoder.encode(vector.apnsPayload)
        let apnsDecoded = try decoder.decode(APNsPayload.self, from: apnsEncoded)
        #expect(apnsDecoded == vector.apnsPayload)
        #expect(apnsDecoded.aps.category == .planReview)
        #expect(apnsDecoded.aps.interruptionLevel == "time-sensitive")

        let deepLinkURL = try #require(URL(string: apnsDecoded.pipi.deepLink))
        let parsed = try PipiDeepLink.parse(url: deepLinkURL)
        #expect(parsed == .review(
            hostId: "9a1f2b3c-1111-4222-8333-444455556666",
            reviewId: "pn-abc123"
        ))
    }

    @Test("DeepLink 支持 review / session / pair 与裸 JSON 配对解析")
    func deepLinkParsing() throws {
        let vectorURL = try locateProtocolFile("test-vectors/protocol_frames.json")
        let rawData = try Data(contentsOf: vectorURL)
        let qrPayload = try JSONDecoder().decode(QRPairingWrapper.self, from: rawData).qrPairing

        let qrJSON = try JSONEncoder().encode(qrPayload)
        let pairLink = "pipi://pair?data=\(Base64URL.encode(qrJSON))"
        let parsedFromLink = try PipiDeepLink.parsePairingInput(pairLink)
        #expect(parsedFromLink == qrPayload)

        let rawJSONString = try #require(String(data: qrJSON, encoding: .utf8))
        let parsedFromJSON = try PipiDeepLink.parsePairingInput(rawJSONString)
        #expect(parsedFromJSON == qrPayload)

        let sessURL = try #require(URL(string: "pipi://session/host-1/sess_xyz"))
        #expect(try PipiDeepLink.parse(url: sessURL) == .session(hostId: "host-1", sessionId: "sess_xyz"))

        let badURL = try #require(URL(string: "https://example.com/review/a/b"))
        #expect(throws: PipiProtocolError.self) {
            _ = try PipiDeepLink.parse(url: badURL)
        }
    }

    @Test("外层信封与 QR 载荷负向边界校验")
    func negativeValidationCases() {
        let zeroEpoch = OuterE2EEEnvelope(from: "a", recipient: "b", epoch: 0, counter: 1, ciphertext: "abcd")
        #expect(throws: PipiProtocolError.invalidEpoch(0)) { try zeroEpoch.validate() }

        let zeroCounter = OuterE2EEEnvelope(from: "a", recipient: "b", epoch: 1, counter: 0, ciphertext: "abcd")
        #expect(throws: PipiProtocolError.invalidCounter(0)) { try zeroCounter.validate() }

        let paddedCipher = OuterE2EEEnvelope(from: "a", recipient: "b", epoch: 1, counter: 1, ciphertext: "abcd==")
        #expect(throws: PipiProtocolError.invalidBase64URL("ciphertext")) { try paddedCipher.validate() }

        let badQR = QRPairingPayload(
            hostId: "h1",
            hostName: "Mac",
            hostOS: .darwin,
            relayUrl: "https://relay.example.com",
            directUrl: nil,
            hostPubKey: "short",
            pairCode: String(repeating: "a", count: 64),
            expiresAt: 100
        )
        #expect(throws: PipiProtocolError.invalidPublicKeyFormat) { try badQR.validate() }
    }

    @Test("CompactPairingCodec 变体与负向边界校验")
    func compactPairingVariantsAndNegatives() throws {
        let variants = [
            QRPairingPayload(
                hostId: "custom-host-id-01",
                hostName: "Linux-Workstation",
                hostOS: .linux,
                relayUrl: "http://127.0.0.1:8787",
                directUrl: "http://192.168.1.10:19480",
                hostPubKey: "hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo",
                pairCode: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
                expiresAt: 1_797_600_300_000
            ),
            QRPairingPayload(
                hostId: "9a1f2b3c-1111-4222-8333-444455556666",
                hostName: "Mac-Mini",
                hostOS: .darwin,
                relayUrl: "https://relay.pipi.896745231.xyz",
                directUrl: nil,
                hostPubKey: "hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo",
                pairCode: "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210",
                expiresAt: 1_797_600_600_000
            )
        ]

        for variant in variants {
            let link = try CompactPairingCodec.encode(variant)
            let decoded = try CompactPairingCodec.decode(link)
            #expect(decoded == variant)
        }

        let badLinks = [
            "",
            "pipi://pair?data=abc",
            "pipi://p/",
            "pipi://p/not_valid==",
            "pipi://p/AAAA"
        ]
        for bad in badLinks {
            #expect(throws: PipiProtocolError.self) {
                _ = try CompactPairingCodec.decode(bad)
            }
        }
    }

    private func verifyTypedPayloadRoundTrip(_ env: InnerEnvelope) throws {
        if env.type == .sessionSnapshot {
            try verifySessionSnapshotPayload(env)
            return
        }
        if try verifySessionPayload(env) || verifyComposerPayload(env) {
            return
        }
        try verifyReviewAndErrorPayload(env)
    }

    private func verifySessionPayload(_ env: InnerEnvelope) throws -> Bool {
        switch env.type {
        case .hostHello:
            try assertRoundTrip(env, as: HostHelloPayload.self)
        case .sessionCreate:
            let typed = try assertRoundTrip(env, as: SessionCreatePayload.self)
            #expect(typed.mode == .planOnly || typed.scratchpad)
        case .sessionFollowUp:
            try assertRoundTrip(env, as: SessionFollowUpPayload.self)
        case .sessionGetEvents:
            let typed = try assertRoundTrip(env, as: SessionGetEventsPayload.self)
            #expect(typed.beforeSeq == 120)
            #expect(typed.limit == 50)
        case .sessionEventsPage:
            let typed = try assertRoundTrip(env, as: SessionEventsPagePayload.self)
            #expect(typed.replyTo == "msg_get_events_01")
            #expect(typed.hasMore)
            #expect(typed.earliestSeq == 71)
            #expect(typed.events.first?.timestampMs == 1_797_599_900_000)
        case .sessionUIRequest:
            let typed = try assertRoundTrip(env, as: SessionUIRequestPayload.self)
            #expect(typed.requestId == "ui_01")
        case .sessionUIResponse:
            let typed = try assertRoundTrip(env, as: SessionUIResponsePayload.self)
            #expect(typed.value == .bool(true))
        case .sessionUpdated:
            let typed = try assertRoundTrip(env, as: SessionSummary.self)
            #expect(typed.state == .waitingReview)
        case .sessionRename:
            let typed = try assertRoundTrip(env, as: SessionRenamePayload.self)
            #expect(typed.title == "重构消息列表")
        default:
            return false
        }
        return true
    }

    private func verifyComposerPayload(_ env: InnerEnvelope) throws -> Bool {
        switch env.type {
        case .sessionGetCapabilities:
            let typed = try assertRoundTrip(env, as: JSONValue.self)
            #expect(typed.objectValue != nil)
        case .sessionSetModel:
            let typed = try assertRoundTrip(env, as: SessionSetModelPayload.self)
            #expect(typed.provider == "anthropic")
            #expect(typed.modelId == "claude-sonnet-4-5")
        case .sessionSetThinkingLevel:
            let typed = try assertRoundTrip(env, as: SessionSetThinkingLevelPayload.self)
            #expect(typed.level == "high")
        case .sessionCompact:
            let typed = try assertRoundTrip(env, as: SessionCompactPayload.self)
            #expect(typed.customInstructions == "保留架构决策与测试结论")
        case .sessionSearchFiles:
            let typed = try assertRoundTrip(env, as: SessionSearchFilesPayload.self)
            #expect(typed.query == "Composer")
            #expect(typed.limit == 50)
        default:
            return false
        }
        return true
    }

    private func verifyReviewAndErrorPayload(_ env: InnerEnvelope) throws {
        switch env.type {
        case .plannotatorOpened:
            let typed = try assertRoundTrip(env, as: PlannotatorOpenedPayload.self)
            #expect(typed.reviewId == "pn-abc123")
        case .reviewFetch:
            try assertRoundTrip(env, as: ReviewFetchPayload.self)
        case .reviewDetail:
            let typed = try assertRoundTrip(env, as: ReviewDetailPayload.self)
            #expect(typed.canApprove)
        case .reviewDeny:
            let typed = try assertRoundTrip(env, as: ReviewDenyPayload.self)
            #expect(typed.comments.count == 1)
        case .reviewApprove:
            let typed = try assertRoundTrip(env, as: ReviewApprovePayload.self)
            #expect(typed.note != nil)
        case .sessionOpenDiffReview:
            let typed = try assertRoundTrip(env, as: SessionOpenDiffReviewPayload.self)
            #expect(typed.target == .workingTree)
        case .fsListDir:
            let typed = try assertRoundTrip(env, as: FsListDirPayload.self)
            #expect(typed.path == "/Users/wyq/Work/Project/2026")
        case .ack:
            try verifyAckPayload(env)
        case .error:
            let typed = try assertRoundTrip(env, as: ErrorPayload.self)
            #expect(typed.code == .cwdConcurrentActive)
        default:
            break
        }
    }

    private func verifySessionSnapshotPayload(_ env: InnerEnvelope) throws {
        let typed = try assertRoundTrip(env, as: SessionSnapshotPayload.self)
        if typed.sessions.count == 2 {
            #expect(!typed.sessions[0].resumable)
            #expect(typed.sessions[1].state == .closed)
            #expect(typed.sessions[1].resumable)
        }
    }

    private func verifyAckPayload(_ env: InnerEnvelope) throws {
        let ack = try assertRoundTrip(env, as: AckPayload.self)
        guard let data = ack.data else { return }
        let rawData = try JSONEncoder().encode(data)
        if data.objectValue?["entries"] != nil {
            let resp = try JSONDecoder().decode(FsListDirResponse.self, from: rawData)
            #expect(resp.path == "/Users/wyq/Work/Project/2026")
            #expect(resp.canGoUp)
            #expect(resp.entries.count == 1)
            #expect(resp.entries.first?.isGitRepo == true)
            let reEncoded = try JSONEncoder().encode(resp)
            let reDecoded = try JSONDecoder().decode(FsListDirResponse.self, from: reEncoded)
            #expect(reDecoded == resp)
        } else if data.objectValue?["models"] != nil {
            let resp = try JSONDecoder().decode(SessionCapabilitiesResponse.self, from: rawData)
            #expect(resp.currentModelId == "claude-sonnet-4-5")
            #expect(resp.models.count == 1)
            #expect(resp.commands.count == 2)
            let reEncoded = try JSONEncoder().encode(resp)
            let reDecoded = try JSONDecoder().decode(SessionCapabilitiesResponse.self, from: reEncoded)
            #expect(reDecoded == resp)
        } else if data.objectValue?["query"] != nil {
            let resp = try JSONDecoder().decode(SessionSearchFilesResponse.self, from: rawData)
            #expect(resp.query == "Composer")
            #expect(resp.files.count == 1)
            let reEncoded = try JSONEncoder().encode(resp)
            let reDecoded = try JSONDecoder().decode(SessionSearchFilesResponse.self, from: reEncoded)
            #expect(reDecoded == resp)
        } else {
            let snap = try JSONDecoder().decode(DiffReviewSnapshot.self, from: rawData)
            #expect(snap.target == .workingTree)
            #expect(snap.files.count == 1)
            let reEncoded = try JSONEncoder().encode(snap)
            let reDecoded = try JSONDecoder().decode(DiffReviewSnapshot.self, from: reEncoded)
            #expect(reDecoded == snap)
        }
    }

    @discardableResult
    private func assertRoundTrip<T: Codable & Equatable>(_ env: InnerEnvelope, as targetType: T.Type) throws -> T {
        let typed = try env.decodePayload(targetType)
        let reEncoded = try JSONEncoder().encode(typed)
        let reDecoded = try JSONDecoder().decode(targetType, from: reEncoded)
        #expect(reDecoded == typed)
        return typed
    }
}
