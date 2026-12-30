import AppKit
import SwiftUI

/// 内容凭证（C2PA）卡片：来源、签名方、时间、工具、操作记录、素材，校验分项写结论；断言、证书、历史清单可以展开。
struct C2PACard: View {
    let report: C2PAReport
    @Bindable var model: ExifViewerModel
    let documentID: String

    private func expansion(_ part: String) -> Binding<Bool> {
        Binding(
            get: { model.expandedC2PA.contains("\(documentID)/\(part)") },
            set: { if $0 { model.expandedC2PA.insert("\(documentID)/\(part)") } else { model.expandedC2PA.remove("\(documentID)/\(part)") } }
        )
    }

    private var manifest: C2PAManifest? {
        model.shownManifest[documentID].flatMap(report.manifest(labeled:)) ?? report.active
    }

    private var isActive: Bool { manifest?.label == report.activeLabel }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let problem = report.problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            if let manifest {
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 9) {
                        facts(manifest)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if let data = manifest.thumbnail, let image = NSImage(data: data) {
                        VStack(spacing: 4) {
                            Image(nsImage: image)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(maxWidth: 150, maxHeight: 150)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            Text("签名时的缩略图")
                                .font(AppFont.secondary)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Divider()
                validation(manifest)
                disclosures(manifest)
            }
        }
        .padding(16)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(borderColor.opacity(0.35), lineWidth: 1)
        )
    }

    private var borderColor: Color {
        switch manifest?.validation.overall {
        case .failed?: .red
        case .passed?: .green
        default: .secondary
        }
    }

    // MARK: - 标题

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.seal.fill")
                .foregroundStyle(.tint)
            Text("内容凭证（C2PA）")
                .font(AppFont.sectionTitle)
            if !isActive {
                Text("较早的清单")
                    .font(AppFont.meta)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
                Button("回到当前清单") { model.shownManifest[documentID] = nil }
                    .buttonStyle(.link)
                    .font(AppFont.secondary)
            }
            Spacer()
            if let manifest {
                StatusBadge(status: manifest.validation.overall)
            }
        }
    }

    // MARK: - 主要信息

    @ViewBuilder
    private func facts(_ manifest: C2PAManifest) -> some View {
        let sources = manifest.actions.compactMap(\.digitalSourceType)
        if let source = sources.first(where: ExifFields.isAIGenerated) ?? sources.first {
            let isAI = ExifFields.isAIGenerated(source)
            fact("来源", ExifFields.digitalSourceTypeName(source) ?? source, detail: source.split(separator: "/").last.map(String.init),
                 color: isAI ? .purple : nil, symbol: isAI ? "sparkles" : nil)
        }
        if let signature = manifest.signature {
            if let signer = signature.signer {
                fact("签名方", signer.subjectName, detail: "证书由 \(signer.issuerName) 颁发")
            }
            if let time = signature.timestamp {
                fact("签名时间", ExifFormatter.localDate(time), detail: signature.timestampAuthority.map { "时间戳服务：\($0)" })
            } else {
                fact("签名时间", "没有时间戳", detail: "签名里没有第三方时间戳服务给的时间")
            }
        }
        if let generator = manifest.generator { fact("生成工具", generator) }
        if let title = manifest.title { fact("标题", title, detail: manifest.format) }
        if !manifest.authors.isEmpty { fact("作者", manifest.authors.joined(separator: "、")) }
        if !manifest.actions.isEmpty {
            labeled("操作记录") {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(manifest.actions.enumerated()), id: \.offset) { index, action in
                        actionLine(index: index, action: action)
                    }
                }
            }
        }
        if !manifest.ingredients.isEmpty {
            labeled("原始素材") {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(manifest.ingredients.enumerated()), id: \.offset) { _, ingredient in
                        ingredientLine(ingredient)
                    }
                }
            }
        }
    }

    private func fact(_ label: String, _ value: String, detail: String? = nil, color: Color? = nil, symbol: String? = nil) -> some View {
        labeled(label) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    if let symbol { Image(systemName: symbol).foregroundStyle(color ?? .primary) }
                    Text(value)
                        .fontWeight(color != nil ? .semibold : .regular)
                        .foregroundStyle(color ?? .primary)
                        .textSelection(.enabled)
                }
                if let detail {
                    Text(detail)
                        .font(AppFont.secondary)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func labeled<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)
            content()
                .font(.callout)
        }
    }

    private func actionLine(index: Int, action: C2PAAction) -> some View {
        var detail: [String] = []
        if let source = action.digitalSourceType.flatMap(ExifFields.digitalSourceTypeName) { detail.append(source) }
        if let agent = action.softwareAgent { detail.append(agent) }
        if let when = action.when { detail.append(ExifFormatter.localDate(when)) }
        if let description = action.description { detail.append(description) }
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("\(index + 1)")
                .font(AppFont.meta.monospacedDigit().weight(.semibold))
                .frame(width: 16, height: 16)
                .background(.quaternary, in: Circle())
            Text(C2PAText.actionName(action.action))
                .fontWeight(.medium)
            if !detail.isEmpty {
                Text(detail.joined(separator: " · "))
                    .foregroundStyle(.secondary)
            }
            Text(action.action)
                .font(AppFont.metaMono)
                .foregroundStyle(.secondary)
        }
        .textSelection(.enabled)
    }

    private func ingredientLine(_ ingredient: C2PAIngredient) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "photo.on.rectangle")
                .foregroundStyle(.secondary)
            Text(ingredient.title ?? "未命名")
            if let relationship = ingredient.relationship {
                Text(ExifFields.ingredientRelationships[relationship] ?? relationship)
                    .font(AppFont.meta)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
            }
            if let label = ingredient.manifestLabel, report.manifest(labeled: label) != nil {
                Button("自带凭证 · 查看") { model.shownManifest[documentID] = label }
                    .buttonStyle(.link)
                    .font(AppFont.secondary)
            } else {
                Text("没有凭证")
                    .font(AppFont.secondary)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - 校验

    private func validation(_ manifest: C2PAManifest) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("校验")
                .font(AppFont.subsectionTitle)
            statusLine("签名", manifest.validation.signature)
            statusLine("内容", manifest.validation.content)
            statusLine("断言", manifest.validation.assertions)
            statusLine("证书", manifest.validation.certificate)
            Text("在本机校验，不联网：不取远程清单，也不查证书是否被吊销。")
                .font(AppFont.secondary)
                .foregroundStyle(.secondary)
        }
    }

    private func statusLine(_ label: String, _ status: C2PAValidation.Status) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            StatusIcon(status: status)
            Text(label)
                .font(.callout.weight(.medium))
                .frame(width: 36, alignment: .leading)
            Text(status.message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    // MARK: - 展开的详细信息

    @ViewBuilder
    private func disclosures(_ manifest: C2PAManifest) -> some View {
        ExpandableRow(title: "全部断言（\(manifest.assertions.count)）", isExpanded: expansion("assertions")) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(manifest.assertions) { assertion in
                    assertionView(assertion)
                }
            }
        }
        if let signature = manifest.signature, !signature.certificates.isEmpty {
            ExpandableRow(title: "证书详情（\(signature.certificates.count)）", isExpanded: expansion("certificates")) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("签名算法：\(signature.algorithm)")
                        .font(.callout)
                    ForEach(Array(signature.certificates.enumerated()), id: \.offset) { index, certificate in
                        certificateView(certificate, role: index == 0 ? "签名者" : "中间证书 \(index)")
                    }
                }
            }
        }
        if report.manifests.count > 1 {
            ExpandableRow(title: "全部清单（\(report.manifests.count)）", isExpanded: expansion("history")) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(report.manifests.reversed()) { item in
                        historyLine(item)
                    }
                }
            }
        }
        Text("位置：\(report.location) · 清单编号：\(manifest.label)")
            .font(AppFont.secondary)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
    }

    private func assertionView(_ assertion: C2PAAssertion) -> some View {
        let row = C2PAText.localize(ExifPresenter.makeRow(id: "c2pa/\(assertion.label)", key: assertion.label, value: assertion.content, spec: nil, siblings: []))
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(ExifFields.c2paAssertionName(assertion.label))
                    .font(.callout.weight(.medium))
                Text(assertion.label)
                    .font(AppFont.metaMono)
                    .foregroundStyle(.secondary)
                Text(assertion.kind)
                    .font(AppFont.meta)
                    .foregroundStyle(.secondary)
                Spacer()
                switch assertion.hashMatches {
                case true?: Label("哈希一致", systemImage: "checkmark.circle.fill").font(AppFont.secondary).foregroundStyle(.green)
                case false?: Label("哈希不一致", systemImage: "xmark.octagon.fill").font(AppFont.secondary).foregroundStyle(.red)
                case nil: EmptyView()
                }
            }
            if row.children.isEmpty {
                ExifRowView(row: row, model: model, indent: 0)
            } else {
                ForEach(row.children) { child in
                    ExifRowView(row: child, model: model, indent: 0)
                }
            }
        }
        .padding(8)
        .background(.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func certificateView(_ certificate: CertificateInfo, role: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(role).font(AppFont.secondary.weight(.semibold)).foregroundStyle(.secondary)
            certificateLine("主体", certificate.subject.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))
            certificateLine("颁发者", certificate.issuer.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))
            if let notBefore = certificate.notBefore, let notAfter = certificate.notAfter {
                certificateLine("有效期", "\(ExifFormatter.localDate(notBefore)) 至 \(ExifFormatter.localDate(notAfter))")
            }
            if let algorithm = certificate.publicKeyAlgorithm { certificateLine("公钥", algorithm) }
            certificateLine("序列号", certificate.serial)
        }
        .padding(8)
        .background(.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func certificateLine(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).font(AppFont.secondary).foregroundStyle(.secondary).frame(width: 48, alignment: .leading)
            Text(value).font(AppFont.secondaryMono).textSelection(.enabled)
        }
    }

    private func historyLine(_ item: C2PAManifest) -> some View {
        let isShown = item.label == manifest?.label
        return Button {
            model.shownManifest[documentID] = item.label == report.activeLabel ? nil : item.label
        } label: {
            HStack(spacing: 8) {
                StatusIcon(status: item.validation.overall)
                VStack(alignment: .leading, spacing: 1) {
                    Text((item.title ?? "未命名") + (item.label == report.activeLabel ? "（当前）" : ""))
                        .fontWeight(isShown ? .semibold : .regular)
                    Text([item.generator, item.signature?.timestamp.map(ExifFormatter.localDate)].compactMap { $0 }.joined(separator: " · "))
                        .font(AppFont.secondary)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(6)
        .background(isShown ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

/// 可以展开的一行：整行都能点（系统的 DisclosureGroup 只有左边的小箭头能点，不好点中）。
private struct ExpandableRow<Content: View>: View {
    let title: String
    @Binding var isExpanded: Bool
    @ViewBuilder let content: () -> Content
    @State private var isHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy(duration: 0.2)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 12)
                    Text(title)
                        .font(.callout.weight(.medium))
                    Spacer()
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .background(isHovering ? Color.primary.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { isHovering = $0 }
            .accessibilityValue(isExpanded ? "已展开" : "已收起")

            if isExpanded {
                content()
                    .padding(.leading, 18)
            }
        }
    }
}

private struct StatusIcon: View {
    let status: C2PAValidation.Status

    var body: some View {
        switch status {
        case .passed: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        case .warning: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .notChecked: Image(systemName: "minus.circle").foregroundStyle(.secondary)
        }
    }
}

private struct StatusBadge: View {
    let status: C2PAValidation.Status

    var body: some View {
        HStack(spacing: 4) {
            StatusIcon(status: status)
            Text(status.message)
                .font(.callout.weight(.medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(color.opacity(0.12), in: Capsule())
    }

    private var color: Color {
        switch status {
        case .passed: .green
        case .failed: .red
        case .warning: .orange
        case .notChecked: .secondary
        }
    }
}
