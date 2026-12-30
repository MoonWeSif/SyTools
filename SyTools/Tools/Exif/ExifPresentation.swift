import Foundation
import UniformTypeIdentifiers

/// 详细信息里的一行。
nonisolated struct ExifRow: Identifiable, Sendable, Equatable {
    var id: String
    /// 中文名；没有中文名时是原字段名。
    var label: String
    /// 原字段名（灰色小字）。
    var key: String
    /// 读得懂的值。
    var value: String
    /// 原始值（「显示原始值」、复制、搜索）。
    var raw: String
    /// 有没有中文名（没有的用等宽字体显示字段名）。
    var isKnown: Bool
    /// 结构、列表的子行。
    var children: [ExifRow] = []

    func matches(_ query: String) -> Bool {
        [label, key, value, raw].contains { $0.localizedCaseInsensitiveContains(query) }
            || children.contains { $0.matches(query) }
    }

    /// 只保留匹配的子行（自己匹配时保留全部）。
    func filtered(_ query: String) -> ExifRow? {
        if [label, key, value, raw].contains(where: { $0.localizedCaseInsensitiveContains(query) }) { return self }
        let kept = children.compactMap { $0.filtered(query) }
        guard !kept.isEmpty else { return nil }
        var copy = self
        copy.children = kept
        return copy
    }
}

/// 一组（或组里的小组）。
nonisolated struct ExifSection: Identifiable, Sendable {
    var id: String
    var title: String
    var symbol: String
    var rows: [ExifRow]
    var subsections: [ExifSection] = []
    var expandedByDefault: Bool

    var count: Int { rows.count + subsections.reduce(0) { $0 + $1.count } }

    func filtered(_ query: String) -> ExifSection? {
        guard !query.isEmpty else { return self }
        var copy = self
        if title.localizedCaseInsensitiveContains(query) { return self }
        copy.rows = rows.compactMap { $0.filtered(query) }
        copy.subsections = subsections.compactMap { $0.filtered(query) }
        return copy.count > 0 ? copy : nil
    }
}

/// 摘要：照片 App 信息面板那样的几行。
nonisolated struct ExifSummary: Sendable {
    var badges: [String] = []
    var camera: String?
    var lens: String?
    var parameters: [String] = []
    var date: String?
    var dimensions: String?
    /// 透明背景：有没有、多少像素透明（分辨 AI 画的棋盘格和真透明）。
    var transparency: String?
    var isTransparent = false
    var source: String?
    var sourceIsAI = false
    var latitude: Double?
    var longitude: Double?
    var location: String?
}

nonisolated struct ExifPresentation: Sendable {
    var summary: ExifSummary
    var sections: [ExifSection]
}

