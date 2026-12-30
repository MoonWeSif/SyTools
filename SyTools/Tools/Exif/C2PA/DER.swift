import Foundation

/// 极简的 DER（ASN.1）读取：只用来从证书里取名字、有效期、公钥，从时间戳凭据里取时间。
nonisolated struct DERNode: Sendable {
    /// 标签字节（0x30 SEQUENCE、0x31 SET、0x06 OID、0x18 GeneralizedTime……）。
    var tag: UInt8
    var content: Data
    var children: [DERNode]

    var isConstructed: Bool { tag & 0x20 != 0 }

    static func parse(_ data: Data) -> DERNode? {
        var offset = data.startIndex
        return parseNode(data, &offset, depth: 0)
    }

    private static func parseNode(_ data: Data, _ offset: inout Int, depth: Int) -> DERNode? {
        guard depth < 40, offset + 2 <= data.endIndex else { return nil }
        let tag = data[offset]
        var cursor = offset + 1
        var length = Int(data[cursor])
        cursor += 1
        if length & 0x80 != 0 {
            let count = length & 0x7F
            guard count > 0, count <= 4, cursor + count <= data.endIndex else { return nil }
            length = data[cursor..<cursor + count].reduce(0) { $0 << 8 | Int($1) }
            cursor += count
        }
        guard length >= 0, cursor + length <= data.endIndex else { return nil }
        let content = Data(data[cursor..<cursor + length])
        offset = cursor + length
        var node = DERNode(tag: tag, content: content, children: [])
        if tag & 0x20 != 0 {
            var inner = content.startIndex
            while inner < content.endIndex, let child = parseNode(content, &inner, depth: depth + 1) {
                node.children.append(child)
            }
        } else if tag == 0x04, let nested = DERNode.parse(content), nested.isConstructed, nested.content.count + 2 <= content.count {
            // OCTET STRING 里常常再包一层 DER（时间戳凭据的 TSTInfo），顺手展开。
            node.children = [nested]
        }
        return node
    }

    /// OID 的点分写法。
    var oid: String? {
        guard tag == 0x06, let first = content.first else { return nil }
        var parts = [Int(first) / 40, Int(first) % 40]
        var value = 0
        for byte in content.dropFirst() {
            value = value << 7 | Int(byte & 0x7F)
            if byte & 0x80 == 0 { parts.append(value); value = 0 }
        }
        return parts.map(String.init).joined(separator: ".")
    }

    var string: String? {
        switch tag {
        case 0x0C, 0x13, 0x16, 0x14, 0x1A: String(data: content, encoding: .utf8) ?? String(data: content, encoding: .isoLatin1)
        case 0x1E: String(data: content, encoding: .utf16BigEndian)
        default: nil
        }
    }

    /// UTCTime（0x17）、GeneralizedTime（0x18）。
    var date: Date? {
        guard tag == 0x17 || tag == 0x18, let text = String(data: content, encoding: .ascii) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        let trimmed = text.replacingOccurrences(of: "Z", with: "")
        let base = trimmed.split(separator: ".").first.map(String.init) ?? trimmed
        formatter.dateFormat = tag == 0x17 ? "yyMMddHHmmss" : "yyyyMMddHHmmss"
        guard var date = formatter.date(from: base) else { return nil }
        if let fraction = trimmed.split(separator: ".").dropFirst().first, let value = Double("0." + fraction) { date += value }
        return date
    }

    /// 深度优先找第一个满足条件的节点。
    func first(where predicate: (DERNode) -> Bool) -> DERNode? {
        if predicate(self) { return self }
        for child in children {
            if let found = child.first(where: predicate) { return found }
        }
        return nil
    }

    /// 某个 OID 后面紧跟着的兄弟节点（时间戳凭据里 TSTInfo 的位置）。
    func value(after oid: String) -> DERNode? {
        for (index, child) in children.enumerated() {
            if child.oid == oid, index + 1 < children.count { return children[index + 1] }
            if let found = child.value(after: oid) { return found }
        }
        return nil
    }
}

