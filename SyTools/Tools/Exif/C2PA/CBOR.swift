import Foundation

/// CBOR（RFC 8949）的值。C2PA 的清单、断言、签名都用它编码。
nonisolated indirect enum CBOR: Sendable, Equatable {
    case unsigned(UInt64)
    case negative(Int64)
    case bytes(Data)
    case text(String)
    case array([CBOR])
    case map([CBORPair])
    case tagged(UInt64, CBOR)
    case bool(Bool)
    case null
    case undefined
    case float(Double)
    case simple(UInt8)

    subscript(key: String) -> CBOR? {
        guard case let .map(pairs) = self else { return nil }
        return pairs.first { $0.key == .text(key) }?.value
    }

    subscript(key: Int) -> CBOR? {
        guard case let .map(pairs) = self else { return nil }
        return pairs.first { $0.key.intValue == key }?.value
    }

    var intValue: Int? {
        switch self {
        case let .unsigned(value): value <= UInt64(Int.max) ? Int(value) : nil
        case let .negative(value): Int(value)
        case let .tagged(_, value): value.intValue
        default: nil
        }
    }

    var textValue: String? {
        switch self {
        case let .text(text): text
        case let .tagged(_, value): value.textValue
        default: nil
        }
    }

    var bytesValue: Data? {
        switch self {
        case let .bytes(data): data
        case let .tagged(_, value): value.bytesValue
        default: nil
        }
    }

    var arrayValue: [CBOR]? {
        if case let .array(values) = self { return values }
        return nil
    }

    var mapPairs: [CBORPair]? {
        if case let .map(pairs) = self { return pairs }
        return nil
    }

    /// 去掉外层标签。
    var untagged: CBOR {
        if case let .tagged(_, value) = self { return value.untagged }
        return self
    }

    /// 转成显示用的值树：字节串只记长度，标签去掉（日期标签转成日期）。
    var metaValue: MetaValue {
        switch self {
        case let .unsigned(value): return value <= UInt64(Int.max) ? .integer(Int(value)) : .string(String(value))
        case let .negative(value): return .integer(Int(value))
        case let .bytes(data): return .data(data.count)
        case let .text(text): return .string(text)
        case let .array(values): return .array(values.map(\.metaValue))
        case let .map(pairs):
            return .dictionary(pairs.map { MetaEntry(key: $0.key.textValue ?? $0.key.intValue.map(String.init) ?? "\($0.key)", value: $0.value.metaValue) })
        case let .tagged(tag, value):
            // 标签 0：RFC 3339 日期字符串；标签 1：Unix 时间戳。
            if tag == 0, let text = value.textValue, let date = ISO8601DateFormatter.flexible(text) { return .date(date) }
            if tag == 1, let seconds = value.doubleNumber { return .date(Date(timeIntervalSince1970: seconds)) }
            return value.metaValue
        case let .bool(value): return .bool(value)
        case .null, .undefined: return .string("")
        case let .float(value): return .number(value)
        case let .simple(value): return .integer(Int(value))
        }
    }

    var doubleNumber: Double? {
        switch self {
        case let .float(value): value
        case .unsigned, .negative: intValue.map(Double.init)
        default: nil
        }
    }
}

nonisolated struct CBORPair: Sendable, Equatable {
    let key: CBOR
    let value: CBOR
}

nonisolated enum CBORError: Error, Equatable {
    case truncated
    case invalid(String)
    case tooDeep
}

