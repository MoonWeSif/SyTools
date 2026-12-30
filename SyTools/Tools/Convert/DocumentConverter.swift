import AppKit
import PDFKit
import UniformTypeIdentifiers

/// 文档互转（docs/converter-design.md 17）。三条路：
/// - Weavon 直接转：转 Word、ODT、EPUB、Markdown、纯文本；
/// - Weavon 读出结构，再用内置的 Markdown 版式排：Word、ODT、EPUB 转 PDF、网页、RTF；
/// - 系统富文本（NSAttributedString）：RTF、旧版 .doc、纯文本转 PDF 等；上面两条失败时也退回这里。
/// 系统的富文本读写和排版打印都要在主线程上做。
@MainActor
enum DocumentConverter {
    /// 转一份文档。返回要告诉用户的话（「简化转换」「有图片没带上」），没有就是 nil。
    @discardableResult
    static func convert(_ request: ConvertRequest, progress: @escaping ConvertProgress) async throws -> String? {
        let source = request.source
        if InputClassifier.isPDF(source) {
            try await convertPDF(request, progress: progress)
            return nil
        }
        let name = source.deletingPathExtension().lastPathComponent
        // Markdown 转 PDF、网页：内置的排版（docs/converter-design.md 11），不经过 Weavon。
        if InputClassifier.isMarkdown(source), [OutputFormat.docPDF, .html].contains(request.format) {
            let markdown = try readText(source)
            let folder = source.deletingLastPathComponent()
            if request.format == .docPDF {
                try await MarkdownRenderer.writePDF(markdown: markdown, base: folder, title: name, options: request.options.document, to: request.output)
            } else {
                try await MarkdownRenderer.standaloneHTML(markdown: markdown, base: folder, title: name, options: request.options.document)
                    .write(to: request.output, atomically: true, encoding: .utf8)
            }
            progress(1)
            return nil
        }
        // 网页文件转 PDF：交给网页引擎原样打印（它自己的样式），比经过富文本完整得多。
        if isHTML(source), request.format == .docPDF {
            try await MarkdownRenderer.writePDF(htmlFile: source, title: name, to: request.output)
            progress(1)
            return nil
        }
        guard route(for: source, format: request.format, options: request.options.document) != .system else {
            try await convertWithSystem(request, progress: progress)
            return nil
        }
        do {
            return try await convertWithWeavon(request, progress: progress)
        } catch {
            if Task.isCancelled || error is CancellationError { throw ConvertError.cancelled }
            if case ConvertError.cancelled = error { throw error }
            guard canFallBack(source, to: request.format) else { throw error }
            // 失败的那次可能留下写了一半的文件。
            try? FileManager.default.removeItem(at: request.output)
            do {
                try await convertWithSystem(request, progress: progress)
            } catch is CancellationError {
                throw ConvertError.cancelled
            } catch let second {
                // 两边都不行：能说清楚原因的优先（系统只会说「打不开」）。
                if case let ConvertError.failed(message) = error, !message.hasPrefix("转换失败") { throw error }
                throw second
            }
            let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return "简化转换，图片、表格、编号可能不全（\(reason)）"
        }
    }

    // MARK: - 走哪条路

    enum Route { case system, weavon, restyled }

    static func route(for source: URL, format: OutputFormat, options: DocumentOptions) -> Route {
        let ext = source.pathExtension.lowercased()
        switch format {
        case .docPDF:
            guard InputClassifier.isStructured(source) else { return .system }
            // 系统读不了 EPUB，没有「保留原来的字体」这一说。
            return options.pdfKeepsFonts && ext != "epub" ? .system : .restyled
        case .html:
            // RTF、旧版 .doc 里没有标题这类结构，只有字体字号：用系统的写法保留样子。
            return ["rtf", "rtfd", "doc"].contains(ext) ? .system : .restyled
        case .rtf:
            return InputClassifier.isStructured(source) ? .restyled : .system
        default:
            return .weavon
        }
    }

    /// 系统能读能写的才能退回去。
    static func canFallBack(_ source: URL, to format: OutputFormat) -> Bool {
        guard source.pathExtension.lowercased() != "epub" else { return false }
        return [OutputFormat.docPDF, .docx, .rtf, .html, .txt, .odt].contains(format)
    }

