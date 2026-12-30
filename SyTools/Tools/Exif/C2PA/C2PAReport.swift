import Foundation

/// 一张照片里的内容凭证（C2PA）。清单可能有好几份（每编辑、导出一次加一份），最后一份是「当前清单」。
nonisolated struct C2PAReport: Sendable {
    /// 在文件里的位置（JPEG 的 APP11 段……）。
    var location: String
    var manifests: [C2PAManifest]
    /// 当前清单（仓库里的最后一份）的标签。
    var activeLabel: String?
    /// 解析出问题时的说明（数据损坏、格式暂不支持）。
    var problem: String?

    var active: C2PAManifest? { manifests.first { $0.label == activeLabel } ?? manifests.last }

    func manifest(labeled label: String) -> C2PAManifest? { manifests.first { $0.label == label } }
}

nonisolated struct C2PAManifest: Sendable, Identifiable {
    var id: String { label }
    var label: String
    /// 声明的版本：1（c2pa.claim）或 2（c2pa.claim.v2）。
    var claimVersion: Int
    /// 生成工具：「Adobe Photoshop 26.0」「ChatGPT」……
    var generator: String?
    var title: String?
    var format: String?
    var instanceID: String?
    var assertions: [C2PAAssertion]
    var actions: [C2PAAction]
    var ingredients: [C2PAIngredient]
    /// 作品信息（stds.schema-org.CreativeWork）里的作者。
    var authors: [String]
    var signature: C2PASignature?
    /// 签名时留下的缩略图（c2pa.thumbnail.claim.*）。
    var thumbnail: Data?
    var validation: C2PAValidation
}

nonisolated struct C2PAAssertion: Sendable, Identifiable {
    var id: String { label }
    /// c2pa.actions.v2、c2pa.hash.data、stds.schema-org.CreativeWork……
    var label: String
    /// cbor、json、嵌入文件（缩略图）。
    var kind: String
    var content: MetaValue
    /// 声明里登记的哈希和实际内容是否一致；声明里没登记时为 nil。
    var hashMatches: Bool?
}

nonisolated struct C2PAAction: Sendable {
    var action: String
    var when: Date?
    var softwareAgent: String?
    var digitalSourceType: String?
    var description: String?
    /// 其他参数（显示在展开的子行里）。
    var parameters: MetaValue?
}

nonisolated struct C2PAIngredient: Sendable {
    var title: String?
    var format: String?
    /// parentOf（原图）、componentOf（组成部分）、inputTo（输入）。
    var relationship: String?
    /// 素材自带的清单（在同一个仓库里的标签）。
    var manifestLabel: String?
    var hasThumbnail: Bool
}

nonisolated struct C2PASignature: Sendable {
    /// COSE 算法：ES256、PS256、Ed25519……
    var algorithm: String
    /// 证书链：第一张是签名者，后面是中间证书。
    var certificates: [CertificateInfo]
    /// 时间戳服务给的签名时间。
    var timestamp: Date?
    var timestampAuthority: String?

    var signer: CertificateInfo? { certificates.first }
}

/// 校验结果：分开写，不混成一个笼统的「有效」。
nonisolated struct C2PAValidation: Sendable {
    enum Status: Sendable, Equatable {
        case passed(String)
        case failed(String)
        /// 不是错误，但要提醒（证书不在系统信任列表里）。
        case warning(String)
        /// 没有校验（格式暂不支持、缺数据）。
        case notChecked(String)

        var message: String {
            switch self {
            case let .passed(text), let .failed(text), let .warning(text), let .notChecked(text): text
            }
        }
    }

    /// 签名完整：用证书公钥验证 COSE 签名。
    var signature: Status
    /// 内容未被改动：文件内容的哈希。
    var content: Status
    /// 各断言的哈希。
    var assertions: Status
    /// 证书是否被系统信任、签名时是否在有效期内。
    var certificate: Status

    static let unchecked = C2PAValidation(
        signature: .notChecked("没有签名"), content: .notChecked("没有内容哈希"),
        assertions: .notChecked("没有断言"), certificate: .notChecked("没有证书")
    )

    /// 总体结论（卡片右上角）：签名或内容有一项失败就是失败。
    var overall: Status {
        for status in [signature, content, assertions] {
            if case .failed = status { return .failed("校验没有通过") }
        }
        if case .passed = signature {
            if case .passed = content { return .passed("签名有效") }
            return .passed("签名有效（内容未全部校验）")
        }
        return .notChecked("没有完成校验")
    }
}
