import Foundation

/// 转出 Word 之后补几处 Weavon 写不了的：公式编号靠右（WordEquationNumbers）、多行表头的线和表格前后的空（WordTableRules）、
/// 「μs」这类单位的字体。
nonisolated enum WordTouchUp {
    /// 改写 Word 文件里的正文。改不了也不算失败：内容都在，只是这几处不够好看。
    static func apply(to document: URL, work: URL) async {
        let folder = work.appendingPathComponent("touch-up", isDirectory: true)
        let part = folder.appendingPathComponent("word/document.xml")
        do {
            let xml = try await ProcessRunner.run("/usr/bin/unzip", ["-p", document.path, "word/document.xml"])
            let rewritten = rewrite(xml)
            guard rewritten != xml else { return }
            try FileManager.default.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
            try rewritten.write(to: part, atomically: true, encoding: .utf8)
            // 在副本上改，成功了再换过去：中途失败不会留下坏文件。
            let copy = folder.appendingPathComponent("document.docx")
            try FileManager.default.copyItem(at: document, to: copy)
            _ = try await ProcessRunner.run("/usr/bin/zip", ["-q", copy.path, "word/document.xml"], currentDirectory: folder)
            try Data(contentsOf: copy).write(to: document, options: .atomic)
        } catch {}
    }

    static func rewrite(_ xml: String) -> String {
        latinUnits(in: WordTableRules.spaced(WordTableRules.rewrite(WordEquationNumbers.rewrite(xml).xml).xml))
    }

    /// 「（μs）」里的希腊字母和中文在同一小段里时，Word 会用宋体排成一个汉字宽。单独拆成一小段，用西文字体。
    static func latinUnits(in xml: String) -> String {
        let run = #/<w:r><w:rPr><w:rFonts w:hint="eastAsia" />(?<format>(?:<w:[^>]*>)*)</w:rPr><w:t xml:space="preserve">(?<text>[^<]*[\u{370}-\u{3FF}\u{B5}][^<]*)</w:t></w:r>/#
        let unit = #/[\u{370}-\u{3FF}\u{B5}][A-Za-z0-9]*/#
        return xml.replacing(run) { match in
            func piece(_ text: Substring, chinese: Bool) -> String {
                guard !text.isEmpty else { return "" }
                return "<w:r><w:rPr>\(chinese ? "<w:rFonts w:hint=\"eastAsia\" />" : "")\(match.format)</w:rPr><w:t xml:space=\"preserve\">\(text)</w:t></w:r>"
            }
            var result = ""
            var position = match.text.startIndex
            for found in match.text.matches(of: unit) {
                result += piece(match.text[position..<found.range.lowerBound], chinese: true) + piece(match.text[found.range], chinese: false)
                position = found.range.upperBound
            }
            return result + piece(match.text[position...], chinese: true)
        }
    }
}