    // MARK: - Weavon

    /// 转成 Markdown 时的写法：公式用 $…$（和内置排版一致），图片、合并单元格这些写成 HTML。
    static let markdownWriter = "gfm-tex_math_gfm+tex_math_dollars"

    private static func convertWithWeavon(_ request: ConvertRequest, progress: @escaping ConvertProgress) async throws -> String? {
        let work = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let name = request.source.deletingPathExtension().lastPathComponent
        let prepared = try await prepare(request.source, in: work)
        let input = prepared.input
        progress(0.3)
        try Task.checkCancellation()

        if route(for: request.source, format: request.format, options: request.options.document) == .restyled {
            let note = try await restyle(input, name: name, request: request, work: work, progress: progress)
            progress(1)
            return note
        }
        let engine = request.tools.weavon
        var report = WeavonEngine.Report()
        switch request.format {
        case .docx:
            report = try await engine.run(input, to: "docx", output: request.output, arguments: try wordArguments())
            await WordTouchUp.apply(to: request.output, work: work)
        case .odt:
            report = try await engine.run(input, to: "odt", output: request.output)
        case .epub:
            report = try await engine.run(input, to: "epub3", output: request.output, arguments: ["--metadata", "sy-title=\(prepared.title ?? name)"])
        case .txt:
            report = try await engine.run(input, to: "plain", output: request.output, arguments: ["--wrap=none"])
        case .markdown:
            // 图片放到旁边的文件夹里，Markdown 里用相对路径。输出在临时文件夹里，转完一起挪过去。
            let media = request.output.deletingPathExtension().lastPathComponent + "_media"
            report = try await engine.run(input, to: markdownWriter, output: request.output, arguments: try markdownArguments(media: media))
        default:
            throw ConvertError.unsupported("文档不能转成 \(request.format.title)")
        }
        progress(1)
        // 纯文本、Markdown 本来就不把图片放进去。
        return [OutputFormat.docx, .odt, .epub].contains(request.format) ? missingImagesNote(report.missingImages + prepared.missingImages) : nil
    }

    /// 读出结构（中间写成 Markdown），再用内置的版式排成 PDF、网页、RTF。
    private static func restyle(_ input: WeavonEngine.Input, name: String, request: ConvertRequest, work: URL,
                                progress: @escaping ConvertProgress) async throws -> String? {
        let file = work.appendingPathComponent("content.md")
        try await request.tools.weavon.run(input, to: markdownWriter, output: file, arguments: try markdownArguments(media: "."), currentDirectory: work)
        let markdown = try String(contentsOf: file, encoding: .utf8)
        progress(0.5)
        try Task.checkCancellation()
        let options = request.options.document
        switch request.format {
        case .docPDF:
            let result = try await MarkdownRenderer.writePDF(markdown: markdown, base: work, title: name, options: options, to: request.output)
            return missingImagesNote(result.missingImages.count)
        case .html:
            try await MarkdownRenderer.standaloneHTML(markdown: markdown, base: work, title: name, options: options, embedsImages: true)
                .write(to: request.output, atomically: true, encoding: .utf8)
            return nil
        default:
            let body = try await MarkdownRenderer.richTextBody(markdown: markdown, base: work)
            try write(try fromHTML(MarkdownHTML.document(body: body, title: name)), as: .rtf, to: request.output)
            return hasImages(markdown) ? "RTF 里不带图片" : nil
        }
    }

