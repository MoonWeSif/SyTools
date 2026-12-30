import Foundation

/// 照片信息里的一个值。系统给的是 CF 类型（NSNumber、NSArray……），这里转成可以跨线程传、可以比较的值树，
/// 只保留显示需要的东西（二进制数据只记字节数）。
nonisolated indirect enum MetaValue: Sendable, Equatable {
    case string(String)
    case integer(Int)
    case number(Double)
    case bool(Bool)
    case date(Date)
    /// 二进制数据：只记字节数，不保留内容。
    case data(Int)
    case array([MetaValue])
    case dictionary([MetaEntry])

    /// 把系统给的值转过来。认不出的类型写成描述文字。
    static func from(_ value: Any) -> MetaValue {
        switch value {
        case let string as String:
            return .string(string)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            if CFNumberIsFloatType(number) {
                let double = number.doubleValue
                // 整数值的浮点数按整数显示（系统常把 72 存成 72.0）。
                if double.rounded() == double, abs(double) < 1e15 { return .integer(Int(double)) }
                return .number(double)
            }
            return .integer(number.intValue)
        case let date as Date:
            return .date(date)
        case let data as Data:
            return .data(data.count)
        case let array as [Any]:
            return .array(array.map(MetaValue.from))
        case let dictionary as [String: Any]:
            return .dictionary(MetaEntry.sorted(dictionary))
        default:
            return .string(String(describing: value))
        }
    }

    var stringValue: String? {
        if case let .string(string) = self { return string }
        return nil
    }

    var doubleValue: Double? {
        switch self {
        case let .integer(value): Double(value)
        case let .number(value): value
        case let .string(string): Double(string.trimmingCharacters(in: .whitespaces))
        case let .array(values) where values.count == 1: values[0].doubleValue
        default: nil
        }
    }

    var intValue: Int? {
        switch self {
        case let .integer(value): value
        case let .number(value) where value.rounded() == value: Int(value)
        case let .bool(value): value ? 1 : 0
        case let .string(string): Int(string.trimmingCharacters(in: .whitespaces))
        case let .array(values) where values.count == 1: values[0].intValue
        default: nil
        }
    }

    var arrayValue: [MetaValue]? {
        if case let .array(values) = self { return values }
        return nil
    }

    var entries: [MetaEntry]? {
        if case let .dictionary(entries) = self { return entries }
        return nil
    }

    subscript(key: String) -> MetaValue? {
        entries?.first { $0.key == key }?.value
    }

    /// 原样写出来（「显示原始值」、复制、搜索用）。
    var rawText: String {
        switch self {
        case let .string(string): return string
        case let .integer(value): return String(value)
        case let .number(value): return Self.trim(value)
        case let .bool(value): return value ? "true" : "false"
        case let .date(date): return date.formatted(.iso8601)
        case let .data(count): return "<\(count) bytes>"
        case let .array(values): return "[" + values.map(\.rawText).joined(separator: ", ") + "]"
        case let .dictionary(entries): return "{" + entries.map { "\($0.key): \($0.value.rawText)" }.joined(separator: ", ") + "}"
        }
    }

    /// JSON 里用的值。
    var jsonObject: Any {
        switch self {
        case let .string(string): return string
        case let .integer(value): return value
        case let .number(value): return value
        case let .bool(value): return value
        case let .date(date): return date.formatted(.iso8601)
        case let .data(count): return "<\(count) bytes>"
        case let .array(values): return values.map(\.jsonObject)
        case let .dictionary(entries): return Dictionary(entries.map { ($0.key, $0.value.jsonObject) }, uniquingKeysWith: { first, _ in first })
        }
    }

    /// 去掉多余的小数位：0.0083333333 → 0.008333，72.0 → 72。
    static func trim(_ value: Double, digits: Int = 6) -> String {
        if value.rounded() == value, abs(value) < 1e15 { return String(Int(value)) }
        // 加一点点再格式化：6.765 在二进制里是 6.76499…，不加会舍成 6.76。
        var text = String(format: "%.\(digits)f", value + (value >= 0 ? 1e-9 : -1e-9))
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }
}

/// 一个字段：名字和值（保持顺序）。
nonisolated struct MetaEntry: Sendable, Equatable {
    let key: String
    let value: MetaValue

    static func sorted(_ dictionary: [String: Any]) -> [MetaEntry] {
        dictionary
            .map { MetaEntry(key: $0.key, value: .from($0.value)) }
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
    }
}