/// CBOR 解码。只做读取；遇到损坏的数据抛错，不会崩溃。
nonisolated struct CBORDecoder {
    private let bytes: [UInt8]
    private(set) var offset = 0

    init(_ data: Data) {
        bytes = [UInt8](data)
    }

    static func decode(_ data: Data) throws -> CBOR {
        var decoder = CBORDecoder(data)
        return try decoder.decodeItem(depth: 0)
    }

    var isAtEnd: Bool { offset >= bytes.count }

    mutating func decodeItem(depth: Int) throws -> CBOR {
        guard depth < 64 else { throw CBORError.tooDeep }
        let initial = try readByte()
        let major = initial >> 5
        let info = initial & 0x1F

        switch major {
        case 0:
            return .unsigned(try readArgument(info))
        case 1:
            let value = try readArgument(info)
            guard value <= UInt64(Int64.max) else { throw CBORError.invalid("negative overflow") }
            return .negative(-1 - Int64(value))
        case 2:
            return .bytes(try readString(info, depth: depth))
        case 3:
            let data = try readString(info, depth: depth)
            return .text(String(decoding: data, as: UTF8.self))
        case 4:
            var items: [CBOR] = []
            if info == 31 {
                while try peekByte() != 0xFF { items.append(try decodeItem(depth: depth + 1)) }
                offset += 1
            } else {
                let count = try readArgument(info)
                guard count <= UInt64(bytes.count - offset) else { throw CBORError.truncated }
                for _ in 0..<count { items.append(try decodeItem(depth: depth + 1)) }
            }
            return .array(items)
        case 5:
            var pairs: [CBORPair] = []
            if info == 31 {
                while try peekByte() != 0xFF {
                    pairs.append(CBORPair(key: try decodeItem(depth: depth + 1), value: try decodeItem(depth: depth + 1)))
                }
                offset += 1
            } else {
                let count = try readArgument(info)
                guard count <= UInt64(bytes.count - offset) else { throw CBORError.truncated }
                for _ in 0..<count {
                    pairs.append(CBORPair(key: try decodeItem(depth: depth + 1), value: try decodeItem(depth: depth + 1)))
                }
            }
            return .map(pairs)
        case 6:
            let tag = try readArgument(info)
            return .tagged(tag, try decodeItem(depth: depth + 1))
        default:
            switch info {
            case 20: return .bool(false)
            case 21: return .bool(true)
            case 22: return .null
            case 23: return .undefined
            case 24: return .simple(try readByte())
            case 25: return .float(Double(Self.halfToDouble(UInt16(try readUInt(2)))))
            case 26: return .float(Double(Float(bitPattern: UInt32(try readUInt(4)))))
            case 27: return .float(Double(bitPattern: try readUInt(8)))
            case 31: throw CBORError.invalid("unexpected break")
            default: return .simple(info)
            }
        }
    }

    private mutating func readByte() throws -> UInt8 {
        guard offset < bytes.count else { throw CBORError.truncated }
        defer { offset += 1 }
        return bytes[offset]
    }

    private func peekByte() throws -> UInt8 {
        guard offset < bytes.count else { throw CBORError.truncated }
        return bytes[offset]
    }

    private mutating func readUInt(_ count: Int) throws -> UInt64 {
        guard offset + count <= bytes.count else { throw CBORError.truncated }
        var value: UInt64 = 0
        for byte in bytes[offset..<offset + count] { value = value << 8 | UInt64(byte) }
        offset += count
        return value
    }

    private mutating func readArgument(_ info: UInt8) throws -> UInt64 {
        switch info {
        case 0..<24: return UInt64(info)
        case 24: return try readUInt(1)
        case 25: return try readUInt(2)
        case 26: return try readUInt(4)
        case 27: return try readUInt(8)
        default: throw CBORError.invalid("bad argument \(info)")
        }
    }

    /// 字节串、文本串（含分段的不定长写法）。
    private mutating func readString(_ info: UInt8, depth: Int) throws -> Data {
        if info == 31 {
            var data = Data()
            while try peekByte() != 0xFF {
                let chunk = try decodeItem(depth: depth + 1)
                switch chunk {
                case let .bytes(part): data.append(part)
                case let .text(part): data.append(Data(part.utf8))
                default: throw CBORError.invalid("bad chunk")
                }
            }
            offset += 1
            return data
        }
        let length = try readArgument(info)
        guard length <= UInt64(bytes.count - offset) else { throw CBORError.truncated }
        let data = Data(bytes[offset..<offset + Int(length)])
        offset += Int(length)
        return data
    }

    static func halfToDouble(_ half: UInt16) -> Float {
        let sign: Float = half & 0x8000 != 0 ? -1 : 1
        let exponent = Int((half >> 10) & 0x1F)
        let fraction = Float(half & 0x3FF)
        if exponent == 0 { return sign * fraction * pow(2, -24) }
        if exponent == 31 { return fraction == 0 ? sign * .infinity : .nan }
        return sign * (1 + fraction / 1024) * pow(2, Float(exponent - 15))
    }
}

/// CBOR 编码：只用来拼 COSE 签名要验证的那段数据（Sig_structure），只支持用到的几种类型。
nonisolated enum CBOREncoder {
    static func encode(_ value: CBOR) -> Data {
        var data = Data()
        append(value, to: &data)
        return data
    }

    private static func head(_ major: UInt8, _ argument: UInt64, to data: inout Data) {
        let prefix = major << 5
        switch argument {
        case 0..<24: data.append(prefix | UInt8(argument))
        case 24..<0x100: data.append(prefix | 24); data.append(UInt8(argument))
        case 0x100..<0x10000:
            data.append(prefix | 25)
            data.append(contentsOf: withUnsafeBytes(of: UInt16(argument).bigEndian, Array.init))
        case 0x10000..<0x1_0000_0000:
            data.append(prefix | 26)
            data.append(contentsOf: withUnsafeBytes(of: UInt32(argument).bigEndian, Array.init))
        default:
            data.append(prefix | 27)
            data.append(contentsOf: withUnsafeBytes(of: argument.bigEndian, Array.init))
        }
    }

    private static func append(_ value: CBOR, to data: inout Data) {
        switch value {
        case let .unsigned(number): head(0, number, to: &data)
        case let .negative(number): head(1, UInt64(-1 - number), to: &data)
        case let .bytes(bytes): head(2, UInt64(bytes.count), to: &data); data.append(bytes)
        case let .text(text): let utf8 = Data(text.utf8); head(3, UInt64(utf8.count), to: &data); data.append(utf8)
        case let .array(items): head(4, UInt64(items.count), to: &data); items.forEach { append($0, to: &data) }
        case let .map(pairs):
            head(5, UInt64(pairs.count), to: &data)
            pairs.forEach { append($0.key, to: &data); append($0.value, to: &data) }
        case let .tagged(tag, inner): head(6, tag, to: &data); append(inner, to: &data)
        case let .bool(flag): data.append(flag ? 0xF5 : 0xF4)
        case .null: data.append(0xF6)
        case .undefined: data.append(0xF7)
        case let .float(number): data.append(0xFB); data.append(contentsOf: withUnsafeBytes(of: number.bitPattern.bigEndian, Array.init))
        case let .simple(simple): head(7, UInt64(simple), to: &data)
        }
    }
}

extension ISO8601DateFormatter {
    /// 带或不带小数秒的 ISO 8601 时间。
    nonisolated static func flexible(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}
