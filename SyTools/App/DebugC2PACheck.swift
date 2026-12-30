#if DEBUG
import Foundation

/// --c2pa-check <文件|文件|…>：读每个文件的内容凭证，打出清单、操作、素材、签名和各项校验结果。
@MainActor
enum DebugC2PACheck {
    static func run(paths: [String]) async {
        for path in paths {
            let url = URL(fileURLWithPath: path)
            let report = await Task.detached { C2PAReader.read(url) }.value
            log("━━ \(url.lastPathComponent)")
            guard let report else { log("  没有内容凭证"); continue }
            log("  位置：\(report.location)；清单 \(report.manifests.count) 份\(report.problem.map { "；问题：\($0)" } ?? "")")
            for manifest in report.manifests {
                let mark = manifest.label == report.activeLabel ? "★" : "·"
                log("  \(mark) \(manifest.label) v\(manifest.claimVersion) 工具=\(manifest.generator ?? "-") 标题=\(manifest.title ?? "-") 格式=\(manifest.format ?? "-")")
                if let signature = manifest.signature {
                    log("    签名 \(signature.algorithm) 签名者=\(signature.signer?.subjectName ?? "-") 颁发者=\(signature.signer?.issuerName ?? "-") 证书 \(signature.certificates.count) 张 时间=\(signature.timestamp.map { "\($0)" } ?? "-") 时间戳服务=\(signature.timestampAuthority ?? "-")")
                }
                for action in manifest.actions {
                    log("    操作 \(action.action) 工具=\(action.softwareAgent ?? "-") 来源=\(action.digitalSourceType ?? "-") 时间=\(action.when.map { "\($0)" } ?? "-")")
                }
                for ingredient in manifest.ingredients {
                    log("    素材 \(ingredient.title ?? "-") \(ingredient.format ?? "") 关系=\(ingredient.relationship ?? "-") 清单=\(ingredient.manifestLabel ?? "无")")
                }
                if !manifest.authors.isEmpty { log("    作者 \(manifest.authors.joined(separator: "、"))") }
                log("    断言 " + manifest.assertions.map { "\($0.label)\($0.hashMatches == true ? "✓" : $0.hashMatches == false ? "✗" : "")" }.joined(separator: " "))
                if let thumbnail = manifest.thumbnail { log("    缩略图 \(thumbnail.count) 字节") }
                let v = manifest.validation
                log("    校验：签名[\(tag(v.signature))] 内容[\(tag(v.content))] 断言[\(tag(v.assertions))] 证书[\(tag(v.certificate))] → \(tag(v.overall))")
            }
        }
        log("结束")
    }

    private static func tag(_ status: C2PAValidation.Status) -> String {
        switch status {
        case let .passed(text): "通过：\(text)"
        case let .failed(text): "失败：\(text)"
        case let .warning(text): "提醒：\(text.prefix(40))"
        case let .notChecked(text): "未校验：\(text)"
        }
    }

    private static func log(_ message: String) {
        NSLog("SyTools c2pa-check: \(message)")
    }
}
#endif