/// 三线表的表头有好几行时（合并单元格），表格样式只会在第一行下面画线。
/// 这里把线移到表头最后一行下面，跨几列的格子下面画一条细线。
nonisolated enum WordTableRules {
    /// 返回改写后的正文和改了几个表格。
    static func rewrite(_ xml: String) -> (xml: String, count: Int) {
        let rowStart = "<w:tr><w:trPr><w:tblHeader", rowEnd = "</w:tr>"
        var result = ""
        var count = 0
        var rest = xml[...]
        while let start = rest.range(of: rowStart) {
            result += rest[..<start.lowerBound]
            // 连在一起的表头行。
            var rows: [Substring] = []
            var position = start.lowerBound
            while rest[position...].hasPrefix(rowStart), let end = rest.range(of: rowEnd, range: position..<rest.endIndex) {
                rows.append(rest[position..<end.upperBound])
                position = end.upperBound
            }
            guard !rows.isEmpty else { return (xml, 0) }
            // 表头里又套着表格的不动。
            if rows.count > 1, !rows.contains(where: { $0.contains("<w:tbl>") }) {
                result += rows.enumerated().map { ruled($1, isLast: $0 == rows.count - 1) }.joined()
                count += 1
            } else {
                result += rows.joined()
            }
            rest = rest[position...]
        }
        return (result + rest, count)
    }

    /// 正文段落之间不空，表格紧挨着正文会贴在一起：前后各空 8 磅。表题、标题、插图自己带着间距，不用加。
    static func spaced(_ xml: String) -> String {
        let end = "</w:tbl>", paragraph = "<w:p><w:pPr>"
        var result = ""
        var rest = xml[...]
        while let table = rest.range(of: "<w:tbl>") {
            var before = String(rest[..<table.lowerBound])
            if let last = before.range(of: paragraph, options: .backwards), let gap = place(in: before, after: last.upperBound) {
                before.insert(contentsOf: "<w:spacing w:after=\"160\"/>", at: gap)
            }
            result += before
            // 套在格子里的表格跟着外面的走。
            var depth = 1
            var position = table.upperBound
            while depth > 0, let close = rest.range(of: end, range: position..<rest.endIndex) {
                depth += rest[position..<close.lowerBound].components(separatedBy: "<w:tbl>").count - 2
                position = close.upperBound
            }
            guard depth == 0 else { return xml }
            result += rest[table.lowerBound..<position]
            rest = rest[position...]
            if let next = rest.range(of: paragraph), rest[..<next.lowerBound].allSatisfy(\.isWhitespace), let gap = place(in: rest, after: next.upperBound) {
                // 两个表格之间只有这一段：后面也要空。
                let paragraphEnd = rest.range(of: "</w:p>", range: gap..<rest.endIndex)?.upperBound ?? rest.endIndex
                let isBetween = rest[paragraphEnd...].drop(while: \.isWhitespace).hasPrefix("<w:tbl>")
                result += rest[..<gap] + "<w:spacing w:before=\"160\"\(isBetween ? " w:after=\"160\"" : "")/>"
                rest = rest[gap...]
            }
        }
        return result + rest
    }

    /// 段落设置里放间距的位置：编号后面，缩进、对齐前面。不是正文、列表的返回 nil。
    private static func place<Text: StringProtocol>(in xml: Text, after start: Text.Index) -> Text.Index? {
        guard let end = xml.range(of: "</w:pPr>", range: start..<xml.endIndex) else { return nil }
        let settings = xml[start..<end.lowerBound]
        guard ["BodyText", "FirstParagraph", "Compact"].contains(where: { settings.contains("<w:pStyle w:val=\"\($0)\"") }), !settings.contains("<w:spacing") else { return nil }
        return ["<w:ind ", "<w:jc "].compactMap { settings.range(of: $0)?.lowerBound }.min() ?? end.lowerBound
    }

    private static func ruled(_ row: Substring, isLast: Bool) -> String {
        row.components(separatedBy: "<w:tc>").enumerated().map { index, cell -> String in
            guard index > 0 else { return cell }
            let spans = cell.range(of: "<w:gridSpan w:val=\"([2-9]|[1-9][0-9]+)\"", options: .regularExpression) != nil
            let line = isLast ? "w:val=\"single\" w:sz=\"8\"" : spans ? "w:val=\"single\" w:sz=\"4\"" : "w:val=\"nil\""
            let borders = "<w:tcBorders><w:bottom \(line)\(line.contains("single") ? " w:space=\"0\" w:color=\"auto\"" : "")/></w:tcBorders>"
            if cell.hasPrefix("<w:tcPr />") { return "<w:tcPr>\(borders)</w:tcPr>" + cell.dropFirst("<w:tcPr />".count) }
            guard cell.hasPrefix("<w:tcPr>"), let end = cell.range(of: "</w:tcPr>") else { return cell }
            // 顺序按规范：合并单元格在前，边框在后，垂直对齐最后。
            let place = cell.range(of: "<w:vAlign", range: cell.startIndex..<end.lowerBound)?.lowerBound ?? end.lowerBound
            return String(cell[..<place]) + borders + cell[place...]
        }.joined(separator: "<w:tc>")
    }
}