/// X.509 证书里显示要用的几项。
nonisolated struct CertificateInfo: Sendable, Equatable {
    var subject: [String: String]
    var issuer: [String: String]
    var notBefore: Date?
    var notAfter: Date?
    var serial: String
    var publicKeyAlgorithm: String?
    /// SubjectPublicKeyInfo 里的公钥位串（Ed25519 用）。
    var publicKeyBits: Data?

    var subjectName: String { Self.displayName(subject) }
    var issuerName: String { Self.displayName(issuer) }

    /// 「OpenAI · ChatGPT」：机构 + 通用名，去重。
    static func displayName(_ name: [String: String]) -> String {
        let parts = [name["O"], name["CN"]].compactMap { $0 }.filter { !$0.isEmpty }
        if parts.count == 2, parts[0] == parts[1] { return parts[0] }
        return parts.isEmpty ? (name["OU"] ?? "未知") : parts.joined(separator: " · ")
    }

    static let attributeNames: [String: String] = [
        "2.5.4.3": "CN", "2.5.4.6": "C", "2.5.4.7": "L", "2.5.4.8": "ST", "2.5.4.10": "O", "2.5.4.11": "OU",
        "1.2.840.113549.1.9.1": "E", "2.5.4.97": "OI",
    ]

    static func parse(_ der: Data) -> CertificateInfo? {
        guard let certificate = DERNode.parse(der), let tbs = certificate.children.first, tbs.tag == 0x30 else { return nil }
        var fields = tbs.children
        // 版本号（[0] 标签）可有可无。
        if fields.first?.tag == 0xA0 { fields.removeFirst() }
        guard fields.count >= 6 else { return nil }
        let serial = fields[0].content.map { String(format: "%02X", $0) }.joined(separator: ":")
        let issuer = names(fields[2])
        let validity = fields[3].children
        let subject = names(fields[4])
        let spki = fields[5]
        let algorithm = spki.children.first?.children.first?.oid
        let bits = spki.children.count > 1 && spki.children[1].tag == 0x03 ? Data(spki.children[1].content.dropFirst()) : nil
        return CertificateInfo(
            subject: subject,
            issuer: issuer,
            notBefore: validity.first?.date,
            notAfter: validity.count > 1 ? validity[1].date : nil,
            serial: serial,
            publicKeyAlgorithm: algorithm.map { Self.keyAlgorithms[$0] ?? $0 },
            publicKeyBits: bits
        )
    }

    static let keyAlgorithms: [String: String] = [
        "1.2.840.10045.2.1": "椭圆曲线（EC）",
        "1.2.840.113549.1.1.1": "RSA",
        "1.2.840.113549.1.1.10": "RSA-PSS",
        "1.3.101.112": "Ed25519",
    ]

    private static func names(_ node: DERNode) -> [String: String] {
        var result: [String: String] = [:]
        for set in node.children {
            for attribute in set.children where attribute.children.count >= 2 {
                guard let oid = attribute.children[0].oid, let value = attribute.children[1].string else { continue }
                let key = attributeNames[oid] ?? oid
                result[key] = result[key].map { "\($0), \(value)" } ?? value
            }
        }
        return result
    }
}

/// RFC 3161 时间戳凭据：取时间戳服务给的时间，以及签发时间戳的机构名。
nonisolated enum TimestampToken {
    static let tstInfoOID = "1.2.840.113549.1.9.16.1.4"

    static func parse(_ der: Data) -> (time: Date?, authority: String?) {
        guard let token = DERNode.parse(der) else { return (nil, nil) }
        // eContentType 是 TSTInfo，后面跟着 [0] { OCTET STRING { TSTInfo } }。
        var time: Date?
        if let wrapper = token.value(after: tstInfoOID),
           let info = wrapper.first(where: { $0.tag == 0x30 && $0.children.contains { $0.tag == 0x18 } }) {
            time = info.children.first { $0.tag == 0x18 }?.date
        }
        // 证书集合（[0]）里第一张证书的主体：时间戳服务。
        var authority: String?
        if let certificates = token.first(where: { $0.tag == 0xA0 && $0.children.first?.tag == 0x30 && $0.children.first?.children.first?.tag == 0x30 && $0.children.first?.children.count == 3 }),
           let first = certificates.children.first,
           let info = CertificateInfo.parse(reencode(first)) {
            authority = info.subjectName
        }
        return (time, authority)
    }

    /// 把解析出的节点重新写回 DER（只用于整张证书：长度写法和原来一致即可）。
    static func reencode(_ node: DERNode) -> Data {
        var data = Data([node.tag])
        let length = node.content.count
        if length < 0x80 {
            data.append(UInt8(length))
        } else {
            let bytes = withUnsafeBytes(of: UInt32(length).bigEndian, Array.init).drop { $0 == 0 }
            data.append(0x80 | UInt8(bytes.count))
            data.append(contentsOf: bytes)
        }
        data.append(node.content)
        return data
    }
}
