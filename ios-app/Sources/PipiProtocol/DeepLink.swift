import Foundation

/// Pipi iOS DeepLink 强类型路由枚举（严格对齐 `PROTOCOL.md §6.4`）。
public enum PipiDeepLink: Sendable, Equatable {
    /// `pipi://review/{hostId}/{reviewId}` — 直达原生 Plan 审阅页（支持关联会话与独立审批）。
    case review(hostId: String, reviewId: String)
    /// `pipi://session/{hostId}/{sessionId}` — 直达流式会话页。
    case session(hostId: String, sessionId: String)
    /// `pipi://p/{base64url}` — Compact Binary Pairing Link v2（默认）。
    /// `pipi://pair?data={base64url}` — 扫码或拉起宿主机配对确认页（向后兼容）。
    case pair(QRPairingPayload)

    /// 解析 `pipi://` DeepLink URL。
    public static func parse(url: URL) throws -> PipiDeepLink {
        guard url.scheme?.lowercased() == "pipi" else {
            throw PipiProtocolError.invalidDeepLink("仅支持 pipi:// 协议链接")
        }
        guard let hostAction = url.host?.lowercased(), !hostAction.isEmpty else {
            throw PipiProtocolError.invalidDeepLink("缺少路由动作")
        }

        let pathParts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }

        switch hostAction {
        case "review":
            guard pathParts.count == 2 else {
                throw PipiProtocolError.invalidDeepLink("review 路由格式应为 pipi://review/{hostId}/{reviewId}")
            }
            return .review(hostId: pathParts[0], reviewId: pathParts[1])

        case "session":
            guard pathParts.count == 2 else {
                throw PipiProtocolError.invalidDeepLink("session 路由格式应为 pipi://session/{hostId}/{sessionId}")
            }
            return .session(hostId: pathParts[0], sessionId: pathParts[1])

        case "p":
            let payload = try CompactPairingCodec.decode(url.absoluteString)
            return .pair(payload)

        case "pair":
            return .pair(try parseLegacyPairURL(url))

        default:
            throw PipiProtocolError.invalidDeepLink("未知路由动作: \(hostAction)")
        }
    }

    private static func parseLegacyPairURL(_ url: URL) throws -> QRPairingPayload {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let encodedData = components.queryItems?.first(where: { $0.name == "data" })?.value,
              !encodedData.isEmpty
        else {
            throw PipiProtocolError.invalidDeepLink("pair 链接缺少 data 参数")
        }
        guard let rawJSON = Base64URL.decode(encodedData) else {
            throw PipiProtocolError.invalidBase64URL("data")
        }
        return try decodeAndValidateQRPayload(from: rawJSON)
    }

    /// 解析终端扫码或手动粘贴的配对输入（同时兼容 `pipi://p/...`、`pipi://pair?data=...` 与原始 JSON 字符串）。
    public static func parsePairingInput(_ rawInput: String) throws -> QRPairingPayload {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw PipiProtocolError.invalidDeepLink("输入内容为空")
        }
        if trimmed.hasPrefix(CompactPairingCodec.prefix) {
            return try CompactPairingCodec.decode(trimmed)
        }
        if trimmed.lowercased().hasPrefix("pipi://") {
            guard let url = URL(string: trimmed) else {
                throw PipiProtocolError.invalidDeepLink("无效的 pipi:// URL")
            }
            let route = try parse(url: url)
            if case let .pair(payload) = route {
                return payload
            }
            throw PipiProtocolError.invalidDeepLink("链接不是配对路由")
        }
        guard let rawJSON = trimmed.data(using: .utf8) else {
            throw PipiProtocolError.invalidDeepLink("配对 JSON 编码无效")
        }
        return try decodeAndValidateQRPayload(from: rawJSON)
    }

    private static func decodeAndValidateQRPayload(from data: Data) throws -> QRPairingPayload {
        let payload: QRPairingPayload
        do {
            payload = try JSONDecoder().decode(QRPairingPayload.self, from: data)
        } catch {
            throw PipiProtocolError.invalidDeepLink("配对 JSON 解析失败: \(error.localizedDescription)")
        }
        try payload.validate()
        return payload
    }
}
