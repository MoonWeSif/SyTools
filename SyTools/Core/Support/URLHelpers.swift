import Foundation

nonisolated enum URLHelpers {
    static func host(of string: String) -> String {
        guard let url = URL(string: string), let host = url.host(percentEncoded: false) else { return "" }
        return host.lowercased()
    }

    /// 去掉 www. 的域名；不是网址时原样返回。
    static func displayHost(of string: String) -> String {
        let host = host(of: string)
        if host.isEmpty { return string }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// 把用户输入整理成可用的网址：补全 https://，校验格式。无效返回 nil。
    static func normalizedInput(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }

        if trimmed.range(of: #"^[a-zA-Z][a-zA-Z0-9+.\-]*://"#, options: .regularExpression) != nil {
            guard let url = URL(string: trimmed) else { return nil }
            let scheme = url.scheme?.lowercased() ?? ""
            if scheme == "http" || scheme == "https" {
                return url.host() != nil ? trimmed : nil
            }
            return trimmed
        }
        if trimmed.lowercased().hasPrefix("mailto:") {
            return trimmed
        }
        if looksLikeDomain(trimmed) {
            let isLocal = trimmed.hasPrefix("localhost") || trimmed.range(of: #"^\d{1,3}(\.\d{1,3}){3}"#, options: .regularExpression) != nil
            let candidate = (isLocal ? "http://" : "https://") + trimmed
            return URL(string: candidate) != nil ? candidate : nil
        }
        return nil
    }

    /// 输入内容看起来是不是一个网址（用于启动器里的「添加为书签」）。
    static func looksLikeURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.range(of: #"^https?://\S+$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        return looksLikeDomain(trimmed)
    }

    static func looksLikeDomain(_ string: String) -> Bool {
        let pattern = #"^(localhost|[\p{L}\p{N}\-]+(\.[\p{L}\p{N}\-]+)*\.\p{L}{2,}|\d{1,3}(\.\d{1,3}){3})(:\d+)?([/?#]\S*)?$"#
        return string.range(of: pattern, options: .regularExpression) != nil
    }

    /// 用于判断两个网址是否「同一个」：忽略协议、www.、末尾斜杠和锚点。
    static func comparableKey(_ string: String) -> String {
        var value = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let range = value.range(of: "://") {
            value = String(value[range.upperBound...])
        }
        if value.hasPrefix("www.") {
            value.removeFirst(4)
        }
        if let hash = value.firstIndex(of: "#") {
            value = String(value[..<hash])
        }
        while value.hasSuffix("/") {
            value.removeLast()
        }
        return value
    }
}

/// HTML 文本工具：实体解码、转义。
nonisolated enum HTMLText {
    private static let named: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "mdash": "—", "ndash": "–", "hellip": "…", "middot": "·", "copy": "©", "reg": "®",
        "laquo": "«", "raquo": "»", "ldquo": "“", "rdquo": "”", "lsquo": "‘", "rsquo": "’",
    ]

    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        guard let regex = try? NSRegularExpression(pattern: "&(#[xX][0-9a-fA-F]+|#[0-9]+|[a-zA-Z]+);") else { return text }
        let ns = text as NSString
        var result = ""
        var last = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: last, length: match.range.location - last))
            let entity = ns.substring(with: match.range(at: 1))
            if entity.hasPrefix("#") {
                let isHex = entity.dropFirst().first.map { $0 == "x" || $0 == "X" } ?? false
                let digits = isHex ? String(entity.dropFirst(2)) : String(entity.dropFirst())
                if let value = UInt32(digits, radix: isHex ? 16 : 10), let scalar = Unicode.Scalar(value) {
                    result.unicodeScalars.append(scalar)
                } else {
                    result += ns.substring(with: match.range)
                }
            } else if let replacement = named[entity.lowercased()] {
                result += replacement
            } else {
                result += ns.substring(with: match.range)
            }
            last = match.range.location + match.range.length
        }
        result += ns.substring(from: last)
        return result
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// 解析一个标签里的属性，如 `<link rel="icon" href="/a.png">`。键名统一小写。
    static func attributes(inTag tag: String) -> [String: String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"([a-zA-Z_:][-a-zA-Z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))"#
        ) else { return [:] }
        let ns = tag as NSString
        var result: [String: String] = [:]
        for match in regex.matches(in: tag, range: NSRange(location: 0, length: ns.length)) {
            let key = ns.substring(with: match.range(at: 1)).lowercased()
            for group in 2...4 where match.range(at: group).location != NSNotFound {
                result[key] = ns.substring(with: match.range(at: group))
                break
            }
        }
        return result
    }
}

/// 兼容旧数据里各种日期写法。
nonisolated enum DateParsing {
    nonisolated(unsafe) private static let isoFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    nonisolated(unsafe) private static let iso = ISO8601DateFormatter()

    private static let localFormatters: [DateFormatter] = [
        "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss", "yyyy/MM/dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd",
    ].map { format in
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = format
        return formatter
    }

    private static let legacyFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    static func parse(_ value: Any?) -> Date? {
        switch value {
        case let number as NSNumber:
            return date(fromEpoch: number.doubleValue)
        case let string as String:
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if let number = Double(trimmed) { return date(fromEpoch: number) }
            if let date = isoFractional.date(from: trimmed) ?? iso.date(from: trimmed) { return date }
            for formatter in localFormatters {
                if let date = formatter.date(from: trimmed) { return date }
            }
            return nil
        default:
            return nil
        }
    }

    /// 旧版 D 书签使用的「YYYY-MM-DD HH:mm:ss」本地时间格式。
    static func legacyString(_ date: Date) -> String {
        legacyFormatter.string(from: date)
    }

    private static func date(fromEpoch value: Double) -> Date? {
        guard value > 0 else { return nil }
        // 毫秒 / 秒 / Chrome 的微秒
        if value > 1e15 { return Date(timeIntervalSince1970: value / 1_000_000) }
        if value > 1e12 { return Date(timeIntervalSince1970: value / 1000) }
        return Date(timeIntervalSince1970: value)
    }
}
