import CryptoKit
import Foundation
import PipiCrypto
import PipiProtocol
import Testing

private func locateE2EEVectorFile() throws -> URL {
    var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    for _ in 0 ..< 8 {
        let candidate = dir.appendingPathComponent("protocol/test-vectors/e2ee_v1.json")
        if FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        dir.deleteLastPathComponent()
    }
    throw CocoaError(.fileNoSuchFile)
}

private struct E2EEGoldenVector: Decodable {
    let version: Int
    let pairing: E2EEGoldenPairing
    let frames: [E2EEGoldenFrame]
    let negativeCases: [E2EEGoldenNegativeCase]
}

private struct E2EEGoldenPairing: Decodable {
    let deviceId: String
    let devicePrivKeyHex: String
    let devicePubKeyB64: String
    let hostId: String
    let hostPrivKeyHex: String
    let hostPubKeyB64: String
    let keyC2HHex: String
    let keyH2CHex: String
    let pairCode: String
    let pairCodeHashHex: String
    let proofB64: String
    let sharedSecretHex: String
}

private struct E2EEGoldenFrame: Decodable {
    let name: String
    let direction: String
    let envelope: OuterE2EEEnvelope
    let expectedAAD: String
    let expectedNonceHex: String
    let plaintext: String
}

private struct E2EEGoldenNegativeCase: Decodable {
    let name: String
    let baseFrameName: String?
    let expectedError: String
    let mutatedTo: String?
    let useKey: String?
    let counterSequence: [UInt64]?
    let epochCounterSequence: [[UInt64]]?
    let failAtIndex: Int?
}

@Suite("PipiCrypto 跨语言黄金向量与防重放测试")
struct PipiCryptoTests {
    private func loadVector() throws -> E2EEGoldenVector {
        let data = try Data(contentsOf: locateE2EEVectorFile())
        return try JSONDecoder().decode(E2EEGoldenVector.self, from: data)
    }

    @Test("e2ee_v1.json 配对派生（X25519 / pairCodeHash / HMAC proof / HKDF-SHA256）字节级一致")
    func goldenPairingDerivation() throws {
        let vector = try loadVector()
        let pair = vector.pairing

        let hostKP = try E2EEKeyPair(privateKeyHex: pair.hostPrivKeyHex)
        let deviceKP = try E2EEKeyPair(privateKeyHex: pair.devicePrivKeyHex)

        #expect(hostKP.publicKeyBase64URL == pair.hostPubKeyB64)
        #expect(deviceKP.publicKeyBase64URL == pair.devicePubKeyB64)
        #expect(hostKP.description.contains("REDACTED"))

        let hashHex = try E2EEKeyDerivation.hashPairCode(pair.pairCode)
        #expect(hashHex == pair.pairCodeHashHex)

        let proof = try E2EEKeyDerivation.computePairingProof(
            pairCode: pair.pairCode,
            hostId: pair.hostId,
            deviceId: pair.deviceId,
            devicePubKeyBase64URL: pair.devicePubKeyB64
        )
        #expect(proof == pair.proofB64)
        try E2EEKeyDerivation.verifyPairingProof(
            pairCode: pair.pairCode,
            hostId: pair.hostId,
            deviceId: pair.deviceId,
            devicePubKeyBase64URL: pair.devicePubKeyB64,
            proofBase64URL: pair.proofB64
        )

        let hostPub = try E2EEKeyDerivation.parsePublicKey(base64URL: pair.hostPubKeyB64)
        let devicePub = try E2EEKeyDerivation.parsePublicKey(base64URL: pair.devicePubKeyB64)

        let clientSecret = try E2EEKeyDerivation.deriveSharedSecret(
            localPrivateKey: deviceKP.privateKey,
            peerPublicKey: hostPub
        )
        let hostSecret = try E2EEKeyDerivation.deriveSharedSecret(
            localPrivateKey: hostKP.privateKey,
            peerPublicKey: devicePub
        )
        #expect(HexCodec.encode(clientSecret) == pair.sharedSecretHex)
        #expect(clientSecret == hostSecret)

        let clientKeys = try E2EEKeyDerivation.deriveSessionKeys(
            localPrivateKey: deviceKP.privateKey,
            peerPublicKey: hostPub,
            pairCode: pair.pairCode
        )
        let hostKeys = try E2EEKeyDerivation.deriveSessionKeys(
            localPrivateKey: hostKP.privateKey,
            peerPublicKey: devicePub,
            pairCode: pair.pairCode
        )
        #expect(clientKeys == hostKeys)
        #expect(HexCodec.encode(clientKeys.keyC2H) == pair.keyC2HHex)
        #expect(HexCodec.encode(clientKeys.keyH2C) == pair.keyH2CHex)
        #expect(clientKeys.description.contains("REDACTED"))
    }

