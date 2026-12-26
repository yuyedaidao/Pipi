import Foundation

/// Compact Binary Pairing Link v2 编解码器（`pipi://p/<base64url>`，严格对齐 `PROTOCOL.md §2.1`）。
public enum CompactPairingCodec: Sendable {
    public static let prefix = "pipi://p/"

    private static let versionMask: UInt8 = 0x07
    private static let versionV2: UInt8 = 0x02
    private static let flagOSLinux: UInt8 = 0x08
    private static let flagHasDirectURL: UInt8 = 0x10
    private static let flagHostIDUUID: UInt8 = 0x20
    private static let flagStripHTTPS: UInt8 = 0x40
    private static let flagReserved: UInt8 = 0x80

    /// 将 `QRPairingPayload` 编码为紧凑配对链接 `pipi://p/<base64url>`。
    public static func encode(_ payload: QRPairingPayload) throws -> String {
        try payload.validate()
        let relayRaw = try requiredTrimmed(payload.relayUrl, message: "Compact pairing requires non-empty relayUrl")
        let pubKeyData = try decodePublicKey(payload.hostPubKey)
        let pairCodeData = try decodePairCode(payload.pairCode)
        let expiresSec = try encodeExpiresSeconds(payload.expiresAt)

        var flags = versionV2 | (payload.hostOS == .linux ? flagOSLinux : 0)
        let hostIDPayload = try encodeHostID(payload.hostId, flags: &flags)
        let hostNameData = truncateUTF8(payload.hostName, maxBytes: Int(UInt8.max))
        guard !hostNameData.isEmpty else {
            throw PipiProtocolError.invalidDeepLink("hostName must be non-empty")
        }

        let relayData = try encodeRelayURL(relayRaw, flags: &flags)
        let directData = try encodeOptionalDirectURL(payload.directUrl, flags: &flags)

        var buffer = Data()
        buffer.reserveCapacity(128)
        buffer.append(flags)
        buffer.append(hostIDPayload)
        buffer.append(pubKeyData)
        buffer.append(pairCodeData)
        var bigEndianExpires = expiresSec.bigEndian
        withUnsafeBytes(of: &bigEndianExpires) { buffer.append(contentsOf: $0) }
        appendLenPrefixed(hostNameData, to: &buffer)
        appendLenPrefixed(relayData, to: &buffer)
        if let directData {
            appendLenPrefixed(directData, to: &buffer)
        }
        return prefix + Base64URL.encode(buffer)
    }

    /// 解析 `pipi://p/<base64url>` 为 `QRPairingPayload`。
    public static func decode(_ link: String) throws -> QRPairingPayload {
        let bytes = try decodeRawBytes(link)
        var offset = 0
        let flags = bytes[offset]
        offset += 1
        try validateFlags(flags)

        let hostOS: HostOS = (flags & flagOSLinux) != 0 ? .linux : .darwin
        let hostId = try readHostID(from: bytes, offset: &offset, isUUID: (flags & flagHostIDUUID) != 0)
        let hostPubKey = Base64URL.encode(try readFixedBytes(from: bytes, offset: &offset, count: 32, field: "hostPubKey"))
        let pairCode = try readFixedBytes(from: bytes, offset: &offset, count: 32, field: "pairCode")
            .map { String(format: "%02x", $0) }
            .joined()
        let expiresAt = try readExpiresAtMs(from: bytes, offset: &offset)
        let hostName = try readLenPrefixedUTF8(from: bytes, offset: &offset, field: "hostName")
        var relayUrl = try readLenPrefixedUTF8(from: bytes, offset: &offset, field: "relayUrl")
        if (flags & flagStripHTTPS) != 0 {
            relayUrl = "https://" + relayUrl
        }
        let directUrl = (flags & flagHasDirectURL) != 0
            ? try readLenPrefixedUTF8(from: bytes, offset: &offset, field: "directUrl")
            : nil

        guard offset == bytes.count else {
            throw PipiProtocolError.invalidDeepLink("紧凑配对载荷存在多余尾字节")
        }

        let payload = QRPairingPayload(
            hostId: hostId,
            hostName: hostName,
            hostOS: hostOS,
            relayUrl: relayUrl,
            directUrl: directUrl,
            hostPubKey: hostPubKey,
            pairCode: pairCode,
            expiresAt: expiresAt
        )
        try payload.validate()
        return payload
    }