/// 把读到的信息整理成摘要和分组。纯函数，单元测试覆盖「一个字段都不漏」。
nonisolated enum ExifPresenter {
    static func present(_ metadata: PhotoMetadata) -> ExifPresentation {
        ExifPresentation(summary: summary(metadata), sections: sections(metadata))
    }

    // MARK: - 分组

    static func sections(_ metadata: PhotoMetadata) -> [ExifSection] {
        var rows: [ExifGroup: [ExifRow]] = [:]
        var subsections: [ExifGroup: [ExifSection]] = [:]
        var dictionaryValues = Set<String>()

        func add(_ row: ExifRow, to group: ExifGroup) { rows[group, default: []].append(row) }
        func addSubsection(_ section: ExifSection, to group: ExifGroup) {
            guard !section.rows.isEmpty else { return }
            subsections[group, default: []].append(section)
        }

        for entry in metadata.properties {
            if let entries = entry.value.entries, entry.key.hasPrefix("{") || ExifFields.dictionaryGroups[entry.key] != nil {
                let dictionary = entry.key
                let defaultGroup = ExifFields.dictionaryGroups[dictionary] ?? .other
                var grouped: [ExifGroup: [ExifRow]] = [:]
                for field in entries {
                    dictionaryValues.insert(normalized(field.value.rawText))
                    let spec = ExifFields.spec(field.key, in: dictionary)
                    if case .hidden = spec?.format { continue }
                    let row = makeRow(id: "\(dictionary)/\(field.key)", key: field.key, value: field.value, spec: spec, siblings: entries)
                    grouped[spec?.group ?? defaultGroup, default: []].append(row)
                }
                for (group, groupRows) in grouped {
                    // 厂商私有、格式细节、其他：按字典分小组（「Apple」「JFIF（JPEG）」）；其余直接列在组里。
                    if [.maker, .format, .other].contains(group) {
                        let title = ExifFields.dictionaryTitles[dictionary] ?? dictionary.trimmingCharacters(in: CharacterSet(charactersIn: "{}"))
                        addSubsection(ExifSection(id: "\(group.rawValue)/\(dictionary)", title: title, symbol: group.symbol,
                                                  rows: sortRows(groupRows), expandedByDefault: groupRows.count <= 40), to: group)
                    } else {
                        groupRows.forEach { add($0, to: group) }
                    }
                }
            } else {
                let spec = ExifFields.spec(entry.key, in: nil)
                let row = makeRow(id: entry.key, key: entry.key, value: entry.value, spec: spec, siblings: metadata.properties)
                add(row, to: spec?.group ?? .other)
            }
        }

        // 文件
        let file = metadata.file
        var fileRows: [ExifRow] = [
            textRow("file/name", "名称", "FileName", file.name),
            textRow("file/path", "位置", "Path", (file.path as NSString).deletingLastPathComponent),
        ]
        if let size = file.size { fileRows.append(textRow("file/size", "大小", "FileSize", ExifFormatter.fileSize(size), raw: String(size))) }
        if let type = file.typeDescription ?? file.typeIdentifier {
            fileRows.append(textRow("file/type", "格式", "ContentType", [type, file.typeIdentifier.map { "（\($0)）" }].compactMap { $0 }.joined()))
        }
        if let created = file.created { fileRows.append(textRow("file/created", "创建时间", "CreationDate", ExifFormatter.localDate(created), raw: created.formatted(.iso8601))) }
        if let modified = file.modified { fileRows.append(textRow("file/modified", "修改时间", "ModificationDate", ExifFormatter.localDate(modified), raw: modified.formatted(.iso8601))) }
        if metadata.imageCount > 1 { fileRows.append(textRow("file/count", "图像数量", "ImageCount", "\(metadata.imageCount) 张", raw: String(metadata.imageCount))) }
        rows[.file] = fileRows + (rows[.file] ?? []).filter { $0.key != "FileSize" }
        for entry in metadata.fileProperties where entry.key != "FileSize" {
            let spec = ExifFields.spec(entry.key, in: nil)
            add(makeRow(id: "file-properties/\(entry.key)", key: entry.key, value: entry.value, spec: spec, siblings: metadata.fileProperties), to: spec?.group ?? .format)
        }

        // 附带的图像
        for auxiliary in metadata.auxiliary {
            let size = [auxiliary.width, auxiliary.height].compactMap { $0 }
            let value = size.count == 2 ? "\(size[0]) × \(size[1])" : "有"
            add(textRow("aux/\(auxiliary.type)", ExifFields.auxiliaryName(auxiliary.type), auxiliary.type, value
                        + (auxiliary.metadataCount > 0 ? " · 带 \(auxiliary.metadataCount) 项信息" : "")), to: .auxiliary)
        }
        if let thumbnail = metadata.embeddedThumbnail {
            add(textRow("aux/thumbnail", "内嵌缩略图", "EmbeddedThumbnail", "\(thumbnail.width) × \(thumbnail.height)"), to: .auxiliary)
        }
        if !metadata.otherImages.isEmpty {
            var row = textRow("aux/images", "文件里的其他图像", "OtherImages", "\(metadata.otherImages.count) 张")
            row.children = metadata.otherImages.map { image in
                let size = [image.width, image.height].compactMap { $0 }
                return textRow("aux/images/\(image.index)", "第 \(image.index + 1) 张", "Index \(image.index)", size.count == 2 ? "\(size[0]) × \(size[1])" : "—")
            }
            add(row, to: .auxiliary)
        }

        // 透明背景
        if let transparency = metadata.transparency {
            var row = textRow("image/transparency", "透明背景", "Transparency", ExifFormatter.transparency(transparency),
                              raw: "alpha=\(transparency.hasAlphaChannel) clear=\(transparency.clearFraction) translucent=\(transparency.translucentFraction)")
            if transparency.hasAlphaChannel {
                row.children = [
                    textRow("image/transparency/clear", "完全透明的像素", "ClearPixels", ExifFormatter.percent(transparency.clearFraction)),
                    textRow("image/transparency/translucent", "半透明的像素", "TranslucentPixels", ExifFormatter.percent(transparency.translucentFraction)),
                ]
            }
            add(row, to: .image)
        }

        // 色彩描述文件
        if let icc = metadata.icc {
            let classes = ["mntr": "显示器", "scnr": "输入设备", "prtr": "输出设备", "spac": "色彩空间", "abst": "抽象", "link": "设备链接", "nmcl": "命名色"]
            let platforms = ["APPL": "Apple", "MSFT": "微软", "SGI": "SGI", "SUNW": "Sun", "TGNT": "Taligent"]
            var iccRows = [
                textRow("icc/version", "描述文件版本", "ICC.Version", icc.version),
                textRow("icc/class", "描述文件类别", "ICC.DeviceClass", classes[icc.deviceClass].map { "\($0)（\(icc.deviceClass)）" } ?? icc.deviceClass),
                textRow("icc/space", "数据色彩空间", "ICC.ColorSpace", icc.colorSpace),
                textRow("icc/pcs", "连接色彩空间", "ICC.PCS", icc.connectionSpace),
                textRow("icc/size", "描述文件大小", "ICC.Size", ByteCountFormatter.string(fromByteCount: Int64(icc.size), countStyle: .file), raw: String(icc.size)),
            ]
            if let created = icc.created { iccRows.append(textRow("icc/created", "描述文件创建时间", "ICC.Date", ExifFormatter.localDate(created))) }
            if let platform = icc.platform { iccRows.append(textRow("icc/platform", "平台", "ICC.Platform", platforms[platform] ?? platform)) }
            if let creator = icc.creator { iccRows.append(textRow("icc/creator", "创建者", "ICC.Creator", creator)) }
            iccRows.forEach { add($0, to: .color) }
        }

        // XMP：去掉和 EXIF / TIFF 重复的命名空间、和各分组重复的值；来源相关的放进「来源」组；其余按命名空间分小组。
        var xmpByNamespace: [String: [ExifRow]] = [:]
        var namespaceOrder: [String] = []
        for tag in metadata.xmp {
            if ExifFields.duplicatedXMPNamespaces.contains(tag.namespace) || tag.namespace == "http://ns.apple.com/ImageIO/1.0/" { continue }
            let qualified = "\(tag.prefix):\(tag.name)"
            if !ExifFields.provenanceXMP.contains(qualified), dictionaryValues.contains(normalized(tag.value.rawText)) { continue }
            var row = makeRow(id: "xmp/\(qualified)", key: qualified, value: tag.value, spec: nil, siblings: [])
            if let label = ExifFields.xmpLabels[qualified] {
                row.label = label
                row.isKnown = true
            }
            if qualified.hasSuffix("DigitalSourceType"), let text = tag.value.stringValue, let name = ExifFields.digitalSourceTypeName(text) {
                row.value = name
            }
            // 内容凭证位置：self#jumbf=… 是嵌在文件里的清单，http(s) 是远程清单（不去取）。
            if qualified == "dcterms:provenance", let text = tag.value.stringValue {
                row.value = text.hasPrefix("self#jumbf") ? "嵌在文件里（见上面的内容凭证）" : "远程清单：\(text)（不联网，不去取）"
            }
            if ExifFields.provenanceXMP.contains(qualified) {
                add(row, to: .provenance)
                continue
            }
            if xmpByNamespace[tag.namespace] == nil { namespaceOrder.append(tag.namespace) }
            xmpByNamespace[tag.namespace, default: []].append(row)
        }
        for namespace in namespaceOrder {
            let groupRows = xmpByNamespace[namespace] ?? []
            let title = ExifFields.xmpNamespaces[namespace] ?? namespace
            addSubsection(ExifSection(id: "xmp/\(namespace)", title: title, symbol: ExifGroup.xmp.symbol,
                                      rows: sortRows(groupRows), expandedByDefault: groupRows.count <= 30), to: .xmp)
        }

        return ExifGroup.allCases.compactMap { group in
            let groupRows = group == .file ? (rows[group] ?? []) : sortRows(rows[group] ?? [])
            let groupSubsections = (subsections[group] ?? []).sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            guard !groupRows.isEmpty || !groupSubsections.isEmpty else { return nil }
            return ExifSection(id: group.rawValue, title: group.title, symbol: group.symbol, rows: groupRows,
                               subsections: groupSubsections, expandedByDefault: group.expandedByDefault)
        }
    }

    /// 有中文名的排前面（按字段表里的常见顺序大致保持），没有的按字段名排在后面。
    private static func sortRows(_ rows: [ExifRow]) -> [ExifRow] {
        let known = rows.filter(\.isKnown)
        let unknown = rows.filter { !$0.isKnown }.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
        return known.sorted { order($0) < order($1) } + unknown
    }

    /// 各组里的常见顺序（拍摄参数先写光圈快门 ISO）。
    private static let preferredOrder = [
        "Make", "Model", "LensModel", "LensMake", "LensSpecification", "LensInfo", "BodySerialNumber", "SerialNumber", "LensSerialNumber", "Software",
        "FNumber", "ExposureTime", "ISOSpeedRatings", "FocalLength", "FocalLenIn35mmFilm", "ExposureBiasValue", "ExposureProgram", "MeteringMode",
        "ExposureMode", "WhiteBalance", "Flash", "DateTimeOriginal", "DateTimeDigitized", "DateTime",
        "Latitude", "Longitude", "Altitude", "ImgDirection", "HPositioningError", "Speed", "Track", "TimeStamp",
        "PixelWidth", "PixelHeight", "Transparency", "PixelXDimension", "PixelYDimension", "Orientation", "DPIWidth", "DPIHeight",
        "ProfileName", "ColorModel", "Depth",
    ]

    private static func order(_ row: ExifRow) -> Int {
        preferredOrder.firstIndex(of: row.key) ?? preferredOrder.count
    }

    // MARK: - 一行

    static func makeRow(id: String, key: String, value: MetaValue, spec: FieldSpec?, siblings: [MetaEntry]) -> ExifRow {
        func sibling(_ name: String) -> MetaValue? { siblings.first { $0.key == name }?.value }
        var raw = value.rawText
        var text: String
        var children: [ExifRow] = []

        switch spec?.format ?? .text {
        case .exposureTime:
            text = value.doubleValue.map(ExifFormatter.exposureTime) ?? generic(value)
        case .fNumber:
            text = value.doubleValue.map(ExifFormatter.fNumber) ?? generic(value)
        case .apertureAPEX:
            text = value.doubleValue.map { ExifFormatter.apertureFromAPEX($0) + "（APEX \(MetaValue.trim($0, digits: 2))）" } ?? generic(value)
        case .shutterAPEX:
            text = value.doubleValue.map { ExifFormatter.shutterFromAPEX($0) + "（APEX \(MetaValue.trim($0, digits: 2))）" } ?? generic(value)
        case .brightness:
            text = value.doubleValue.map { MetaValue.trim($0, digits: 2) + " EV" } ?? generic(value)
        case .exposureBias:
            text = value.doubleValue.map(ExifFormatter.exposureBias) ?? generic(value)
        case .focalLength:
            text = value.doubleValue.map { ExifFormatter.focalLength($0, equivalent: sibling("FocalLenIn35mmFilm")?.doubleValue) } ?? generic(value)
        case .iso:
            let values = value.arrayValue?.compactMap(\.intValue) ?? value.intValue.map { [$0] } ?? []
            text = values.isEmpty ? generic(value) : "ISO " + values.map(String.init).joined(separator: " / ")
        case let .exifDate(offsetKey, subsecondKey):
            let offset = offsetKey.flatMap { sibling($0)?.stringValue }
            let subsecond = subsecondKey.flatMap { sibling($0)?.stringValue }
            text = value.stringValue.map { ExifFormatter.exifDate($0, offset: offset, subsecond: subsecond) } ?? generic(value)
        case let .enumeration(names):
            if let number = value.intValue, let name = names[number] {
                text = name
            } else {
                text = generic(value)
            }
        case .flash:
            text = value.intValue.map(ExifFormatter.flash) ?? generic(value)
        case let .version(dotted):
            text = ExifFormatter.version(value, dotted: dotted)
        case .latitude:
            let ref = sibling("LatitudeRef")?.stringValue
            text = value.doubleValue.map { ExifFormatter.coordinate($0, ref: ref, positive: "N", negative: "S") } ?? generic(value)
            raw += ref.map { " \($0)" } ?? ""
        case .longitude:
            let ref = sibling("LongitudeRef")?.stringValue
            text = value.doubleValue.map { ExifFormatter.coordinate($0, ref: ref, positive: "E", negative: "W") } ?? generic(value)
            raw += ref.map { " \($0)" } ?? ""
        case .altitude:
            let ref = sibling("AltitudeRef")?.intValue
            text = value.doubleValue.map { ExifFormatter.altitude($0, ref: ref) } ?? generic(value)
            raw += ref.map { "（参考 \($0)）" } ?? ""
        case let .direction(refKey):
            let ref = sibling(refKey)?.stringValue
            text = value.doubleValue.map { ExifFormatter.direction($0, ref: ref) } ?? generic(value)
            raw += ref.map { " \($0)" } ?? ""
        case let .speed(refKey):
            let ref = sibling(refKey)?.stringValue
            text = value.doubleValue.map { ExifFormatter.speed($0, ref: ref) } ?? generic(value)
            raw += ref.map { " \($0)" } ?? ""
        case .gpsTime:
            let date = sibling("DateStamp")?.stringValue
            text = ExifFormatter.gpsTime(value, date: date)
            raw += date.map { "，\($0)" } ?? ""
        case .distance:
            text = value.doubleValue.map(ExifFormatter.distance) ?? generic(value)
        case .pixels:
            text = value.intValue.map { "\($0) 像素" } ?? generic(value)
        case .dpi:
            text = value.doubleValue.map { MetaValue.trim($0, digits: 1) + " DPI" } ?? generic(value)
        case .orientation:
            text = value.intValue.flatMap { ExifFields.orientations[$0] } ?? generic(value)
        case .lensSpecification:
            text = value.arrayValue.flatMap { ExifFormatter.lensSpecification($0.compactMap(\.doubleValue)) } ?? generic(value)
        case .components:
            text = value.arrayValue.map { ExifFormatter.components($0.compactMap(\.intValue)) } ?? generic(value)
        case .bool:
            text = value.intValue.map { $0 != 0 ? "是" : "否" } ?? generic(value)
        case let .number(unit):
            text = value.doubleValue.map { ExifFormatter.number($0) + (unit.map { " " + $0 } ?? "") } ?? generic(value)
        case let .integer(unit):
            text = value.intValue.map { String($0) + (unit.map { " " + $0 } ?? "") } ?? generic(value)
        case .digitalSourceType:
            text = value.stringValue.flatMap(ExifFields.digitalSourceTypeName) ?? generic(value)
        case let .iptcDate(timeKey):
            let time = sibling(timeKey)?.stringValue
            text = value.stringValue.map { ExifFormatter.iptcDate($0, time: time) } ?? generic(value)
            raw += time.map { " \($0)" } ?? ""
        case .text, .hidden:
            text = generic(value)
        }

        // 结构、长列表：展开成子行。
        switch value {
        case let .dictionary(entries):
            children = entries.map { makeRow(id: "\(id)/\($0.key)", key: $0.key, value: $0.value, spec: nil, siblings: entries) }
        case let .array(items) where !isInline(items):
            children = items.enumerated().map { index, item in
                makeRow(id: "\(id)/\(index)", key: "[\(index)]", value: item, spec: nil, siblings: [])
            }
        default:
            break
        }

        return ExifRow(id: id, label: spec?.label ?? key, key: key, value: text, raw: raw, isKnown: spec != nil, children: children)
    }

    /// 没有专门写法的值：字符串原样、数字去掉多余小数、列表短的连起来、结构写「N 项」。
    static func generic(_ value: MetaValue) -> String {
        switch value {
        case let .string(text): return ExifFormatter.cleanText(text)
        case let .integer(number): return String(number)
        case let .number(number): return ExifFormatter.number(number)
        case let .bool(flag): return flag ? "是" : "否"
        case let .date(date): return ExifFormatter.localDate(date)
        case let .data(count): return ExifFormatter.dataSize(count)
        case let .array(items):
            if items.isEmpty { return "（空）" }
            if isInline(items) {
                let separator = items.allSatisfy({ if case .string = $0 { return true } else { return false } }) ? "、" : ", "
                return items.map(generic).joined(separator: separator)
            }
            return "\(items.count) 项"
        case let .dictionary(entries):
            return entries.isEmpty ? "（空）" : "\(entries.count) 项"
        }
    }

    /// 短的、全是简单值的列表写在一行里。
    private static func isInline(_ items: [MetaValue]) -> Bool {
        items.count <= 12 && items.allSatisfy {
            switch $0 {
            case .array, .dictionary: false
            case let .string(text): text.count <= 60
            default: true
            }
        }
    }

    private static func textRow(_ id: String, _ label: String, _ key: String, _ value: String, raw: String? = nil) -> ExifRow {
        ExifRow(id: id, label: label, key: key, value: value, raw: raw ?? value, isKnown: true)
    }

    /// 比较用：小写字母数字；看起来像日期的只比前 14 位数字（「2026-10-01T17:42:08」和「2026:10:01 17:42:08」算同一个）。
    static func normalized(_ text: String) -> String {
        let digits = text.filter(\.isNumber)
        if digits.count >= 14, text.contains(where: { $0 == ":" || $0 == "-" }) {
            return "date:" + digits.prefix(14)
        }
        return text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    // MARK: - 摘要

    static func summary(_ metadata: PhotoMetadata) -> ExifSummary {
        var summary = ExifSummary()
        let exif = metadata.group("{Exif}")
        let tiff = metadata.group("{TIFF}")
        let aux = metadata.group("{ExifAux}")
        let gps = metadata.group("{GPS}")

        // 小标签：格式、位深、HDR、色彩、大小
        if let type = metadata.file.typeIdentifier.flatMap(UTType.init) ?? metadata.containerType.flatMap(UTType.init) {
            let ext = type.preferredFilenameExtension?.uppercased() ?? type.localizedDescription ?? ""
            summary.badges.append(type.conforms(to: .rawImage) ? "RAW · \(ext)" : ext)
        }
        if let depth = metadata.value("Depth")?.intValue, depth > 8 { summary.badges.append("\(depth) 位") }
        let hasGainMap = metadata.auxiliary.contains { $0.type.contains("GainMap") }
            || metadata.xmp.contains { $0.namespace.contains("hdr-gain-map") || $0.namespace.contains("HDRGainMap") }
        if hasGainMap || metadata.value("ContentLightLevelInfo") != nil { summary.badges.append("HDR") }
        if let profile = metadata.value("ProfileName")?.stringValue { summary.badges.append(profile) }
        if let transparency = metadata.transparency {
            summary.transparency = ExifFormatter.transparency(transparency)
            summary.isTransparent = transparency.clearFraction > 0 || transparency.translucentFraction > 0
            if summary.isTransparent { summary.badges.append("透明") }
        }
        if let size = metadata.file.size { summary.badges.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }

        // 相机、镜头
        let make = tiff?["Make"]?.stringValue.map(ExifFormatter.cleanText)
        let model = tiff?["Model"]?.stringValue.map(ExifFormatter.cleanText)
        if let model {
            let brand = make?.split(separator: " ").first.map(String.init) ?? ""
            summary.camera = !brand.isEmpty && !model.lowercased().hasPrefix(brand.lowercased()) ? "\(make!) \(model)" : model
        } else {
            summary.camera = make
        }
        summary.lens = (exif?["LensModel"] ?? aux?["LensModel"])?.stringValue.map(ExifFormatter.cleanText)
            ?? (exif?["LensSpecification"] ?? aux?["LensInfo"])?.arrayValue.flatMap { ExifFormatter.lensSpecification($0.compactMap(\.doubleValue)) }

        // 拍摄参数
        if let f = exif?["FNumber"]?.doubleValue { summary.parameters.append(ExifFormatter.fNumber(f)) }
        if let t = exif?["ExposureTime"]?.doubleValue { summary.parameters.append(ExifFormatter.exposureTime(t)) }
        if let iso = exif?["ISOSpeedRatings"]?.arrayValue?.first?.intValue ?? exif?["ISOSpeedRatings"]?.intValue { summary.parameters.append("ISO \(iso)") }
        if let focal = exif?["FocalLength"]?.doubleValue {
            summary.parameters.append(ExifFormatter.focalLength(focal, equivalent: exif?["FocalLenIn35mmFilm"]?.doubleValue))
        }
        if let bias = exif?["ExposureBiasValue"]?.doubleValue { summary.parameters.append(ExifFormatter.exposureBias(bias)) }
        if let flash = exif?["Flash"]?.intValue, flash & 0x20 == 0 { summary.parameters.append(flash & 0x01 != 0 ? "闪光" : "未闪光") }

        // 时间：拍摄时间优先
        if let original = exif?["DateTimeOriginal"]?.stringValue {
            summary.date = ExifFormatter.exifDate(original, offset: exif?["OffsetTimeOriginal"]?.stringValue, subsecond: nil)
        } else if let digitized = exif?["DateTimeDigitized"]?.stringValue {
            summary.date = ExifFormatter.exifDate(digitized, offset: exif?["OffsetTimeDigitized"]?.stringValue, subsecond: nil)
        } else if let modified = tiff?["DateTime"]?.stringValue {
            summary.date = ExifFormatter.exifDate(modified, offset: exif?["OffsetTime"]?.stringValue, subsecond: nil) + " · 修改时间"
        }

        // 尺寸（按方向转正后的宽高）
        if var width = metadata.value("PixelWidth")?.intValue, var height = metadata.value("PixelHeight")?.intValue {
            if let orientation = metadata.value("Orientation")?.intValue, (5...8).contains(orientation) { swap(&width, &height) }
            summary.dimensions = "\(width) × \(height) · " + ExifFormatter.megapixels(width: width, height: height)
        }

        // 位置
        if let latitude = gps?["Latitude"]?.doubleValue, let longitude = gps?["Longitude"]?.doubleValue {
            let latRef = gps?["LatitudeRef"]?.stringValue
            let lonRef = gps?["LongitudeRef"]?.stringValue
            summary.latitude = ExifFormatter.signedCoordinate(latitude, ref: latRef, negative: "S")
            summary.longitude = ExifFormatter.signedCoordinate(longitude, ref: lonRef, negative: "W")
            var parts = [
                ExifFormatter.coordinate(latitude, ref: latRef, positive: "N", negative: "S").components(separatedBy: "（").first ?? "",
                ExifFormatter.coordinate(longitude, ref: lonRef, positive: "E", negative: "W").components(separatedBy: "（").first ?? "",
            ]
            if let altitude = gps?["Altitude"]?.doubleValue { parts.append("海拔 " + MetaValue.trim(altitude, digits: 0) + " 米") }
            if let direction = gps?["ImgDirection"]?.doubleValue {
                let name = ExifFormatter.direction(direction, ref: gps?["ImgDirectionRef"]?.stringValue)
                parts.append("朝" + (name.components(separatedBy: "（").last?.replacingOccurrences(of: "）", with: "").components(separatedBy: "，").first ?? ""))
            }
            summary.location = parts.joined(separator: " · ")
        }

        // 来源：内容凭证的操作记录优先，其次 IPTC / XMP 的来源类型。
        let c2paTypes = metadata.c2pa?.active?.actions.compactMap(\.digitalSourceType) ?? []
        let declared = c2paTypes + [metadata.group("{IPTC}")?["DigitalSourceType"]?.stringValue,
                                    metadata.xmp.first { $0.name == "DigitalSourceType" }?.value.stringValue].compactMap { $0 }
        if let ai = declared.first(where: ExifFields.isAIGenerated) {
            summary.source = ExifFields.digitalSourceTypeName(ai) ?? "AI 生成"
            summary.sourceIsAI = true
        } else if let first = declared.first {
            summary.source = ExifFields.digitalSourceTypeName(first) ?? first
        }
        return summary
    }

    // MARK: - 复制

    /// 「复制全部」的文本：按分组。
    static func plainText(_ metadata: PhotoMetadata, presentation: ExifPresentation) -> String {
        var lines = [metadata.file.name]
        let summary = presentation.summary
        lines += [summary.camera, summary.lens, summary.parameters.isEmpty ? nil : summary.parameters.joined(separator: "  "),
                  summary.date, summary.dimensions, summary.transparency, summary.location, summary.source.map { "来源：\($0)" }].compactMap { $0 }
        if let c2pa = metadata.c2pa {
            lines.append("")
            lines.append("【内容凭证（C2PA）】")
            lines += C2PAText.lines(c2pa)
        }
        func append(_ section: ExifSection, depth: Int) {
            lines.append("")
            lines.append(depth == 0 ? "【\(section.title)】" : "〔\(section.title)〕")
            func appendRow(_ row: ExifRow, indent: String) {
                lines.append("\(indent)\(row.label)：\(row.value)")
                row.children.forEach { appendRow($0, indent: indent + "  ") }
            }
            section.rows.forEach { appendRow($0, indent: "") }
            section.subsections.forEach { append($0, depth: depth + 1) }
        }
        presentation.sections.forEach { append($0, depth: 0) }
        return lines.joined(separator: "\n")
    }

    /// 「复制为 JSON」：原始值。
    static func json(_ metadata: PhotoMetadata) -> String {
        var object: [String: Any] = [
            "file": ["name": metadata.file.name, "path": metadata.file.path, "size": metadata.file.size ?? 0, "type": metadata.file.typeIdentifier ?? ""],
            "properties": MetaValue.dictionary(metadata.properties).jsonObject,
        ]
        if !metadata.xmp.isEmpty {
            object["xmp"] = Dictionary(metadata.xmp.map { ("\($0.prefix):\($0.name)", $0.value.jsonObject) }, uniquingKeysWith: { first, _ in first })
        }
        if let c2pa = metadata.c2pa { object["c2pa"] = C2PAText.json(c2pa) }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// 内容凭证的文字说明（复制、搜索用；界面另有卡片）。
nonisolated enum C2PAText {
    /// 断言内容里常见字段的中文名。
    static let fieldLabels: [String: String] = [
        "dc:title": "标题", "title": "标题", "dc:format": "格式", "format": "格式", "documentID": "文档编号", "instanceID": "实例编号",
        "relationship": "关系", "thumbnail": "缩略图", "url": "位置", "hash": "哈希", "alg": "算法", "actions": "操作",
        "action": "操作", "when": "时间", "softwareAgent": "软件", "digitalSourceType": "来源类型", "parameters": "参数",
        "description": "说明", "exclusions": "排除范围", "start": "起点", "length": "长度", "name": "名称", "pad": "填充",
        "author": "作者", "@type": "类型", "@context": "上下文", "mediaType": "媒体类型", "size": "大小", "version": "版本",
        "validationStatus": "校验状态", "validationResults": "校验结果", "code": "代码", "explanation": "说明",
        "activeManifest": "当前清单", "c2pa_manifest": "清单", "claimSignature": "声明签名", "ingredient": "素材", "ingredients": "素材",
        "changes": "改动", "region": "区域", "metadata": "元数据", "entries": "条目", "use": "用途", "constraint_info": "限制说明",
        "signer_payload": "签名内容", "signature": "签名", "referenced_assertions": "引用的断言", "sig_type": "签名类型",
        "templates": "模板", "dateTime": "时间", "dataTypes": "数据类型", "identifier": "标识",
    ]

    /// 把断言内容的行换上中文名，关系、操作、来源类型的值也翻成中文。
    static func localize(_ row: ExifRow) -> ExifRow {
        var row = row
        if let label = fieldLabels[row.key] {
            row.label = label
            row.isKnown = true
        }
        switch row.key {
        case "relationship": row.value = ExifFields.ingredientRelationships[row.raw] ?? row.value
        case "action": row.value = actionName(row.raw) == row.raw ? row.value : actionName(row.raw)
        case "digitalSourceType": row.value = ExifFields.digitalSourceTypeName(row.raw) ?? row.value
        default: break
        }
        row.children = row.children.map(localize)
        return row
    }

    static func actionName(_ action: String) -> String {
        ExifFields.c2paActions[action] ?? ExifFields.c2paActions[action.components(separatedBy: ".").prefix(2).joined(separator: ".")] ?? action
    }

    static func lines(_ report: C2PAReport) -> [String] {
        var lines: [String] = []
        if let problem = report.problem { lines.append(problem) }
        guard let manifest = report.active else { return lines }
        lines.append("结论：\(manifest.validation.overall.message)")
        if let signer = manifest.signature?.signer { lines.append("签名方：\(signer.subjectName)（证书由 \(signer.issuerName) 颁发）") }
        if let time = manifest.signature?.timestamp { lines.append("签名时间：\(ExifFormatter.localDate(time))") }
        if let generator = manifest.generator { lines.append("生成工具：\(generator)") }
        for (index, action) in manifest.actions.enumerated() {
            var text = "操作 \(index + 1)：\(actionName(action.action))"
            if let source = action.digitalSourceType.flatMap(ExifFields.digitalSourceTypeName) { text += " — \(source)" }
            if let agent = action.softwareAgent { text += "（\(agent)）" }
            lines.append(text)
        }
        for ingredient in manifest.ingredients {
            lines.append("素材：\(ingredient.title ?? "未命名")（\(ingredient.relationship.flatMap { ExifFields.ingredientRelationships[$0] } ?? "素材")）")
        }
        let validation = manifest.validation
        lines.append("签名：\(validation.signature.message)")
        lines.append("内容：\(validation.content.message)")
        lines.append("断言：\(validation.assertions.message)")
        lines.append("证书：\(validation.certificate.message)")
        lines.append("清单：共 \(report.manifests.count) 份，位置 \(report.location)")
        return lines
    }

    static func json(_ report: C2PAReport) -> [String: Any] {
        [
            "location": report.location,
            "activeManifest": report.activeLabel ?? "",
            "manifests": report.manifests.map { manifest -> [String: Any] in
                [
                    "label": manifest.label,
                    "claimVersion": manifest.claimVersion,
                    "generator": manifest.generator ?? "",
                    "title": manifest.title ?? "",
                    "actions": manifest.actions.map { ["action": $0.action, "digitalSourceType": $0.digitalSourceType ?? "", "softwareAgent": $0.softwareAgent ?? ""] },
                    "ingredients": manifest.ingredients.map { ["title": $0.title ?? "", "relationship": $0.relationship ?? "", "manifest": $0.manifestLabel ?? ""] },
                    "signature": [
                        "algorithm": manifest.signature?.algorithm ?? "",
                        "signer": manifest.signature?.signer?.subjectName ?? "",
                        "issuer": manifest.signature?.signer?.issuerName ?? "",
                        "time": manifest.signature?.timestamp.map { $0.formatted(.iso8601) } ?? "",
                    ],
                    "validation": [
                        "signature": manifest.validation.signature.message,
                        "content": manifest.validation.content.message,
                        "assertions": manifest.validation.assertions.message,
                        "certificate": manifest.validation.certificate.message,
                    ],
                    "assertions": manifest.assertions.map { ["label": $0.label, "content": $0.content.jsonObject] },
                ]
            },
        ]
    }
}