    @Test("e2ee_v1.json 双向正向帧确定性加密与解密 100% 匹配")
    func goldenPositiveFrames() throws {
        let vector = try loadVector()
        let keyC2H = try SymmetricKey(data: HexCodec.decode(vector.pairing.keyC2HHex))
        let keyH2C = try SymmetricKey(data: HexCodec.decode(vector.pairing.keyH2CHex))

        for frame in vector.frames {
            let key = frame.direction == "c2h" ? keyC2H : keyH2C
            let nonceHex = try HexCodec.encode(E2EEAEAD.buildNonceData(
                epoch: frame.envelope.epoch,
                counter: frame.envelope.counter
            ))
            #expect(nonceHex == frame.expectedNonceHex, "Nonce 不一致: \(frame.name)")

            let aad = String(decoding: frame.envelope.buildAAD(), as: UTF8.self)
            #expect(aad == frame.expectedAAD, "AAD 不一致: \(frame.name)")

            let header = E2EEFrameHeader(
                from: frame.envelope.from,
                recipient: frame.envelope.recipient,
                epoch: frame.envelope.epoch,
                counter: frame.envelope.counter
            )
            let sealed = try E2EEAEAD.sealFrame(
                key: key,
                header: header,
                plaintext: Data(frame.plaintext.utf8)
            )
            #expect(sealed == frame.envelope, "加密结果与黄金向量不一致: \(frame.name)")

            let opened = try E2EEAEAD.openFrame(key: key, envelope: frame.envelope)
            #expect(String(decoding: opened, as: UTF8.self) == frame.plaintext)
        }
    }

    @Test("e2ee_v1.json 全部 5 类负向安全向量 100% 阻断")
    func goldenNegativeCases() throws {
        let vector = try loadVector()
        let keyC2H = try SymmetricKey(data: HexCodec.decode(vector.pairing.keyC2HHex))
        let keyH2C = try SymmetricKey(data: HexCodec.decode(vector.pairing.keyH2CHex))
        let frameByName = Dictionary(uniqueKeysWithValues: vector.frames.map { ($0.name, $0) })

        for neg in vector.negativeCases {
            let expectedCode = try #require(PipiErrorCode(rawValue: neg.expectedError))
            if let baseName = neg.baseFrameName {
                let base = try #require(frameByName[baseName])
                try verifyTamperedOrWrongKey(neg, base: base, keyC2H: keyC2H, keyH2C: keyH2C, expectedCode: expectedCode)
            } else if let counters = neg.counterSequence, let failAt = neg.failAtIndex {
                try verifyCounterReplaySequence(counters, failAt: failAt, expectedCode: expectedCode)
            } else if let pairs = neg.epochCounterSequence, let failAt = neg.failAtIndex {
                try verifyEpochReplaySequence(pairs, failAt: failAt, expectedCode: expectedCode)
            }
        }
    }

    @Test("E2EESession Fail-Closed 写盘保护与未推进禁止发送")
    func sessionFailClosedBeforeAdvance() async throws {
        let vector = try loadVector()
        let keys = try E2EESessionKeys(
            keyC2H: HexCodec.decode(vector.pairing.keyC2HHex),
            keyH2C: HexCodec.decode(vector.pairing.keyH2CHex)
        )
        let clientStore = InMemoryEpochPersistence()
        let client = try E2EESession(
            role: .client,
            localId: vector.pairing.deviceId,
            peerId: vector.pairing.hostId,
            keys: keys,
            epochStore: clientStore
        )

        await #expect(throws: PipiCryptoError.sendEpochNotReady) {
            _ = try await client.seal(Data("hello".utf8))
        }