    private static func decodeRawBytes(_ link: String) throws -> [UInt8] {
        let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix) else {
            throw PipiProtocolError.invalidDeepLink("无效的紧凑配对链接前缀")
        }
        let encoded = String(trimmed.dropFirst(prefix.count))
        guard !encoded.isEmpty else {
            throw PipiProtocolError.invalidDeepLink("紧凑配对链接内容为空")
        }
        guard !encoded.contains("="), let raw = Base64URL.decode(encoded) else {
            throw PipiProtocolError.invalidBase64URL("compactPairing")
        }
        let bytes = [UInt8](raw)
        guard bytes.count >= 1 + 32 + 32 + 4 + 2 else {
            throw PipiProtocolError.invalidDeepLink("紧凑配对载荷长度不足")
        }
        return bytes
    }

    private static func validateFlags(_ flags: UInt8) throws {
        guard (flags & flagReserved) == 0 else {
            throw PipiProtocolError.invalidDeepLink("紧凑配对载荷保留位必须为 0")
        }
        guard (flags & versionMask) == versionV2 else {
            throw PipiProtocolError.invalidDeepLink("不支持的紧凑配对版本: \(flags & versionMask)")
        }
    }

    private static func requiredTrimmed(_ value: String?, message: String) throws -> String {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            throw PipiProtocolError.invalidDeepLink(message)
        }
        return trimmed
    }

    private static func decodePublicKey(_ encoded: String) throws -> Data {
        guard let pubKeyData = Base64URL.decode(encoded), pubKeyData.count == 32 else {
            throw PipiProtocolError.invalidPublicKeyFormat
        }
        return pubKeyData
    }

    private static func decodePairCode(_ hex: String) throws -> Data {
        guard let pairCodeData = decodeHex(hex), pairCodeData.count == 32 else {
            throw PipiProtocolError.invalidDeepLink("pairCode must hex-decode to 32 bytes")
        }
        return pairCodeData
    }

    private static func encodeExpiresSeconds(_ expiresAtMs: Int64) throws -> UInt32 {
        let expiresSec = expiresAtMs / 1000
        guard expiresAtMs > 0, expiresSec > 0, expiresSec <= Int64(UInt32.max) else {
            throw PipiProtocolError.invalidDeepLink("expiresAt seconds out of uint32 range")
        }
        return UInt32(expiresSec)
    }

    private static func encodeHostID(_ hostID: String, flags: inout UInt8) throws -> Data {
        if let uuidBytes = parseUUIDBytes(hostID) {
            flags |= flagHostIDUUID
            return uuidBytes
        }
        let utf8 = Data(hostID.utf8)
        guard !utf8.isEmpty, utf8.count <= Int(UInt8.max) else {
            throw PipiProtocolError.invalidDeepLink("hostId byte length out of range")
        }
        var prefixed = Data([UInt8(utf8.count)])
        prefixed.append(utf8)
        return prefixed
    }

    private static func encodeRelayURL(_ relayRaw: String, flags: inout UInt8) throws -> Data {
        var relayStr = relayRaw
        if relayStr.hasPrefix("https://") {
            flags |= flagStripHTTPS
            relayStr = String(relayStr.dropFirst("https://".count))
        }
        let relayData = Data(relayStr.utf8)
        guard !relayData.isEmpty, relayData.count <= Int(UInt8.max) else {
            throw PipiProtocolError.invalidDeepLink("relayUrl byte length out of range")
        }
        return relayData
    }

    private static func encodeOptionalDirectURL(_ directURL: String?, flags: inout UInt8) throws -> Data? {
        guard let directTrimmed = directURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !directTrimmed.isEmpty
        else {
            return nil
        }
        let directData = Data(directTrimmed.utf8)
        guard directData.count <= Int(UInt8.max) else {
            throw PipiProtocolError.invalidDeepLink("directUrl byte length out of range")
        }
        flags |= flagHasDirectURL
        return directData
    }

    private static func appendLenPrefixed(_ data: Data, to buffer: inout Data) {
        buffer.append(UInt8(data.count))
        buffer.append(data)
    }

    private static func readHostID(from bytes: [UInt8], offset: inout Int, isUUID: Bool) throws -> String {
        if isUUID {
            let uuidSlice = try readFixedBytes(from: bytes, offset: &offset, count: 16, field: "hostId")
            return formatUUIDBytes(uuidSlice)
        }
        return try readLenPrefixedUTF8(from: bytes, offset: &offset, field: "hostId")
    }

    private static func readFixedBytes(
        from bytes: [UInt8],
        offset: inout Int,
        count: Int,
        field: String
    ) throws -> Data {
        guard offset + count <= bytes.count else {
            throw PipiProtocolError.invalidDeepLink("\(field) 字节被截断")
        }
        let slice = Data(bytes[offset ..< offset + count])
        offset += count
        return slice
    }

    private static func readExpiresAtMs(from bytes: [UInt8], offset: inout Int) throws -> Int64 {
        let slice = try readFixedBytes(from: bytes, offset: &offset, count: 4, field: "expiresAtSec")
        let values = [UInt8](slice)
        let expiresSec =
            (UInt32(values[0]) << 24)
            | (UInt32(values[1]) << 16)
            | (UInt32(values[2]) << 8)
            | UInt32(values[3])
        return Int64(expiresSec) * 1000
    }

    private static func readLenPrefixedUTF8(from bytes: [UInt8], offset: inout Int, field: String) throws -> String {
        guard offset < bytes.count else {
            throw PipiProtocolError.invalidDeepLink("\(field) 长度字段被截断")
        }
        let length = Int(bytes[offset])
        offset += 1
        let slice = try readFixedBytes(from: bytes, offset: &offset, count: length, field: field)
        guard let str = String(data: slice, encoding: .utf8), !str.isEmpty else {
            throw PipiProtocolError.invalidDeepLink("\(field) 不是有效的非空 UTF-8")
        }
        return str
    }

    private static func truncateUTF8(_ str: String, maxBytes: Int) -> Data {
        let data = Data(str.utf8)
        guard data.count > maxBytes else { return data }
        var end = maxBytes
        while end > 0 && (data[end] & 0xC0) == 0x80 {
            end -= 1
        }
        return data.prefix(end)
    }

    private static func parseUUIDBytes(_ str: String) -> Data? {
        guard str.count == 36, let uuid = UUID(uuidString: str) else {
            return nil
        }
        var raw = uuid.uuid
        return withUnsafeBytes(of: &raw) { Data($0) }
    }

    private static func formatUUIDBytes(_ uuidData: Data) -> String {
        let hex = uuidData.map { String(format: "%02x", $0) }.joined()
        let idx8 = hex.index(hex.startIndex, offsetBy: 8)
        let idx12 = hex.index(hex.startIndex, offsetBy: 12)
        let idx16 = hex.index(hex.startIndex, offsetBy: 16)
        let idx20 = hex.index(hex.startIndex, offsetBy: 20)
        return "\(hex[..<idx8])-\(hex[idx8 ..< idx12])-\(hex[idx12 ..< idx16])-\(hex[idx16 ..< idx20])-\(hex[idx20...])"
    }

    private static func decodeHex(_ hex: String) -> Data? {
        let chars = Array(hex.utf8)
        guard chars.count.isMultiple(of: 2) else { return nil }
        var out = Data()
        out.reserveCapacity(chars.count / 2)
        var idx = 0
        while idx < chars.count {
            guard let highNibble = hexNibble(chars[idx]), let lowNibble = hexNibble(chars[idx + 1]) else {
                return nil
            }
            out.append((highNibble << 4) | lowNibble)
            idx += 2
        }
        return out
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48 ... 57: return byte - 48
        case 65 ... 70: return byte - 55
        case 97 ... 102: return byte - 87
        default: return nil
        }
    }
}
