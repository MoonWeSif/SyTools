import CryptoKit
import Foundation
import Security

/// 读取并校验照片里的内容凭证（C2PA）。只读文件，不联网（不取远程清单，证书检查不查吊销）。
nonisolated enum C2PAReader {
    static func read(_ url: URL) -> C2PAReport? {
        // 映射读取：大文件也不会整个读进内存。
        guard let file = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        return read(file: file)
    }

    static func read(file: Data) -> C2PAReport? {
        guard let found = C2PALocator.locate(in: file) else {
            if C2PALocator.containsC2PASignature(file) {
                return C2PAReport(location: "未知位置", manifests: [], activeLabel: nil,
                                  problem: "文件里有内容凭证的数据，但这种文件格式暂不支持解析。")
            }
            return nil
        }
        let store = found.store
        guard let storeBox = JUMBFParser.parse(store).first(where: { $0.type == "jumb" && $0.label == "c2pa" }) else {
            return C2PAReport(location: found.location, manifests: [], activeLabel: nil, problem: "内容凭证的数据结构不完整。")
        }
        let boxes = storeBox.children.filter { $0.type == "jumb" }
        guard !boxes.isEmpty else {
            return C2PAReport(location: found.location, manifests: [], activeLabel: nil, problem: "内容凭证里没有清单。")
        }
        let activeLabel = boxes.last?.label
        let manifests = boxes.map { box in
            parseManifest(box, store: store, file: file, isActive: box.label == activeLabel)
        }
        return C2PAReport(location: found.location, manifests: manifests, activeLabel: activeLabel, problem: nil)
    }

    // MARK: - 清单

    static func parseManifest(_ box: JUMBFBox, store: Data, file: Data, isActive: Bool) -> C2PAManifest {
        let label = box.label ?? "（无标签）"
        let claimBox = box.superbox(labeled: "c2pa.claim.v2") ?? box.superbox(labeled: "c2pa.claim")
        let claimData = claimBox?.child("cbor").map { Data(store[$0.payload]) }
        let claim = claimData.flatMap { try? CBORDecoder.decode($0) }
        let claimVersion = claimBox?.label == "c2pa.claim.v2" ? 2 : 1

        // 断言
        let assertionStore = box.superbox(labeled: "c2pa.assertions")
        let assertionBoxes = assertionStore?.children.filter { $0.type == "jumb" } ?? []
        var assertions: [C2PAAssertion] = []
        var decoded: [String: CBOR] = [:]
        var embeddedFiles: [String: Data] = [:]
        for assertionBox in assertionBoxes {
            let assertionLabel = assertionBox.label ?? "（无标签）"
            if let cborBox = assertionBox.child("cbor") {
                let value = try? CBORDecoder.decode(Data(store[cborBox.payload]))
                if let value { decoded[assertionLabel] = value }
                assertions.append(C2PAAssertion(label: assertionLabel, kind: "CBOR", content: value?.metaValue ?? .string("（无法解析）"), hashMatches: nil))
            } else if let jsonBox = assertionBox.child("json") {
                let object = try? JSONSerialization.jsonObject(with: Data(store[jsonBox.payload]), options: [.fragmentsAllowed])
                assertions.append(C2PAAssertion(label: assertionLabel, kind: "JSON", content: object.map(MetaValue.from) ?? .string("（无法解析）"), hashMatches: nil))
            } else if let dataBox = assertionBox.child("bidb") {
                let bytes = Data(store[dataBox.payload])
                embeddedFiles[assertionLabel] = bytes
                let mediaType = assertionBox.child("bfdb").flatMap { mediaTypeOfFileDescription(Data(store[$0.payload])) }
                assertions.append(C2PAAssertion(
                    label: assertionLabel, kind: "嵌入文件",
                    content: .dictionary([MetaEntry(key: "mediaType", value: .string(mediaType ?? "未知")), MetaEntry(key: "size", value: .data(bytes.count))]),
                    hashMatches: nil
                ))
            } else {
                assertions.append(C2PAAssertion(label: assertionLabel, kind: assertionBox.children.first?.type ?? "未知", content: .string("（这种内容暂不解析）"), hashMatches: nil))
            }
        }

        // 操作记录
        var actions: [C2PAAction] = []
        for (assertionLabel, value) in decoded.sorted(by: { $0.key < $1.key }) where baseLabel(assertionLabel).hasPrefix("c2pa.actions") {
            for item in value["actions"]?.arrayValue ?? [] {
                actions.append(C2PAAction(
                    action: item["action"]?.textValue ?? "（未知操作）",
                    when: item["when"].flatMap(dateValue),
                    softwareAgent: agentName(item["softwareAgent"]),
                    digitalSourceType: item["digitalSourceType"]?.textValue,
                    description: item["description"]?.textValue,
                    parameters: item["parameters"]?.metaValue
                ))
            }
        }

        // 原始素材
        let ingredients: [C2PAIngredient] = decoded.sorted(by: { $0.key < $1.key })
            .filter { baseLabel($0.key).hasPrefix("c2pa.ingredient") }
            .map { _, value in
                let manifestURL = value["activeManifest"]?["url"]?.textValue ?? value["c2pa_manifest"]?["url"]?.textValue
                return C2PAIngredient(
                    title: value["dc:title"]?.textValue ?? value["title"]?.textValue,
                    format: value["dc:format"]?.textValue ?? value["format"]?.textValue,
                    relationship: value["relationship"]?.textValue,
                    manifestLabel: manifestURL.flatMap(manifestLabel(fromURL:)),
                    hasThumbnail: value["thumbnail"] != nil
                )
            }

        // 作者（作品信息）
        var authors: [String] = []
        if let work = assertions.first(where: { baseLabel($0.label) == "stds.schema-org.CreativeWork" })?.content {
            let author = work["author"]
            for item in author?.arrayValue ?? (author.map { [$0] } ?? []) {
                if let name = item["name"]?.stringValue ?? item.stringValue { authors.append(name) }
            }
        }

        let thumbnail = embeddedFiles.first { baseLabel($0.key).hasPrefix("c2pa.thumbnail.claim") }?.value
        let signatureBox = box.superbox(labeled: "c2pa.signature")
        let signatureData = signatureBox?.child("cbor").map { Data(store[$0.payload]) }
        let cose = signatureData.flatMap(COSESign1.init)

        var manifest = C2PAManifest(
            label: label,
            claimVersion: claimVersion,
            generator: generator(claim),
            title: claim?["dc:title"]?.textValue ?? claim?["title"]?.textValue,
            format: claim?["dc:format"]?.textValue,
            instanceID: claim?["instanceID"]?.textValue ?? claim?["instance_id"]?.textValue,
            assertions: assertions,
            actions: actions,
            ingredients: ingredients,
            authors: authors,
            signature: cose?.summary,
            thumbnail: thumbnail,
            validation: .unchecked
        )
        manifest.validation = validate(
            manifest: &manifest, claim: claim, claimData: claimData, cose: cose,
            assertionBoxes: assertionBoxes, decoded: decoded, store: store, file: file, isActive: isActive
        )
        return manifest
    }

    // MARK: - 校验

    static func validate(
        manifest: inout C2PAManifest, claim: CBOR?, claimData: Data?, cose: COSESign1?,
        assertionBoxes: [JUMBFBox], decoded: [String: CBOR], store: Data, file: Data, isActive: Bool
    ) -> C2PAValidation {
        var result = C2PAValidation.unchecked
        let defaultAlgorithm = claim?["alg"]?.textValue ?? "sha256"

        // 1. 签名
        if let cose, let claimData {
            result.signature = cose.verify(payload: claimData)
        } else {
            result.signature = .failed(claimData == nil ? "清单里没有声明，无法校验签名" : "清单里没有签名")
        }

        // 2. 断言哈希：声明里登记的每个断言，和实际内容逐个核对。
        let references = (claim?["assertions"]?.arrayValue ?? [])
            + (claim?["created_assertions"]?.arrayValue ?? [])
            + (claim?["gathered_assertions"]?.arrayValue ?? [])
        if !references.isEmpty {
            var mismatched: [String] = []
            var checked = 0
            for reference in references {
                guard let url = reference["url"]?.textValue, let expected = reference["hash"]?.bytesValue else { continue }
                let target = url.components(separatedBy: "c2pa.assertions/").last ?? url
                guard let assertionBox = assertionBoxes.first(where: { $0.label == target }) else {
                    mismatched.append(target)
                    continue
                }
                let algorithm = reference["alg"]?.textValue ?? defaultAlgorithm
                checked += 1
                // 哈希覆盖断言超级盒子的内容（描述盒子和内容盒子），不含超级盒子自己的头部（LBox、TBox）。
                // 2026-12-11 用官方样张核对过：12 份清单全部吻合，被改过声明的那份（E-clm）准确报出。
                let matches = digest(algorithm, Data(store[assertionBox.payload])) == expected
                if let index = manifest.assertions.firstIndex(where: { $0.label == target }) {
                    manifest.assertions[index].hashMatches = matches
                }
                if !matches { mismatched.append(target) }
            }
            if !mismatched.isEmpty {
                result.assertions = .failed("\(mismatched.count) 个断言和声明不一致：\(mismatched.joined(separator: "、"))")
            } else if checked > 0 {
                result.assertions = .passed("\(checked) 个断言都和声明一致")
            }
        }

        // 3. 内容哈希：只对当前清单有意义（较早的清单对应编辑前的文件）。
        let hashLabels = decoded.keys.map(baseLabel)
        if !isActive {
            result.content = .notChecked("这是较早的清单，对应编辑前的文件，不校验内容")
        } else if let entry = decoded.first(where: { baseLabel($0.key) == "c2pa.hash.data" })?.value {
            result.content = verifyDataHash(entry, file: file, defaultAlgorithm: defaultAlgorithm)
        } else if hashLabels.contains(where: { $0.hasPrefix("c2pa.hash.bmff") }) {
            result.content = .notChecked("HEIC、AVIF、视频这类格式的内容哈希（c2pa.hash.bmff）暂不支持校验")
        } else if hashLabels.contains(where: { $0.hasPrefix("c2pa.hash.boxes") || $0.hasPrefix("c2pa.hash.collection") }) {
            result.content = .notChecked("这种内容哈希（分块哈希）暂不支持校验")
        } else {
            result.content = .notChecked("清单里没有内容哈希（只更新了信息的清单就没有）")
        }

        // 4. 证书
        if let cose {
            result.certificate = cose.evaluateTrust()
        }
        return result
    }

    /// c2pa.hash.data：跳过「排除范围」（清单自己占的地方）后，对整个文件算哈希。
    static func verifyDataHash(_ assertion: CBOR, file: Data, defaultAlgorithm: String) -> C2PAValidation.Status {
        guard let expected = assertion["hash"]?.bytesValue else { return .notChecked("内容哈希里没有哈希值") }
        let algorithm = assertion["alg"]?.textValue ?? defaultAlgorithm
        let exclusions = (assertion["exclusions"]?.arrayValue ?? []).compactMap { item -> Range<Int>? in
            guard let start = item["start"]?.intValue, let length = item["length"]?.intValue, start >= 0, length >= 0 else { return nil }
            return start..<start + length
        }.sorted { $0.lowerBound < $1.lowerBound }
        var hasher = AnyHasher(algorithm)
        guard hasher != nil else { return .notChecked("不认识的哈希算法：\(algorithm)") }
        var cursor = 0
        for exclusion in exclusions {
            let end = min(exclusion.lowerBound, file.count)
            if cursor < end { hasher?.update(file[cursor..<end]) }
            cursor = max(cursor, min(exclusion.upperBound, file.count))
        }
        if cursor < file.count { hasher?.update(file[cursor..<file.count]) }
        return hasher?.finalize() == expected
            ? .passed("文件内容和签名时一致（\(algorithm.uppercased())）")
            : .failed("文件内容和签名时不一致：签名之后文件被改过")
    }

    // MARK: - 小工具

    /// 「c2pa.ingredient__1」→「c2pa.ingredient」：同类断言有多个时带的编号。
    static func baseLabel(_ label: String) -> String {
        label.components(separatedBy: "__").first ?? label
    }

    /// 「self#jumbf=/c2pa/urn:uuid:…」→「urn:uuid:…」
    static func manifestLabel(fromURL url: String) -> String? {
        guard let range = url.range(of: "/c2pa/") else { return nil }
        return url[range.upperBound...].split(separator: "/").first.map(String.init)
    }

    static func generator(_ claim: CBOR?) -> String? {
        guard let claim else { return nil }
        let info = claim["claim_generator_info"]
        let first = info?.arrayValue?.first ?? info
        if let name = first?["name"]?.textValue {
            return [name, first?["version"]?.textValue].compactMap { $0 }.joined(separator: " ")
        }
        return claim["claim_generator"]?.textValue
    }

    static func agentName(_ value: CBOR?) -> String? {
        guard let value else { return nil }
        if let text = value.textValue { return text }
        if let name = value["name"]?.textValue {
            return [name, value["version"]?.textValue].compactMap { $0 }.joined(separator: " ")
        }
        return nil
    }

    static func dateValue(_ value: CBOR) -> Date? {
        if let text = value.textValue { return ISO8601DateFormatter.flexible(text) }
        if case let .date(date) = value.metaValue { return date }
        return nil
    }

    /// 嵌入文件描述盒子（bfdb）：开关(1) 媒体类型（以 0 结尾）……
    static func mediaTypeOfFileDescription(_ data: Data) -> String? {
        guard data.count > 1 else { return nil }
        let body = data.dropFirst()
        let end = body.firstIndex(of: 0) ?? body.endIndex
        return String(decoding: body[..<end], as: UTF8.self)
    }

    static func digest(_ algorithm: String, _ data: Data) -> Data? {
        var hasher = AnyHasher(algorithm)
        hasher?.update(data)
        return hasher?.finalize()
    }
}

