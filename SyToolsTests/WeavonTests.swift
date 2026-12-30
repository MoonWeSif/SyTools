import AppKit
import Foundation
import PDFKit
import Testing
@testable import SyTools

/// 内置的文档互转（docs/converter-design.md 17）。
/// word-sample.docx 是自己做的样例：标题样式按中文版 Word 的编号，带目录、编号、合并单元格、图片、脚注、修订、批注、公式、文本框、嵌套表格、页眉页脚。
@Suite("格式转换：文档互转", .serialized)
@MainActor
struct WeavonTests {
    private final class Box {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sytools-weavon-\(UUID().uuidString)", isDirectory: true)
        init() { try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: folder) }
        func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
    }

    private final class Token {}

    private func sample(_ box: Box, as name: String = "合同.docx") throws -> URL {
        let source = try #require(Bundle(for: Token.self).url(forResource: "word-sample", withExtension: "docx"))
        try FileManager.default.copyItem(at: source, to: box.url(name))
        return box.url(name)
    }

    @discardableResult
    private func convert(_ source: URL, _ format: OutputFormat, to output: URL, options: DocumentOptions = DocumentOptions(),
                         engine: WeavonEngine = .bundled) async throws -> String? {
        var all = ConvertOptions()
        all.document = options
        var tools = ToolAvailability()
        tools.weavon = engine
        return try await DocumentConverter.convert(ConvertRequest(sources: [source], format: format, output: output, options: all, tools: tools), progress: { _ in })
    }

    /// 压缩包（docx、odt、epub）里的一个文件。
    private func part(_ name: String, of archive: URL) throws -> String {
        try ProcessRunner.runSync("/usr/bin/unzip", ["-p", archive.path, name], timeout: 10)
    }

    private func entries(of archive: URL) throws -> String {
        try ProcessRunner.runSync("/usr/bin/unzip", ["-l", archive.path], timeout: 10)
    }

    private func count(_ pattern: String, in text: String) -> Int {
        text.components(separatedBy: pattern).count - 1
    }

    /// 假的转换程序：一个 shell 脚本。
    private func fakeEngine(_ box: Box, _ script: String, timeout: TimeInterval = 30) throws -> WeavonEngine {
        let url = box.url("fake-\(UUID().uuidString).sh")
        try "#!/bin/sh\n\(script)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return WeavonEngine(executable: url, timeout: timeout)
    }

    private func makePNG(_ url: URL) throws {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 20, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try #require(rep.representation(using: .png, properties: [:])).write(to: url)
    }

    // MARK: - 程序本身

    @Test func bundledProgramIsUniversalAndMatchesVersion() throws {
        let path = WeavonEngine.bundled.executable.path
        #expect(FileManager.default.isExecutableFile(atPath: path))
        #expect(try ProcessRunner.runSync(path, ["--version"], timeout: 10).hasPrefix("weavon \(WeavonEngine.version) "))
        let architectures = CFBundleCopyExecutableArchitecturesForURL(WeavonEngine.bundled.executable as CFURL) as? [Int] ?? []
        #expect(Set(architectures) == [NSBundleExecutableArchitectureARM64, NSBundleExecutableArchitectureX86_64])
    }

    // MARK: - 从 Word 转出

    @Test func wordToMarkdownKeepsStructure() async throws {
        let box = Box()
        let output = box.url("合同.md")
        #expect(try await convert(try sample(box), .markdown, to: output) == nil)
        let text = try String(contentsOf: output, encoding: .utf8)
        // 大标题写回正文；Word 自己的目录（「一、总则 1」）去掉。
        #expect(text.hasPrefix("# 采购合同（示例）\n"))
        #expect(!text.contains("一、总则 1"))
        #expect(text.contains("\n# 一、总则\n"))
        #expect(text.contains("## 4.1 修订和批注"))
        #expect(text.contains("1.  第一项条款"))
        #expect(text.contains("[^1]: 脚注：本合同一式两份。"))
        #expect(text.contains("colspan=\"2\"") && text.contains("rowspan=\"2\""))
        // 修订按接受后的样子，批注不带。
        #expect(text.contains("付款期限为三十日，逾期按日计息。"))
        #expect(!text.contains("十五日") && !text.contains("利率需确认"))
        #expect(text.contains("$I = P \\times r \\times \\frac{n}{365}$"))
        #expect(text.contains("[说明网页](https://example.com/说明)"))
        #expect(!text.contains("custom-style"))
        // 图片放在旁边的文件夹里。
        #expect(text.contains("src=\"合同_media/media/"))
        #expect(FileManager.default.fileExists(atPath: box.url("合同_media/media").path))
    }

    @Test func wordToPDFUsesOurLayout() async throws {
        let box = Box()
        let output = box.url("合同.pdf")
        var options = DocumentOptions()
        options.pdfTableOfContents = true
        #expect(try await convert(try sample(box), .docPDF, to: output, options: options) == nil)
        let document = try #require(PDFDocument(url: output))
        let text = document.string ?? ""
        for expected in ["采购合同（示例）", "目录", "第一项条款", "规格与数量", "脚注：本合同一式两份", "文本框里的文字", "内层甲", "1 / \(document.pageCount)"] {
            #expect(text.contains(expected), "PDF 里缺少：\(expected)")
        }
        #expect(!text.contains("$"), "公式要排出来，不能剩下记号")
        #expect(!text.contains("一、总则 1\n一、总则"))
        let outline = try #require(document.outlineRoot)
        #expect((0..<outline.numberOfChildren).compactMap { outline.child(at: $0)?.label } == ["采购合同（示例）", "一、总则", "二、价格表", "三、附图", "四、其他内容"])
        #expect(outline.child(at: 4)?.numberOfChildren == 4)
    }

    @Test func wordToPDFCanKeepOriginalFonts() async throws {
        let box = Box()
        var options = DocumentOptions()
        options.pdfKeepsFonts = true
        try await convert(try sample(box), .docPDF, to: box.url("a.pdf"), options: options)
        let document = try #require(PDFDocument(url: box.url("a.pdf")))
        #expect(document.string?.contains("采购合同") == true)
        #expect(document.outlineRoot == nil)
    }

    @Test func wordToWebPageODTRTFAndText() async throws {
        let box = Box()
        let word = try sample(box)
        try await convert(word, .html, to: box.url("a.html"))
        let html = try String(contentsOf: box.url("a.html"), encoding: .utf8)
        #expect(html.contains("src=\"data:image/png;base64,"))
        #expect(!html.contains("file://") && !html.contains("<script"))
        #expect(html.contains("colspan=\"2\"") && html.contains("一式两份") && html.contains("<h1"))

        try await convert(word, .odt, to: box.url("a.odt"))
        let odt = try part("content.xml", of: box.url("a.odt"))
        #expect(count("<text:h ", in: odt) == 8)
        #expect(odt.contains("<draw:image") && odt.contains("<text:note ") && odt.contains("spanned=\"2\""))

        // RTF 用系统写：表格、编号都在，图片带不上要说明。
        #expect(try await convert(word, .rtf, to: box.url("a.rtf")) == "RTF 里不带图片")
        let rtf = try NSAttributedString(url: box.url("a.rtf"), options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
        #expect(rtf.string.contains("一式两份"))
        let cell = (rtf.string as NSString).range(of: "规格与数量")
        let style = rtf.attribute(.paragraphStyle, at: cell.location, effectiveRange: nil) as? NSParagraphStyle
        #expect((style?.textBlocks.first as? NSTextTableBlock)?.columnSpan == 2)

        try await convert(word, .txt, to: box.url("a.txt"))
        let text = try String(contentsOf: box.url("a.txt"), encoding: .utf8)
        #expect(text.contains("[1] 脚注：本合同一式两份。"))
        #expect(text.contains("斜体下划线删除线上标下标红字高亮"))
    }

    @Test func epubKeepsTitleLanguageAndOpensAgain() async throws {
        let box = Box()
        let epub = box.url("书.epub")
        try await convert(try sample(box), .epub, to: epub)
        let package = try part("EPUB/content.opf", of: epub)
        #expect(package.contains(">采购合同（示例）</dc:title>"))
        #expect(package.contains("<dc:language>zh-CN</dc:language>"))
        #expect(!package.contains("sy-title"))
        // EPUB 也能当原文件。
        try await convert(epub, .docPDF, to: box.url("书.pdf"))
        #expect(PDFDocument(url: box.url("书.pdf"))?.string?.contains("第一项条款") == true)
        // 没有标题的用文件名。
        try "只有一段中文。".write(to: box.url("随笔.md"), atomically: true, encoding: .utf8)
        try await convert(box.url("随笔.md"), .epub, to: box.url("随笔.epub"))
        #expect(try part("EPUB/content.opf", of: box.url("随笔.epub")).contains(">随笔</dc:title>"))
    }

    // MARK: - 转成 Word

    @Test func markdownToWordKeepsTablesNotesMathAndImages() async throws {
        let box = Box()
        try makePNG(box.url("图 1.png"))
        let source = box.url("报告.md")
        try """
        ---
        title: 季度报告
        author: 研发部
        ---

        ## 第一节

        这是**“重点”**内容，脚注[^n]，价格 $5 和 $6，公式 $E = mc^2$，H<sub>2</sub>O。

        > [!NOTE]
        > 提示框里的内容。

        | 名称 | 数量 |
        |:--|--:|
        | 苹果 | 3 |

        <table><tr><th colspan="2">合并表头</th></tr><tr><td>甲</td><td>乙</td></tr></table>

        <details><summary>折叠标题</summary>折叠里的内容</details>

        1. 第一
           - 子项
        2. 第二

        - [x] 做完了
        - [ ] 没做完

        ```swift
        let a = 1
        ```

        ![示意图](<图 1.png>)

        ![网上的](https://example.com/x.png)

        [^n]: 脚注内容。
        """.write(to: source, atomically: true, encoding: .utf8)
        let output = box.url("报告.docx")
        #expect(try await convert(source, .docx, to: output) == "有 1 张图片没带上（找不到，或者在网上）")
        let xml = try part("word/document.xml", of: output)
        #expect(count("<w:tbl>", in: xml) == 2)
        #expect(xml.contains("gridSpan"))
        #expect(xml.contains("w:val=\"Title\"") && xml.contains("季度报告") && xml.contains("研发部"))
        #expect(xml.contains("w:val=\"Heading2\""))
        #expect(count("<w:footnoteReference", in: xml) == 1)
        #expect(try part("word/footnotes.xml", of: output).contains("脚注内容。"))
        #expect(count("<m:oMath>", in: xml) == 1)
        #expect(xml.contains("<w:numPr>") && xml.contains("subscript"))
        #expect(count("media/", in: try entries(of: output)) == 1)
        #expect(try part("word/_rels/document.xml.rels", of: output).contains("https://example.com/x.png"))
        let text = try NSAttributedString(url: output, options: [.documentType: NSAttributedString.DocumentType.officeOpenXML], documentAttributes: nil).string
        for expected in ["价格 $5 和 $6", "注意", "提示框里的内容", "合并表头", "折叠标题", "折叠里的内容", "☑ 做完了", "☐ 没做完", "图 1　示意图", "［图片：网上的］", "这是“重点”内容"] {
            #expect(text.contains(expected), "Word 里缺少：\(expected)")
        }
        // 用的是我们自己的样式和 A4 纸。
        #expect(try part("word/styles.xml", of: output).contains("w:ascii=\"Times New Roman\" w:hAnsi=\"Times New Roman\" w:eastAsia=\"宋体\""))
        #expect(xml.contains("w:w=\"11906\""))
    }

    /// 论文、报告的通行格式：宋体小四、首行缩进、标题居中、表题在上、三线表、页码。
    @Test func wordUsesStandardReportLayout() async throws {
        let box = Box()
        try makePNG(box.url("图.png"))
        try """
        # 测试报告

        ## 一、背景

        　　自己打了空格的段落，时延为 85（μs）。

        表格就在下面，**表 1** 写在句子里不算表题。

        | 甲 | 乙 |
        |--|--|
        | 1 | 2 |

        两个表格之间的一段。

        **表 1**　结果

        <table><thead><tr><th rowspan="2">方法</th><th colspan="2">指标</th></tr><tr><th>甲</th><th>乙</th></tr></thead><tbody><tr><td>一</td><td>1</td><td>2</td></tr></tbody></table>

        后面的一段。

        $$
        a = b
        $$

        ![](图.png)
        """.write(to: box.url("a.md"), atomically: true, encoding: .utf8)
        let output = box.url("a.docx")
        #expect(try await convert(box.url("a.md"), .docx, to: output) == nil)
        let xml = try part("word/document.xml", of: output)
        let styles = try part("word/styles.xml", of: output)
        /// 每段的样式和文字。
        let paragraphs = xml.matches(of: #/<w:p>\s*<w:pPr>\s*<w:pStyle w:val="(\w+)" />(.*?)</w:p>/#.dotMatchesNewlines()).map { match in
            (style: String(match.1), text: match.2.matches(of: #/<w:t[^>]*>([^<]*)/#).map { String($0.1) }.joined(), xml: String(match.2))
        }
        func style(_ text: String) -> String? { paragraphs.first { $0.text.hasPrefix(text) }?.style }
        func settings(_ text: String) -> String { paragraphs.first { $0.text.hasPrefix(text) }?.xml ?? "" }

        #expect(style("测试报告") == "Title")
        #expect(style("一、背景") == "Heading2")
        #expect(style("自己打了空格的段落") == "FirstParagraph")
        #expect(style("表格就在下面") == "BodyText")
        #expect(style("表 1　结果") == "TableCaption" && !settings("表 1　结果").contains("<w:b />"))
        #expect(paragraphs.contains { $0.style == "Equation" && $0.xml.contains("oMathPara") })
        #expect(paragraphs.contains { $0.style.hasSuffix("Figure") && $0.xml.contains("w:drawing") })
        // 没有表题的表格和前后的正文之间留空；有表题的不用。
        #expect(settings("表格就在下面").contains("<w:spacing w:after=\"160\"/>"))
        #expect(settings("两个表格之间").contains("<w:spacing w:before=\"160\"/>"))
        #expect(settings("后面的一段").contains("<w:spacing w:before=\"160\"/>"))
        // μs 用西文字体，两边的中文括号不变。
        #expect(xml.contains(#/(?:<w:rPr>(?:(?!hint).)*</w:rPr>|<w:r>)<w:t xml:space="preserve">μs</w:t>/#))
        // 两行表头：线画在第二行下面，跨列的格子下面一条细线。
        #expect(count("<w:bottom w:val=\"single\" w:sz=\"8\"", in: xml) == 3)
        #expect(count("<w:bottom w:val=\"single\" w:sz=\"4\"", in: xml) == 1)

        #expect(styles.contains("<w:sz w:val=\"24\"/>") || styles.contains("<w:sz w:val=\"24\" />"))
        #expect(styles.contains("w:firstLine=\"480\"") && styles.contains("w:eastAsia=\"黑体\""))
        // 引用只缩进，不画竖线。
        let quote = try #require(styles.firstMatch(of: #/<w:style [^>]*w:styleId="BlockText".*?</w:style>/#.dotMatchesNewlines())?.output)
        #expect(quote.contains("w:left=\"480\"") && quote.contains("w:right=\"480\"") && !quote.contains("pBdr"))
        #expect(xml.contains("w:footerReference"))
        #expect(try part("word/footer1.xml", of: output).contains("PAGE"))
        #expect(try ProcessRunner.runSync("/usr/bin/unzip", ["-tq", output.path], timeout: 10).contains("No errors"))
    }

    @Test func wordTouchUpLeavesOtherContentAlone() {
        let oneRow = "<w:p><w:pPr><w:pStyle w:val=\"TableCaption\" /></w:pPr></w:p><w:tbl><w:tr><w:trPr><w:tblHeader w:val=\"on\" /></w:trPr><w:tc><w:tcPr /><w:p></w:p></w:tc></w:tr></w:tbl>"
            + "<w:p><w:pPr><w:pStyle w:val=\"Heading2\" /></w:pPr></w:p><w:r><w:t xml:space=\"preserve\">μs</w:t></w:r>"
        #expect(WordTouchUp.rewrite(oneRow) == oneRow)
        #expect(WordTouchUp.rewrite("") == "")
        // 套在格子里的表格：只处理最外面那个的前后，内容一个不少。
        let body = "<w:p><w:pPr><w:pStyle w:val=\"BodyText\" /></w:pPr></w:p>"
        let nested = body + "<w:tbl><w:tr><w:tc><w:tbl><w:tr></w:tr></w:tbl><w:p><w:pPr /></w:p></w:tc></w:tr></w:tbl>" + body + "<w:tbl></w:tbl>" + body
        let result = WordTouchUp.rewrite(nested)
        #expect(result.replacing(#/<w:spacing [^>]*>/#, with: "") == nested)
        #expect(result.matches(of: #/<w:spacing [^>]*>/#).map { String($0.output) }
            == ["<w:spacing w:after=\"160\"/>", "<w:spacing w:before=\"160\" w:after=\"160\"/>", "<w:spacing w:before=\"160\"/>"])
        // 编号在前、缩进在后，间距插在中间。
        let item = "<w:p><w:pPr><w:pStyle w:val=\"Compact\" /><w:numPr></w:numPr><w:ind w:left=\"720\" /></w:pPr></w:p><w:tbl></w:tbl>"
        #expect(WordTouchUp.rewrite(item).contains("</w:numPr><w:spacing w:after=\"160\"/><w:ind "))
    }

    @Test func equationNumbersGoToTheRightInWord() async throws {
        let box = Box()
        try """
        $$
        E = mc^2 \\tag{1}
        $$

        $$
        \\begin{equation}
        \\begin{cases} a, & x < 1 \\\\ b, & \\text{其他} \\end{cases} \\label{eq:b}
        \\end{equation}
        $$

        没有编号 $$x + y$$ 的，和式 \\eqref{eq:b}。
        """.write(to: box.url("a.md"), atomically: true, encoding: .utf8)
        try await convert(box.url("a.md"), .docx, to: box.url("a.docx"))
        let xml = try part("word/document.xml", of: box.url("a.docx"))
        #expect(count("<m:maxDist m:val=\"1\"/>", in: xml) == 2)
        #expect(count("<m:t>#</m:t></m:r><m:r><m:rPr><m:nor/></m:rPr><m:t>(1)</m:t>", in: xml) == 2)
        #expect(!xml.contains(WordEquationNumbers.marker) && !xml.contains("tag") && !xml.contains("eqref"))
        #expect(try ProcessRunner.runSync("/usr/bin/unzip", ["-tq", box.url("a.docx").path], timeout: 10).contains("No errors"))
        let text = try NSAttributedString(url: box.url("a.docx"), options: [.documentType: NSAttributedString.DocumentType.officeOpenXML], documentAttributes: nil).string
        #expect(text.contains("和式 (1)。"))
        // 别的格式：编号跟在公式后面。
        try await convert(box.url("a.md"), .txt, to: box.url("a.txt"))
        #expect(try String(contentsOf: box.url("a.txt"), encoding: .utf8).contains("(1)"))
    }

    @Test func equationNumberRewriteLeavesOtherContentAlone() {
        let mark = WordEquationNumbers.marker
        let plain = "<w:p><m:oMathPara><m:oMath><m:r><m:t>x</m:t></m:r></m:oMath></m:oMathPara></w:p>"
        #expect(WordEquationNumbers.rewrite(plain).xml == plain)
        #expect(WordEquationNumbers.rewrite(plain).count == 0)
        let numbered = "<m:oMathPara><m:oMathParaPr/><m:oMath><m:r><m:t>x</m:t></m:r><m:r><m:t> </m:t></m:r><m:r><m:rPr><m:nor /></m:rPr><m:t>\(mark)(A.1)</m:t></m:r></m:oMath></m:oMathPara>"
        let result = WordEquationNumbers.rewrite("前" + plain + numbered + "后")
        #expect(result.count == 1)
        #expect(result.xml == "前" + plain + "<m:oMathPara><m:oMathParaPr/><m:oMath><m:eqArr><m:eqArrPr><m:maxDist m:val=\"1\"/></m:eqArrPr><m:e><m:r><m:t>x</m:t></m:r><m:r><m:t>#</m:t></m:r>"
            + "<m:r><m:rPr><m:nor/></m:rPr><m:t>(A.1)</m:t></m:r></m:e></m:eqArr></m:oMath></m:oMathPara>后")
    }

    @Test func plainTextKeepsLinesAndIndent() async throws {
        let box = Box()
        try "　　第一段 *不是斜体*\n    缩进 <b>\n\n# 不是标题".write(to: box.url("a.txt"), atomically: true, encoding: .utf8)
        try await convert(box.url("a.txt"), .docx, to: box.url("a.docx"))
        let text = try NSAttributedString(url: box.url("a.docx"), options: [.documentType: NSAttributedString.DocumentType.officeOpenXML], documentAttributes: nil).string
        // 段首的「　　」换成样式里的首行缩进。
        #expect(text.trimmingCharacters(in: .newlines) == "第一段 *不是斜体*\n\u{A0}\u{A0}\u{A0}\u{A0}缩进 <b>\n# 不是标题")
        #expect(!(try part("word/document.xml", of: box.url("a.docx"))).contains("Heading"))
    }

    @Test func skipsFilesAlreadyInThatFormat() throws {
        let box = Box()
        let model = ConvertModel(defaults: UserDefaults(suiteName: "sytools-tests-\(UUID().uuidString)")!, detectTools: false, persistsSettings: false)
        try "文字".write(to: box.url("a.mkd"), atomically: true, encoding: .utf8)
        model.add([try sample(box), box.url("a.mkd")])
        model.formats[.document] = .docx
        #expect(model.items.map { model.problem(for: $0) } == ["已经是 Word（DOCX）", nil])
        #expect(model.previewPlan(for: model.items[0]) == .unavailable("这个文件已经是 Word（DOCX），不用转。"))
        model.formats[.document] = .markdown
        #expect(model.items.map { model.problem(for: $0) } == [nil, "已经是 Markdown"])
    }

    // MARK: - 旧格式

    @Test func legacyChineseRTFIsNotGarbled() async throws {
        let box = Box()
        let gbk = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let title = "采购合同：双方协商一致"
        let escaped = try #require(title.data(using: gbk)).map { String(format: "\\'%02x", $0) }.joined()
        let header = "{\\rtf1\\ansi\\ansicpg936\\deff0{\\fonttbl{\\f0\\fnil\\fcharset134 SimSun;}}\\f0\\fs24 "
        try "\(header)\(escaped)\\par}".write(to: box.url("老.rtf"), atomically: true, encoding: .ascii)
        #expect(DocumentConverter.usesLegacyEncoding("\(header)\(escaped)\\par}"))
        try await convert(box.url("老.rtf"), .txt, to: box.url("老.txt"))
        #expect(try String(contentsOf: box.url("老.txt"), encoding: .utf8).contains(title))

        // Word 现在的写法：\u19968 后面跟着替代字符，不用转。
        let unicode = try title.map { character -> String in
            let bytes = try #require(String(character).data(using: gbk)).map { String(format: "\\'%02x", $0) }.joined()
            return "\\u\(character.unicodeScalars.first!.value)\(bytes)"
        }.joined()
        try "\(header)\\uc2 \(unicode)\\par}".write(to: box.url("新.rtf"), atomically: true, encoding: .ascii)
        #expect(!DocumentConverter.usesLegacyEncoding("\(header)\\uc2 \(unicode)\\par}"))
        try await convert(box.url("新.rtf"), .txt, to: box.url("新.txt"))
        #expect(try String(contentsOf: box.url("新.txt"), encoding: .utf8).contains(title))
    }

    @Test func richTextParagraphsStaySeparate() async throws {
        #expect(DocumentConverter.paragraphBreaks(in: "a\\\nb\\\\\nc\\\r\nd") == "a\\par\nb\\\\\nc\\par\nd")
        let box = Box()
        let text = NSAttributedString(string: "第一段\n第二段\n第三段")
        try text.data(from: NSRange(location: 0, length: text.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]).write(to: box.url("a.rtf"))
        try await convert(box.url("a.rtf"), .docx, to: box.url("a.docx"))
        let xml = try part("word/document.xml", of: box.url("a.docx"))
        #expect(count("<w:p>", in: xml) == 3)
        #expect(!xml.contains("<w:br"))
    }

    @Test func richTextTablesSurviveIntoWord() async throws {
        let box = Box()
        let text = try DocumentConverter.fromHTML(MarkdownHTML.document(body: "<p>前</p><table><tr><td>甲</td><td>乙</td></tr></table><p>后</p>", title: ""))
        try text.data(from: NSRange(location: 0, length: text.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.docFormat])
            .write(to: box.url("旧.doc"))
        try text.data(from: NSRange(location: 0, length: text.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
            .write(to: box.url("新.rtf"))
        for name in ["旧.doc", "新.rtf"] {
            let output = box.url(name + ".docx")
            #expect(try await convert(box.url(name), .docx, to: output) == nil)
            #expect(count("<w:tbl>", in: try part("word/document.xml", of: output)) == 1, "\(name) 的表格丢了")
        }
    }

    @Test func gbkWebPageAndNeighbouringImage() async throws {
        let box = Box()
        try makePNG(box.url("a.png"))
        let gbk = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        try #require("<html><head><meta charset=\"gbk\"><title>标题</title></head><body><p>中文网页</p><img src=\"a.png\"></body></html>".data(using: gbk)).write(to: box.url("旧网页.html"))
        #expect(try await convert(box.url("旧网页.html"), .docx, to: box.url("a.docx")) == nil)
        #expect(try part("word/document.xml", of: box.url("a.docx")).contains("中文网页"))
        #expect(count("media/", in: try entries(of: box.url("a.docx"))) == 1)
    }

    // MARK: - 出错

    @Test func fallsBackWhenProgramFailsCrashesOrHangs() async throws {
        let box = Box()
        let word = try sample(box)
        for (name, script, timeout, reason) in [("失败", "echo boom >&2; exit 5", 30.0, "转换失败：boom"), ("崩溃", "kill -SEGV $$", 30.0, "程序意外退出"),
                                                ("卡死", "trap '' TERM; while :; do sleep 0.2; done", 1.0, "超过 1 秒还没转完，已经停下")] {
            let output = box.url("\(name).txt")
            let start = Date()
            let note = try await convert(word, .txt, to: output, engine: try fakeEngine(box, script, timeout: timeout))
            #expect(note?.hasPrefix("简化转换") == true && note?.contains(reason) == true, "\(name)：\(note ?? "没有说明")")
            #expect(try String(contentsOf: output, encoding: .utf8).contains("第一项条款"))
            #expect(Date().timeIntervalSince(start) < 10)
        }
        // 系统不会写 Markdown、EPUB，也读不了 EPUB：直接报错。
        await #expect(throws: ConvertError.self) { try await convert(word, .epub, to: box.url("x.epub"), engine: try fakeEngine(box, "exit 5")) }
        #expect(!DocumentConverter.canFallBack(box.url("a.epub"), to: .docPDF))
    }

    @Test func cancellingStopsTheProgram() async throws {
        let box = Box()
        let word = try sample(box)
        let engine = try fakeEngine(box, "touch '\(box.url("started").path)'; exec sleep 30")
        let task = Task { try await convert(word, .txt, to: box.url("a.txt"), engine: engine) }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: box.url("started").path) { try await Task.sleep(for: .milliseconds(50)) }
        let start = Date()
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("取消后不应该转完")
        } catch {
            guard case ConvertError.cancelled = error else { Issue.record("应该是取消：\(error)"); return }
        }
        #expect(Date().timeIntervalSince(start) < 5)
        #expect(!FileManager.default.fileExists(atPath: box.url("a.txt").path))
    }

    @Test func damagedAndEncryptedFilesExplainWhy() async throws {
        let box = Box()
        try Data(contentsOf: try sample(box)).prefix(3000).write(to: box.url("坏.docx"))
        try (Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]) + Data(repeating: 0, count: 2000)).write(to: box.url("加密.docx"))
        func message(_ name: String, _ format: OutputFormat) async -> String {
            do { return try await convert(box.url(name), format, to: box.url("x.\(format.fileExtension)")) ?? "转好了" } catch { return (error as? LocalizedError)?.errorDescription ?? "\(error)" }
        }
        #expect(await message("坏.docx", .txt) == "文件不完整或已经损坏")
        #expect(await message("坏.docx", .markdown) == "文件不完整或已经损坏")
        #expect(await message("加密.docx", .txt) == "读不了这个文档：加了密码，或者已经损坏")
    }

    @Test func ignoresProjectSettingsNextToTheFile() async throws {
        let box = Box()
        let word = try sample(box)
        try await convert(word, .markdown, to: box.url("一.md"))
        try "metadata:\n  title: 被配置文件改了\nstandalone: true\n".write(to: box.url("weavon.yaml"), atomically: true, encoding: .utf8)
        try await convert(word, .markdown, to: box.url("二.md"))
        let first = try String(contentsOf: box.url("一.md"), encoding: .utf8).replacingOccurrences(of: "一_media", with: "二_media")
        #expect(try String(contentsOf: box.url("二.md"), encoding: .utf8) == first)
    }

    @Test func routes() {
        let options = DocumentOptions()
        func route(_ name: String, _ format: OutputFormat, _ options: DocumentOptions = DocumentOptions()) -> DocumentConverter.Route {
            DocumentConverter.route(for: URL(fileURLWithPath: "/x/\(name)"), format: format, options: options)
        }
        #expect(route("a.docx", .docPDF) == .restyled)
        #expect(route("a.doc", .docPDF) == .system)
        #expect(route("a.rtf", .html) == .system)
        #expect(route("a.txt", .docPDF) == .system)
        #expect(route("a.md", .docx) == .weavon)
        #expect(route("a.md", .rtf) == .system)
        var keeps = options
        keeps.pdfKeepsFonts = true
        #expect(route("a.docx", .docPDF, keeps) == .system)
        #expect(route("a.epub", .docPDF, keeps) == .restyled)
        // 以前存下的设置里没有这个选项。
        let old = try? JSONDecoder().decode(DocumentOptions.self, from: Data("{\"pageDPI\":300}".utf8))
        #expect(old?.pdfKeepsFonts == false && old?.pageDPI == 300)
    }
}