    /// Markdown 文字 → Word（编辑窗口导出、文件转换共用）。返回要告诉用户的话。
    static func writeWord(markdown: String, base: URL, title: String, assets: MarkdownRenderer.Assets? = nil,
                          engine: WeavonEngine = .bundled, to output: URL) async throws -> String? {
        let work = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: work) }
        let prepared = try await prepare(markdown: markdown, base: base, title: title, assets: assets, in: work)
        let report = try await engine.run(prepared.input, to: "docx", output: output, arguments: try wordArguments())
        await WordTouchUp.apply(to: output, work: work)
        return missingImagesNote(report.missingImages + prepared.missingImages)
    }

    /// 转出的 Word 用我们自己的样式：宋体小四、黑体标题、首行缩进、三线表、页码（docs/converter-design.md 17.8）。
    private static func wordArguments() throws -> [String] {
        ["--reference-doc", try MarkdownRenderer.resource("weavon-word-template", "docx").path]
    }

    /// 文档的大标题默认只当成文档属性，用这个模板写回正文开头。
    private static func markdownArguments(media: String) throws -> [String] {
        ["--wrap=none", "--extract-media=\(media)", "--standalone", "--template", try MarkdownRenderer.resource("weavon-markdown", "txt").path]
    }

    private static func missingImagesNote(_ count: Int) -> String? {
        count > 0 ? "有 \(count) 张图片没带上（找不到，或者在网上）" : nil
    }

    private static func hasImages(_ markdown: String) -> Bool {
        markdown.range(of: "!\\[[^\\]]*\\]\\(|<img\\s", options: .regularExpression) != nil
    }

    private static func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SyTools-Document-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// 整理好、可以交给 Weavon 的文件。
    private struct Prepared {
        var input: WeavonEngine.Input
        /// 文档的标题（只有 Markdown 事先知道）。
        var title: String?
        /// 整理时就发现带不上的图片。
        var missingImages = 0
    }

    /// 整理成 Weavon 能准确读的文件。能直接读的不复制，直接用原文件。
    private static func prepare(_ source: URL, in work: URL) async throws -> Prepared {
        let folder = source.deletingLastPathComponent()
        let ext = source.pathExtension.lowercased()
        if InputClassifier.isMarkdown(source) {
            return try await prepare(markdown: try readText(source), base: folder, title: "", assets: nil, in: work)
        }
        switch ext {
        case "docx" where !isLegacyWord(source):
            // +styles：带上段落的样式名，好认出 Word 自己的目录（weavon-filter.lua 里去掉）。
            return Prepared(input: .init(file: source, reader: "docx+styles"))
        case "odt", "epub":
            return Prepared(input: .init(file: source, reader: ext))
        case "docx", "doc", "rtfd", "rtf":
            let file = work.appendingPathComponent("source.rtf")
            var rtf = ext == "rtf" ? (try? Data(contentsOf: source)).flatMap { String(data: $0, encoding: .isoLatin1) } : nil
            if rtf.map(usesLegacyEncoding) ?? true {
                // 系统读进来，存成 RTF 再交给 Weavon。不能存成 Word：系统写 Word 文件时会丢掉表格。
                try write(try await attributedString(from: source), as: .rtf, to: file)
                rtf = String(data: try Data(contentsOf: file), encoding: .isoLatin1)
            }
            try paragraphBreaks(in: rtf ?? "").write(to: file, atomically: true, encoding: .isoLatin1)
            return Prepared(input: .init(file: file, reader: "rtf"))
        case "html", "htm":
            if let data = try? Data(contentsOf: source), String(data: data, encoding: .utf8) != nil {
                return Prepared(input: .init(file: source, reader: "html", resources: folder))
            }
            // 不是 UTF-8 的网页（GBK）先转码。
            let file = work.appendingPathComponent("source.html")
            try readText(source).write(to: file, atomically: true, encoding: .utf8)
            return Prepared(input: .init(file: file, reader: "html", resources: folder))
        default:
            let file = work.appendingPathComponent("source.html")
            try html(fromPlainText: try readText(source)).write(to: file, atomically: true, encoding: .utf8)
            return Prepared(input: .init(file: file, reader: "html"))
        }
    }

    /// Markdown 用内置的解析先转成网页：和转 PDF 时的理解一致（公式、提示框、脚注、挨着中文标点的加粗），
    /// 原文里写的 HTML 表格也不会丢（Weavon 直接读 Markdown 转 Word 会丢）。
    private static func prepare(markdown: String, base: URL, title: String, assets: MarkdownRenderer.Assets?,
                                in work: URL) async throws -> Prepared {
        let page = try await MarkdownRenderer.exchangeHTML(markdown: markdown, base: base, title: title, assets: assets)
        let file = work.appendingPathComponent("source.html")
        try page.html.write(to: file, atomically: true, encoding: .utf8)
        return Prepared(input: .init(file: file, reader: "html", resources: base), title: page.title.isEmpty ? nil : page.title,
                        missingImages: page.missingImages)
    }

    /// 纯文本：一行一段，开头的空格保留。
    static func html(fromPlainText text: String) -> String {
        let lines = text.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let body = lines.map { line -> String in
            let indent = line.prefix { $0 == " " || $0 == "\t" }
            let spaces = indent.map { $0 == "\t" ? "\u{A0}\u{A0}\u{A0}\u{A0}" : "\u{A0}" }.joined()
            return "<p>\(spaces)\(MarkdownHTML.escape(String(line.dropFirst(indent.count))))</p>"
        }
        return "<html><body>\n\(body.joined(separator: "\n"))\n</body></html>"
    }

    /// 旧版二进制 Word 文件（改了扩展名的 .doc，或者加了密码的 .docx）：开头是 D0 CF 11 E0。
    static func isLegacyWord(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 4)) == Data([0xD0, 0xCF, 0x11, 0xE0])
    }

    /// 用 GBK 这类编码直接写汉字的 RTF（老版 Word、WPS）：Weavon 只认 Unicode 写法（\u19968），会读成乱码，要系统先转一道。
    /// rtf 是按 Latin-1 逐字节读进来的内容。
    static func usesLegacyEncoding(_ rtf: String) -> Bool {
        // 去掉 \uN 后面的替代字符，剩下还有高位字节的就是。
        let rest = rtf.replacingOccurrences(of: "\\\\u-?[0-9]+ ?(?:\\\\'[0-9a-fA-F]{2})*", with: "", options: .regularExpression)
        return rest.range(of: "\\\\'[89a-fA-F][0-9a-fA-F]", options: .regularExpression) != nil
    }

    /// 系统和「文本编辑」写的 RTF 用「反斜杠 + 换行」表示换段，Weavon 会当成段内换行，几段并成一段。换成 \\par。
    static func paragraphBreaks(in rtf: String) -> String {
        // 带二进制数据的不动，免得改坏。
        guard !rtf.contains("\\bin") else { return rtf }
        return rtf.replacingOccurrences(of: "(?<!\\\\)((?:\\\\\\\\)*)\\\\\\r?\\n", with: "$1\\\\par\n", options: .regularExpression)
    }

    // MARK: - 系统富文本

    private static func convertWithSystem(_ request: ConvertRequest, progress: @escaping ConvertProgress) async throws {
        let text = try await attributedString(from: request.source)
        progress(0.5)
        try Task.checkCancellation()
        switch request.format {
        case .docPDF: try writePDF(text, to: request.output)
        case .txt: try text.string.write(to: request.output, atomically: true, encoding: .utf8)
        case .docx: try write(text, as: .officeOpenXML, to: request.output)
        case .rtf: try write(text, as: .rtf, to: request.output)
        case .html: try write(text, as: .html, to: request.output)
        case .odt: try write(text, as: .openDocument, to: request.output)
        default: throw ConvertError.unsupported("文档不能转成 \(request.format.title)")
        }
        progress(1)
    }

    private static func write(_ text: NSAttributedString, as type: NSAttributedString.DocumentType, to url: URL) throws {
        var attributes: [NSAttributedString.DocumentAttributeKey: Any] = [.documentType: type]
        if type == .html { attributes[.characterEncoding] = String.Encoding.utf8.rawValue }
        try text.data(from: NSRange(location: 0, length: text.length), documentAttributes: attributes).write(to: url)
    }

    // MARK: - 读

    static let documentTypes: [String: NSAttributedString.DocumentType] = [
        "docx": .officeOpenXML, "doc": .docFormat, "rtf": .rtf, "rtfd": .rtfd, "odt": .openDocument,
        "html": .html, "htm": .html, "txt": .plain, "text": .plain,
    ]

    static func isHTML(_ url: URL) -> Bool { ["html", "htm"].contains(url.pathExtension.lowercased()) }

    /// 读成富文本。Markdown 先用内置的解析转成网页（和转 PDF 同一套），再按网页读。
    static func attributedString(from url: URL) async throws -> NSAttributedString {
        let ext = url.pathExtension.lowercased()
        if InputClassifier.isMarkdown(url) {
            let body = try await MarkdownRenderer.richTextBody(markdown: try readText(url), base: url.deletingLastPathComponent())
            return try fromHTML(MarkdownHTML.document(body: body, title: url.deletingPathExtension().lastPathComponent))
        }
        if documentTypes[ext] == .plain || UTType(filenameExtension: ext)?.conforms(to: .plainText) == true && documentTypes[ext] == nil {
            return plainText(try readText(url))
        }
        var options: [NSAttributedString.DocumentReadingOptionKey: Any] = [:]
        let isLegacyWord = ext == "docx" && isLegacyWord(url)
        if let type = isLegacyWord ? .docFormat : documentTypes[ext] { options[.documentType] = type }
        if documentTypes[ext] == .html { options[.characterEncoding] = String.Encoding.utf8.rawValue }
        do {
            return try NSAttributedString(url: url, options: options, documentAttributes: nil)
        } catch {
            if isLegacyWord { throw ConvertError.unreadable("读不了这个文档：加了密码，或者已经损坏") }
            throw ConvertError.unreadable("读不了这个文档：\(error.localizedDescription)")
        }
    }

    /// 纯文本按 UTF-8 读，不行再试 GB18030（Windows 下的中文文本）。
    static func readText(_ url: URL) throws -> String {
        if let text = try? String(contentsOf: url, encoding: .utf8) { return text }
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let text = try? String(contentsOf: url, encoding: gb18030) { return text }
        var encoding = String.Encoding.utf8
        return try String(contentsOf: url, usedEncoding: &encoding)
    }

    static func plainText(_ text: String) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        paragraph.paragraphSpacing = 4
        return NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.black, .paragraphStyle: paragraph,
        ])
    }

    static func fromHTML(_ html: String) throws -> NSAttributedString {
        guard let data = quotesAsTables(html).data(using: .utf8),
              let text = try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.html,
                                                                       .characterEncoding: String.Encoding.utf8.rawValue],
                                                 documentAttributes: nil) else {
            throw ConvertError.failed("排版失败")
        }
        return fixBlockSpacing(text)
    }

    /// 系统的 HTML 导入不认引用块的缩进和边框，转出来和正文一模一样。换成一个单格表格（左边一条灰线、浅灰底），
    /// 转成 PDF、Word 后才看得出是引用。
    static func quotesAsTables(_ html: String) -> String {
        html.replacingOccurrences(of: "<blockquote[^>]*>", with: """
            <table width="100%" style="border-collapse: collapse; margin: 6pt 0 10pt;"><tr>\
            <td style="border: none; border-left: 3pt solid #c7c7cc; background: #f5f5f7; padding: 6pt 12pt; color: #555;">
            """, options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "</blockquote>", with: "</td></tr></table>", options: .caseInsensitive)
    }

    /// 系统的 HTML 导入只认段后间距（CSS 的 margin-bottom），不认段前间距，表格、代码块的最后一行后面也没有间距，
    /// 结果下一个标题紧贴在表格、代码块下面。这里按段落补上：标题前空出字号的六成；表格、代码块和前后的内容之间空一些。
    static func fixBlockSpacing(_ text: NSAttributedString) -> NSAttributedString {
        enum Kind { case text, heading, table, code }
        let result = NSMutableAttributedString(attributedString: text)
        let string = result.string as NSString
        var paragraphs: [(range: NSRange, font: NSFont?, style: NSParagraphStyle?)] = []
        string.enumerateSubstrings(in: NSRange(location: 0, length: string.length), options: [.byParagraphs, .substringNotRequired]) { _, _, range, _ in
            guard range.length > 0 else { return }
            paragraphs.append((range, result.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont,
                               result.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle))
        }
        guard paragraphs.count > 1 else { return text }
        // 正文字号：出现最多的那个。
        var counts: [CGFloat: Int] = [:]
        for paragraph in paragraphs { if let size = paragraph.font?.pointSize { counts[size, default: 0] += paragraph.range.length } }
        let body = counts.max { $0.value < $1.value }?.key ?? 12

        func kind(_ index: Int) -> Kind {
            let paragraph = paragraphs[index]
            if paragraph.style?.textBlocks.isEmpty == false { return .table }
            let last = max(paragraph.range.location, NSMaxRange(paragraph.range) - 2)
            let lastFont = result.attribute(.font, at: last, effectiveRange: nil) as? NSFont
            if paragraph.font?.isFixedPitch == true, lastFont?.isFixedPitch == true { return .code }
            if let size = paragraph.font?.pointSize, size >= body * 1.2 { return .heading }
            return .text
        }

        func update(_ index: Int, _ change: (NSMutableParagraphStyle) -> Void) {
            let paragraph = paragraphs[index]
            // 读当前的样式（同一段可能改两次：标题的段前，和后面接表格时的段后）。
            let current = result.attribute(.paragraphStyle, at: paragraph.range.location, effectiveRange: nil) as? NSParagraphStyle
            let style = (current?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            change(style)
            result.addAttribute(.paragraphStyle, value: style, range: paragraph.range)
        }

        let kinds = paragraphs.indices.map(kind)
        var spacers: [(location: Int, size: CGFloat)] = []
        for index in paragraphs.indices.dropFirst() {
            let previous = kinds[index - 1]
            let current = kinds[index]
            if current == .heading {
                let size = paragraphs[index].font?.pointSize ?? body
                update(index) { $0.paragraphSpacingBefore = max($0.paragraphSpacingBefore, size * 0.7) }
            }
            if previous == .table, current != .table {
                // 表格后面的段落，段前间距不起作用；改成插一个空段落隔开（加在表格最后一格的段后会把格子撑高）。
                // 后面是标题时空得多一些，和代码块、正文后面的标题间距差不多。
                spacers.append((paragraphs[index].range.location, current == .heading ? body * 1.1 : body * 0.6))
            } else if current != previous, current != .heading, [Kind.table, .code].contains(current) || [Kind.table, .code].contains(previous) {
                // 进出表格、代码块：间距加在上一段的段后。
                update(index - 1) { $0.paragraphSpacing = max($0.paragraphSpacing, body * 0.6) }
            }
        }
        for spacer in spacers.reversed() {
            result.insert(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: spacer.size),
                                                                        .paragraphStyle: NSParagraphStyle.default]), at: spacer.location)
        }
        return result
    }

    // MARK: - 写 PDF

    /// 生成 PDF 前换字体：苹方、黑体、楷体等系统中文字体写进 PDF 后，「一、二、文、行」这类和康熙部首同形的字
    /// 提取出来会变成部首字符（⼀ ⽂ ⾏），复制、搜索都对不上（2026-12-11 实测）。冬青黑体没有这个问题，样子也接近苹方，
    /// 所以无衬线的中文换成冬青黑体（英文保持原字体）。宋体（衬线）没有合适的替代，保留原样。
    static func fixFontsForPDF(_ text: NSAttributedString) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: text)
        let fullRange = NSRange(location: 0, length: result.length)
        result.enumerateAttribute(.font, in: fullRange) { value, range, _ in
            let substring = (result.string as NSString).substring(with: range)
            guard substring.unicodeScalars.contains(where: isCJK) else { return }
            let font = (value as? NSFont) ?? NSFont.systemFont(ofSize: 12)
            let family = (font.familyName ?? font.fontName).lowercased()
            let isSerif = ["song", "宋", "simsun", "ming", "mincho", "fangsong", "仿宋"].contains { family.contains($0) }
            guard !isSerif else { return }
            let bold = NSFontManager.shared.traits(of: font).contains(.boldFontMask)
            let hiragino = NSFontDescriptor(name: bold ? "HiraginoSansGB-W6" : "HiraginoSansGB-W3", size: font.pointSize)
            // 原字体本身是中文字体：英文部分改用系统字体；原字体是英文字体：保留，只让汉字落到冬青黑体。
            let isCJKFamily = ["pingfang", "苹方", "heiti", "黑体", "kaiti", "楷", "hei", "yuanti", "lantinghei", "baoli", "libian", "hannotate", "hanzipen", "wawati", "xingkai"].contains { family.contains($0) }
            let base = isCJKFamily ? NSFont.systemFont(ofSize: font.pointSize, weight: bold ? .semibold : .regular) : font
            let cascaded = NSFont(descriptor: base.fontDescriptor.addingAttributes([.cascadeList: [hiragino]]), size: font.pointSize) ?? base
            result.addAttribute(.font, value: cascaded, range: range)
        }
        return result
    }

    static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x2E80...0x2FDF, 0x3000...0x303F, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0x20000...0x2FA1F: true
        default: false
        }
    }

    /// 按 A4 分页打印成 PDF（页边距 2 厘米）。中文、图片、表格都由系统排版。
    static func writePDF(_ text: NSAttributedString, to url: URL) throws {
        let text = fixFontsForPDF(text)
        let paper = NSSize(width: 595.28, height: 841.89)
        let margin: CGFloat = 56.7
        let printInfo = NSPrintInfo(dictionary: [.jobSavingURL: url])
        printInfo.jobDisposition = .save
        printInfo.paperSize = paper
        printInfo.topMargin = margin
        printInfo.bottomMargin = margin
        printInfo.leftMargin = margin
        printInfo.rightMargin = margin
        printInfo.horizontalPagination = .fit
        printInfo.verticalPagination = .automatic
        printInfo.isHorizontallyCentered = false
        printInfo.isVerticallyCentered = false

        let width = paper.width - margin * 2
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: paper.height))
        textView.isEditable = false
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.textStorage?.setAttributedString(text.length > 0 ? text : NSAttributedString(string: " "))
        if let layout = textView.layoutManager, let container = textView.textContainer {
            layout.ensureLayout(for: container)
            let used = layout.usedRect(for: container)
            textView.frame = NSRect(x: 0, y: 0, width: width, height: max(used.height, 10))
        }
        let operation = NSPrintOperation(view: textView, printInfo: printInfo)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        guard operation.run(), FileManager.default.fileExists(atPath: url.path) else { throw ConvertError.failed("生成 PDF 失败") }
    }

    // MARK: - PDF 输入

    static func convertPDF(_ request: ConvertRequest, progress: @escaping ConvertProgress) async throws {
        guard let document = PDFDocument(url: request.source) else { throw ConvertError.unreadable("读不了这个 PDF（可能加了密码）") }
        if document.isLocked { throw ConvertError.unreadable("这个 PDF 加了密码") }
        switch request.format {
        case .txt:
            let text = document.string ?? ""
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ConvertError.failed("这个 PDF 里没有文字（可能是扫描件）")
            }
            try text.write(to: request.output, atomically: true, encoding: .utf8)
        case .pdfPages:
            try await renderPages(document, request: request, progress: progress)
        default:
            throw ConvertError.unsupported("PDF 只能取文字或拆成图片")
        }
        progress(1)
    }

    /// 每页一张图，放在一个文件夹里：「名字-001.png」。
    static func renderPages(_ document: PDFDocument, request: ConvertRequest, progress: @escaping ConvertProgress) async throws {
        try FileManager.default.createDirectory(at: request.output, withIntermediateDirectories: true)
        let options = request.options.document
        let isJPEG = options.pageImageFormat == "jpeg"
        let scale = CGFloat(max(72, min(options.pageDPI, 600))) / 72
        let base = request.source.deletingPathExtension().lastPathComponent
        let digits = max(3, String(document.pageCount).count)
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            guard let page = document.page(at: index) else { continue }
            let bounds = page.bounds(for: .mediaBox)
            let rotated = page.rotation % 180 != 0
            let size = CGSize(width: ((rotated ? bounds.height : bounds.width) * scale).rounded(), height: ((rotated ? bounds.width : bounds.height) * scale).rounded())
            guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { continue }
            context.setFillColor(.white)
            context.fill(CGRect(origin: .zero, size: size))
            context.scaleBy(x: scale, y: scale)
            page.draw(with: .mediaBox, to: context)
            guard let image = context.makeImage() else { continue }
            let name = "\(base)-\(String(format: "%0\(digits)d", index + 1)).\(isJPEG ? "jpg" : "png")"
            let url = request.output.appendingPathComponent(name)
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, (isJPEG ? UTType.jpeg : UTType.png).identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(destination, image, isJPEG ? [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary : nil)
            CGImageDestinationFinalize(destination)
            progress(Double(index + 1) / Double(max(1, document.pageCount)))
            await Task.yield()
        }
    }
}