        await clientStore.setFailNextSendSave(true)
        do {
            _ = try await client.advanceSendEpoch()
            Issue.record("预期写盘失败但未抛错")
        } catch let err as PipiCryptoError {
            if case .persistenceFailed = err {
                // expected
            } else {
                Issue.record("错误类型不符: \(err)")
            }
        }
        let snapAfterFail = await client.snapshot()
        #expect(snapAfterFail.sendEpoch == 0)
        #expect(!snapAfterFail.isSendEpochReady)
    }

    @Test("E2EESession 重启防重放、伪造高 epoch 防游标污染与重连自增恢复")
    func sessionRestartReplayProtectionAndRecovery() async throws {
        let vector = try loadVector()
        let keys = try E2EESessionKeys(
            keyC2H: HexCodec.decode(vector.pairing.keyC2HHex),
            keyH2C: HexCodec.decode(vector.pairing.keyH2CHex)
        )
        let clientStore = InMemoryEpochPersistence()
        let hostStore = InMemoryEpochPersistence()

        let client = try E2EESession(
            role: .client,
            localId: vector.pairing.deviceId,
            peerId: vector.pairing.hostId,
            keys: keys,
            epochStore: clientStore
        )
        let host = try E2EESession(
            role: .host,
            localId: vector.pairing.hostId,
            peerId: vector.pairing.deviceId,
            keys: keys,
            epochStore: hostStore
        )
        #expect(try await client.advanceSendEpoch() == 1)
        #expect(try await host.advanceSendEpoch() == 1)

        let frame1 = try await client.seal(Data("msg-1".utf8))
        #expect(try String(decoding: await host.open(frame1), as: UTF8.self) == "msg-1")

        // 伪造高 epoch 包认证失败绝不污染游标
        let forged = OuterE2EEEnvelope(
            from: vector.pairing.deviceId,
            recipient: vector.pairing.hostId,
            epoch: 99,
            counter: 1,
            ciphertext: frame1.ciphertext
        )
        do {
            _ = try await host.open(forged)
            Issue.record("预期伪造高 epoch 失败")
        } catch let err as PipiCryptoError {
            #expect(err.protocolErrorCode == .e2eeDecryptFailed)
        }

        let frame2 = try await client.seal(Data("msg-2".utf8))
        #expect(try String(decoding: await host.open(frame2), as: UTF8.self) == "msg-2")

        // 模拟宿主机重启：仅接受 epoch > 1 的帧
        let persisted = await hostStore.epochs(for: vector.pairing.deviceId)
        #expect(persisted.recvEpoch == 1)
        let restartedHost = try E2EESession(
            role: .host,
            localId: vector.pairing.hostId,
            peerId: vector.pairing.deviceId,
            keys: keys,
            persistedSendEpoch: persisted.sendEpoch,
            persistedRecvEpoch: persisted.recvEpoch,
            epochStore: hostStore
        )

        let staleFrame = try await client.seal(Data("msg-3-stale".utf8))
        do {
            _ = try await restartedHost.open(staleFrame)
            Issue.record("预期重启后拒绝旧 epoch 帧")
        } catch let err as PipiCryptoError {
            #expect(err.protocolErrorCode == .replayDetected)
        }

        // 客户端重连推进 send_epoch -> 2，恢复通信
        #expect(try await client.advanceSendEpoch() == 2)
        let recovered = try await client.seal(Data("msg-4-recovered".utf8))
        #expect(try String(decoding: await restartedHost.open(recovered), as: UTF8.self) == "msg-4-recovered")
    }

    private func verifyTamperedOrWrongKey(
        _ neg: E2EEGoldenNegativeCase,
        base: E2EEGoldenFrame,
        keyC2H: SymmetricKey,
        keyH2C: SymmetricKey,
        expectedCode: PipiErrorCode
    ) throws {
        if let mutatedTo = neg.mutatedTo {
            let tampered = OuterE2EEEnvelope(
                version: base.envelope.version,
                kind: base.envelope.kind,
                from: base.envelope.from,
                recipient: mutatedTo,
                epoch: base.envelope.epoch,
                counter: base.envelope.counter,
                ciphertext: base.envelope.ciphertext
            )
            assertCryptoErrorCode(expectedCode) {
                _ = try E2EEAEAD.openFrame(key: keyC2H, envelope: tampered)
            }
        } else if neg.useKey == "keyH2C" {
            assertCryptoErrorCode(expectedCode) {
                _ = try E2EEAEAD.openFrame(key: keyH2C, envelope: base.envelope)
            }
        }
    }

    private func verifyCounterReplaySequence(_ counters: [UInt64], failAt: Int, expectedCode: PipiErrorCode) throws {
        var window = ReplayWindow()
        for (idx, counter) in counters.enumerated() {
            if idx == failAt {
                assertCryptoErrorCode(expectedCode) { try window.check(epoch: 1, counter: counter) }
            } else {
                try window.check(epoch: 1, counter: counter)
                window.commit(epoch: 1, counter: counter)
            }
        }
    }

    private func verifyEpochReplaySequence(_ pairs: [[UInt64]], failAt: Int, expectedCode: PipiErrorCode) throws {
        var window = ReplayWindow()
        for (idx, pair) in pairs.enumerated() {
            let epoch = UInt32(pair[0])
            let counter = pair[1]
            if idx == failAt {
                assertCryptoErrorCode(expectedCode) { try window.check(epoch: epoch, counter: counter) }
            } else {
                try window.check(epoch: epoch, counter: counter)
                window.commit(epoch: epoch, counter: counter)
            }
        }
    }

    private func assertCryptoErrorCode(_ expected: PipiErrorCode, block: () throws -> Void) {
        do {
            try block()
            Issue.record("预期错误码 \(expected.rawValue) 但未抛错")
        } catch let err as PipiCryptoError {
            #expect(err.protocolErrorCode == expected)
        } catch {
            Issue.record("收到非预期错误类型: \(error)")
        }
    }
}
