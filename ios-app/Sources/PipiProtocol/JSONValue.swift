import Foundation

/// 不可变且符合 Swift 6 `Sendable` 的通用 JSON 值类型。
/// 用于承载协议中动态类型字段（如 `InnerEnvelope.payload`、`ErrorPayload.details`、`SessionUIRequestPayload.defaultValue`），
/// 严格区分布尔、整数、浮点与空值，保证跨语言黄金向量 100% 精确往返编解码。
public enum JSONValue: Sendable, Hashable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
            return
        }
        // Swift Foundation JSONDecoder 中优先解码 Bool，避免布尔值被 NSNumber 误识别为整数 0/1
        if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
            return
        }
        if let intValue = try? container.decode(Int64.self) {
            self = .int(intValue)
            return
        }
        if let doubleValue = try? container.decode(Double.self) {
            self = .double(doubleValue)
            return
        }
        if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
            return
        }
        if let arrayValue = try? container.decode([JSONValue].self) {
            self = .array(arrayValue)
            return
        }
        if let objectValue = try? container.decode([String: JSONValue].self) {
            self = .object(objectValue)
            return
        }
        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "Unsupported JSON value"
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case let .bool(value):
            try container.encode(value)
        case let .int(value):
            try container.encode(value)
        case let .double(value):
            try container.encode(value)
        case let .string(value):
            try container.encode(value)
        case let .array(value):
            try container.encode(value)
        case let .object(value):
            try container.encode(value)
        }
    }

    /// 便捷提取对象字典。
    public var objectValue: [String: JSONValue]? {
        if case let .object(dict) = self {
            return dict
        }
        return nil
    }

    /// 便捷提取字符串值。
    public var stringValue: String? {
        if case let .string(str) = self {
            return str
        }
        return nil
    }

    /// 便捷提取布尔值。
    public var boolValue: Bool? {
        if case let .bool(flag) = self {
            return flag
        }
        return nil
    }

    /// 便捷提取整数值。
    public var intValue: Int64? {
        if case let .int(num) = self {
            return num
        }
        return nil
    }

    /// 将任意 `Encodable` 结构体编码为 `JSONValue`（用于构造内层业务信封 payload）。
    public static func fromEncodable<T: Encodable>(_ value: T, encoder: JSONEncoder = JSONEncoder()) throws -> JSONValue {
        let data = try encoder.encode(value)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    /// 将当前 `JSONValue` 解码为强类型 `Decodable` 结构体。
    public func decode<T: Decodable>(_ type: T.Type, decoder: JSONDecoder = JSONDecoder()) throws -> T {
        let data = try JSONEncoder().encode(self)
        return try decoder.decode(type, from: data)
    }
}