/// SHA-256 / 384 / 512 三选一，可以分段喂数据。
nonisolated struct AnyHasher {
    private enum Kind { case sha256(SHA256), sha384(SHA384), sha512(SHA512) }
    private var kind: Kind

    init?(_ algorithm: String) {
        switch algorithm.lowercased().replacingOccurrences(of: "-", with: "") {
        case "sha256": kind = .sha256(SHA256())
        case "sha384": kind = .sha384(SHA384())
        case "sha512": kind = .sha512(SHA512())
        default: return nil
        }
    }

    mutating func update<D: DataProtocol>(_ data: D) {
        switch kind {
        case var .sha256(hasher): hasher.update(data: data); kind = .sha256(hasher)
        case var .sha384(hasher): hasher.update(data: data); kind = .sha384(hasher)
        case var .sha512(hasher): hasher.update(data: data); kind = .sha512(hasher)
        }
    }

    func finalize() -> Data {
        switch kind {
        case let .sha256(hasher): Data(hasher.finalize())
        case let .sha384(hasher): Data(hasher.finalize())
        case let .sha512(hasher): Data(hasher.finalize())
        }
    }

}

/// COSE_Sign1（RFC 9052）：C2PA 的签名。声明（claim）是不随附的载荷。
nonisolated struct COSESign1 {
    let protectedHeader: Data
    let protectedMap: CBOR
    let unprotectedMap: CBOR
    let payload: Data?
    let signature: Data
    let algorithmID: Int?
    let chain: [Data]

    init?(_ data: Data) {
        guard let value = try? CBORDecoder.decode(data), let items = value.untagged.arrayValue, items.count == 4,
              let protectedHeader = items[0].bytesValue, let signature = items[3].bytesValue else { return nil }
        self.protectedHeader = protectedHeader
        protectedMap = protectedHeader.isEmpty ? .map([]) : ((try? CBORDecoder.decode(protectedHeader)) ?? .map([]))
        unprotectedMap = items[1]
        payload = items[2].bytesValue
        self.signature = signature
        algorithmID = protectedMap[1]?.intValue ?? unprotectedMap[1]?.intValue
        // 证书链：标签 33（x5chain），旧版本也有写成文字 "x5chain" 的。单张证书时是字节串，多张时是数组。
        let chainValue = protectedMap[33] ?? unprotectedMap[33] ?? protectedMap["x5chain"] ?? unprotectedMap["x5chain"]
        if let single = chainValue?.bytesValue {
            chain = [single]
        } else {
            chain = chainValue?.arrayValue?.compactMap(\.bytesValue) ?? []
        }
    }

    var algorithmName: String {
        switch algorithmID {
        case -7: "ES256"
        case -35: "ES384"
        case -36: "ES512"
        case -37: "PS256"
        case -38: "PS384"
        case -39: "PS512"
        case -8: "Ed25519"
        case let id?: "算法 \(id)"
        case nil: "未知"
        }
    }

    /// 时间戳服务给的签名时间（sigTst / sigTst2 里的 RFC 3161 凭据）。
    var timestamp: (time: Date?, authority: String?) {
        let container = unprotectedMap["sigTst2"] ?? unprotectedMap["sigTst"] ?? protectedMap["sigTst2"] ?? protectedMap["sigTst"]
        guard let token = container?["tstTokens"]?.arrayValue?.first?["val"]?.bytesValue else { return (nil, nil) }
        return TimestampToken.parse(token)
    }

    var summary: C2PASignature {
        let stamp = timestamp
        return C2PASignature(
            algorithm: algorithmName,
            certificates: chain.compactMap(CertificateInfo.parse),
            timestamp: stamp.time,
            timestampAuthority: stamp.authority
        )
    }

    /// 要签名的数据：["Signature1", 受保护头, 空的外部数据, 载荷]。
    func signedData(payload claim: Data) -> Data {
        CBOREncoder.encode(.array([.text("Signature1"), .bytes(protectedHeader), .bytes(Data()), .bytes(payload ?? claim)]))
    }

    func verify(payload claim: Data) -> C2PAValidation.Status {
        guard let leaf = chain.first, let certificate = SecCertificateCreateWithData(nil, leaf as CFData) else {
            return .failed("签名里没有证书，无法校验")
        }
        let message = signedData(payload: claim)
        let valid: Bool?
        switch algorithmID {
        case -7, -35, -36:
            valid = verifyECDSA(certificate: certificate, message: message)
        case -37, -38, -39:
            let algorithm: SecKeyAlgorithm = algorithmID == -37 ? .rsaSignatureMessagePSSSHA256
                : algorithmID == -38 ? .rsaSignatureMessagePSSSHA384 : .rsaSignatureMessagePSSSHA512
            if let key = Self.rsaPublicKey(certificate: certificate, der: leaf) {
                valid = SecKeyVerifySignature(key, algorithm, message as CFData, signature as CFData, nil)
            } else {
                valid = nil
            }
        case -8:
            if let bits = CertificateInfo.parse(leaf)?.publicKeyBits, let key = try? Curve25519.Signing.PublicKey(rawRepresentation: bits) {
                valid = key.isValidSignature(signature, for: message)
            } else {
                valid = nil
            }
        default:
            return .notChecked("签名算法（\(algorithmName)）暂不支持校验")
        }
        switch valid {
        case true?: return .passed("签名完整（\(algorithmName)）")
        case false?: return .failed("签名不对：签名之后清单被改过，或者签名是伪造的")
        case nil: return .notChecked("读不出证书里的公钥，无法校验签名")
        }
    }

    /// RSA 公钥。公钥标成 RSA-PSS（1.2.840.113549.1.1.10）的证书，系统的 SecCertificateCopyKey 取不出来
    /// （C2PA 官方样张就是这样），这时直接用证书里的 RSAPublicKey（PKCS#1）建一个公钥。
    static func rsaPublicKey(certificate: SecCertificate, der: Data) -> SecKey? {
        if let key = SecCertificateCopyKey(certificate) { return key }
        guard let bits = CertificateInfo.parse(der)?.publicKeyBits else { return nil }
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        return SecKeyCreateWithData(bits as CFData, attributes as CFDictionary, nil)
    }

    private func verifyECDSA(certificate: SecCertificate, message: Data) -> Bool? {
        guard let key = SecCertificateCopyKey(certificate),
              let x963 = SecKeyCopyExternalRepresentation(key, nil) as Data? else { return nil }
        // COSE 的 ECDSA 签名是 r‖s 原始写法；个别实现写成 DER，两种都试。
        switch algorithmID {
        case -7:
            guard let publicKey = try? P256.Signing.PublicKey(x963Representation: x963) else { return nil }
            if let raw = try? P256.Signing.ECDSASignature(rawRepresentation: signature) { return publicKey.isValidSignature(raw, for: message) }
            if let der = try? P256.Signing.ECDSASignature(derRepresentation: signature) { return publicKey.isValidSignature(der, for: message) }
        case -35:
            guard let publicKey = try? P384.Signing.PublicKey(x963Representation: x963) else { return nil }
            if let raw = try? P384.Signing.ECDSASignature(rawRepresentation: signature) { return publicKey.isValidSignature(raw, for: message) }
            if let der = try? P384.Signing.ECDSASignature(derRepresentation: signature) { return publicKey.isValidSignature(der, for: message) }
        case -36:
            guard let publicKey = try? P521.Signing.PublicKey(x963Representation: x963) else { return nil }
            if let raw = try? P521.Signing.ECDSASignature(rawRepresentation: signature) { return publicKey.isValidSignature(raw, for: message) }
            if let der = try? P521.Signing.ECDSASignature(derRepresentation: signature) { return publicKey.isValidSignature(der, for: message) }
        default:
            return nil
        }
        return false
    }

    /// 证书：签名时是否在有效期内；系统是否信任（不联网查吊销）。
    func evaluateTrust() -> C2PAValidation.Status {
        let certificates = chain.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        guard !certificates.isEmpty, let leaf = chain.first.flatMap(CertificateInfo.parse) else {
            return .notChecked("签名里没有证书")
        }
        let signingTime = timestamp.time
        let checkDate = signingTime ?? Date()
        if let notBefore = leaf.notBefore, let notAfter = leaf.notAfter, !(notBefore...notAfter).contains(checkDate) {
            return .failed(signingTime != nil ? "签名时证书不在有效期内" : "证书已经不在有效期内（文件里没有签名时间）")
        }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(certificates as CFArray, SecPolicyCreateBasicX509(), &trust) == errSecSuccess, let trust else {
            return .notChecked("无法检查证书")
        }
        SecTrustSetNetworkFetchAllowed(trust, false)
        SecTrustSetVerifyDate(trust, checkDate as CFDate)
        if SecTrustEvaluateWithError(trust, nil) {
            return .passed("证书由系统信任的机构签发：\(leaf.issuerName)")
        }
        return .warning("证书由「\(leaf.issuerName)」签发，这家机构不在系统的信任列表里。C2PA 用自己的信任列表，这很常见，不代表是伪造的。")
    }
}
