import AppKit
import PDFKit
import UniformTypeIdentifiers
import WebKit

/// Markdown 排版（docs/converter-design.md 11）：内置的 markdown-it 解析，按 markdown-render.css 用系统的网页引擎排版，
/// 打印成 A4 PDF，再加页码、书签、文档属性。转网页、转 Word 等富文本也用同一套解析。
/// 网页引擎只能在主线程用。
@MainActor
enum MarkdownRenderer {
    /// 给 markdown-render.js 的选项。
    struct PageOptions: Encodable {
        enum Mode: String, Encodable { case print, html, richtext, exchange }
        var mode: Mode
        var toc = false
        var indent = false
        var fallbackTitle = ""
        /// 粘贴进草稿的图片：原文里只写文件名，实际在 assetBase 文件夹里。
        var assets: [String] = []
        var assetBase = ""
        /// 相对路径的图片换成完整地址（导出网页时要把图片嵌进去）。
        var absoluteImages = false
    }

    /// 草稿里的图片：文件夹和其中的文件名。
    nonisolated struct Assets: Equatable, Sendable {
        var folder: URL
        var names: [String]
    }

    /// 排好的 PDF 的信息：每个标题在原文第几行、在 PDF 哪一页哪个位置；哪些图片没加载出来。
    struct RenderResult {
        struct Heading: Equatable {
            var level: Int
            var text: String
            var line: Int
            var pageIndex: Int
            var point: CGPoint
        }

        var title: String
        var headings: [Heading]
        var missingImages: [String]
    }

    /// markdown-render.js 渲染完放在 window.__syMeta 里的信息。
    struct Meta: Decodable {
        struct Heading: Decodable {
            var level: Int
            var text: String
            var id: String
            var isTitle: Bool
            /// 在原文第几行（从 0 数）；用 HTML 写的标题没有，为 -1。
            var line: Int
        }

        var title: String
        var author: String
        var headings: [Heading]
        var error: String
    }

    static let vendorScripts = ["markdown-it.min", "markdown-it-footnote.min", "markdown-it-deflist.min", "highlight.min", "temml.min"]

    // MARK: - 对外

    /// Markdown → PDF。
    @discardableResult
    static func writePDF(markdown: String, base: URL, title: String, options: DocumentOptions, assets: Assets? = nil,
                         to output: URL) async throws -> RenderResult {
        try await PrintLock.shared.run {
            var pageOptions = PageOptions(mode: .print, toc: options.pdfTableOfContents, indent: options.pdfIndent, fallbackTitle: title)
            pageOptions.use(assets)
            let page = try await RenderedPage.load(markdown: markdown, base: base, options: pageOptions)
            defer { page.close() }
            let meta = try await page.meta()
            let missing = (try? await page.webView.evaluateJavaScript("window.__syMissingImages()")) as? [String] ?? []
            let first = FileManager.default.temporaryDirectory.appendingPathComponent("SyTools-PDFPass-\(UUID().uuidString).pdf")
            defer { try? FileManager.default.removeItem(at: first) }
            try await page.printPDF(to: first)
            var positions = PDFFinisher.headingPositions(in: first)
            var printed = first
            // 目录页：第一遍排完知道每个标题在第几页，填进目录再排一遍（目录本身的长度不变，页码不会再动）。
            if options.pdfTableOfContents, positions.count == meta.headings.count, !meta.headings.isEmpty {
                var pages: [String: Int] = [:]
                for (heading, position) in zip(meta.headings, positions) { pages[heading.id] = position.pageIndex + 1 }
                let json = String(data: try JSONEncoder().encode(pages), encoding: .utf8) ?? "{}"
                _ = try await page.webView.evaluateJavaScript("window.__sySetPages(\(json))")
                let second = FileManager.default.temporaryDirectory.appendingPathComponent("SyTools-PDFPass-\(UUID().uuidString).pdf")
                try await page.printPDF(to: second)
                positions = PDFFinisher.headingPositions(in: second)
                printed = second
            }
            defer { if printed != first { try? FileManager.default.removeItem(at: printed) } }
            try PDFFinisher.finish(printed, to: output, headings: meta.headings, positions: positions,
                                   title: meta.title.isEmpty ? title : meta.title, author: meta.author)
            let headings = positions.count == meta.headings.count ? zip(meta.headings, positions).map { heading, position in
                RenderResult.Heading(level: heading.level, text: heading.text, line: heading.line, pageIndex: position.pageIndex, point: position.point)
            } : []
            return RenderResult(title: meta.title.isEmpty ? title : meta.title, headings: headings, missingImages: missing)
        }
    }

    /// 先排一页空的：网页引擎第一次启动要一秒多，打开编辑窗口时提前热好。
    static func warmUp() async {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("SyTools-PDFPass-\(UUID().uuidString).pdf")
        try? await writePDF(markdown: "一 a `b` $x$", base: FileManager.default.temporaryDirectory, title: "", options: DocumentOptions(), to: output)
        try? FileManager.default.removeItem(at: output)
    }

    /// 网页文件 → PDF：原样交给网页引擎打印（它自己的样式），加页码和文档属性。
    static func writePDF(htmlFile: URL, title: String, to output: URL) async throws {
        try await PrintLock.shared.run {
            let page = RenderedPage()
            defer { page.close() }
            try await page.load(file: htmlFile)
            // 中文接上冬青黑体，复制出来的文字才对（见 print-cjk-fonts.js）。
            let fonts = try String(contentsOf: try MarkdownRenderer.resource("print-cjk-fonts", "js"), encoding: .utf8)
            _ = try? await page.webView.evaluateJavaScript(fonts)
            let printed = FileManager.default.temporaryDirectory.appendingPathComponent("SyTools-PDFPass-\(UUID().uuidString).pdf")
            defer { try? FileManager.default.removeItem(at: printed) }
            try await page.printPDF(to: printed)
            let pageTitle = ((try? await page.webView.evaluateJavaScript("document.title")) as? String) ?? ""
            try PDFFinisher.finish(printed, to: output, headings: [], positions: [],
                                   title: pageTitle.isEmpty ? title : pageTitle, author: "")
        }
    }

    /// Markdown → 独立的网页：样式内嵌、不带脚本，用浏览器打开和 PDF 看起来一样。
    /// embedsImages：本地图片转成 data: 嵌进网页，存到哪里都能显示（编辑窗口导出时用）。
    static func standaloneHTML(markdown: String, base: URL, title: String, options: DocumentOptions = DocumentOptions(),
                               assets: Assets? = nil, embedsImages: Bool = false) async throws -> String {
        var pageOptions = PageOptions(mode: .html, indent: options.pdfIndent, fallbackTitle: title)
        pageOptions.use(assets)
        pageOptions.absoluteImages = embedsImages
        let page = try await RenderedPage.load(markdown: markdown, base: base, options: pageOptions)
        defer { page.close() }
        let meta = try await page.meta()
        _ = try? await page.webView.evaluateJavaScript("document.querySelectorAll('[data-sy-src]').forEach(function (i) { i.removeAttribute('data-sy-src'); }); true")
        var main = (try await page.webView.evaluateJavaScript("document.querySelector('main').outerHTML") as? String) ?? ""
        if embedsImages { main = embedLocalImages(main) }
        let css = try String(contentsOf: try resource("markdown-render", "css"), encoding: .utf8)
        return """
            <!DOCTYPE html>
            <html lang="zh-CN">
            <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <meta name="generator" content="SyTools">
            <title>\(MarkdownHTML.escape(meta.title.isEmpty ? title : meta.title))</title>
            <style>
            \(css)
            </style>
            </head>
            <body>
            \(main)
            </body>
            </html>

            """
    }

    /// Markdown → 给系统富文本读的网页正文（转 Word、RTF、ODT、纯文本用）：不着色、任务框换成 ☐☑、公式留原文。
    static func richTextBody(markdown: String, base: URL, assets: Assets? = nil) async throws -> String {
        var pageOptions = PageOptions(mode: .richtext)
        pageOptions.use(assets)
        let page = try await RenderedPage.load(markdown: markdown, base: base, options: pageOptions)
        defer { page.close() }
        _ = try await page.meta()
        return (try await page.webView.evaluateJavaScript("document.querySelector('main').innerHTML") as? String) ?? ""
    }

    /// Markdown → 给 Weavon 读的网页（转 Word、ODT、EPUB、纯文本用）：公式是 MathML，脚注带 Weavon 认得的标记，图片是完整地址，
    /// 开头 YAML 里的标题、作者、日期放在网页属性里；打不开的和网上的图片换成文字。title 是适合当文档标题的文字。
    static func exchangeHTML(markdown: String, base: URL, title: String,
                             assets: Assets? = nil) async throws -> (html: String, title: String, missingImages: Int) {
        var pageOptions = PageOptions(mode: .exchange, fallbackTitle: title)
        pageOptions.use(assets)
        pageOptions.absoluteImages = true
        let page = try await RenderedPage.load(markdown: markdown, base: base, options: pageOptions)
        defer { page.close() }
        let meta = try await page.meta()
        let missing = (try await page.webView.evaluateJavaScript("window.__syDropMissingImages()") as? Int) ?? 0
        let body = (try await page.webView.evaluateJavaScript("document.querySelector('main').innerHTML") as? String) ?? ""
        let head = (try await page.webView.evaluateJavaScript("window.__syHead || ''") as? String) ?? ""
        return ("<!DOCTYPE html>\n<html lang=\"zh-CN\"><head><meta charset=\"utf-8\">\(head)</head>\n<body>\n\(body)\n</body></html>\n", meta.title, missing)
    }

    /// 网页里 src 指向本地文件的图片换成 data: 地址。读不到的保持原样。
    static func embedLocalImages(_ html: String) -> String {
        guard let pattern = try? NSRegularExpression(pattern: "src=\"(file://[^\"]+)\"") else { return html }
        let source = html as NSString
        var result = html
        var done = Set<String>()
        for match in pattern.matches(in: html, range: NSRange(location: 0, length: source.length)) {
            let address = source.substring(with: match.range(at: 1))
            guard done.insert(address).inserted, let url = URL(string: address.replacingOccurrences(of: "&amp;", with: "&")),
                  let data = try? Data(contentsOf: url) else { continue }
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "image/png"
            result = result.replacingOccurrences(of: "src=\"\(address)\"", with: "src=\"data:\(mime);base64,\(data.base64EncodedString())\"")
        }
        return result
    }

    // MARK: - 资源

    private nonisolated final class BundleToken {}

    nonisolated static func resource(_ name: String, _ ext: String) throws -> URL {
        let bundle = Bundle(for: BundleToken.self)
        if let url = bundle.url(forResource: name, withExtension: ext) ?? bundle.url(forResource: name, withExtension: ext, subdirectory: "MarkdownRenderer") {
            return url
        }
        throw ConvertError.failed("App 里缺少排版文件 \(name).\(ext)，请重新安装 SyTools")
    }

    /// 排版用的整页网页：Markdown 原文和选项放在 JSON 块里，脚本和样式用文件链接引用 App 里的资源。
    static func pageHTML(markdown: String, base: URL, options: PageOptions) throws -> String {
        let encoder = JSONEncoder()
        // JSONEncoder 默认把 / 写成 \/，原文里的 </script> 不会提前结束 JSON 块。
        let source = String(data: try encoder.encode(markdown), encoding: .utf8) ?? "\"\""
        let settings = String(data: try encoder.encode(options), encoding: .utf8) ?? "{}"
        let css = try resource("markdown-render", "css").absoluteString
        let scripts = try (vendorScripts + ["markdown-render"]).map { "<script src=\"\(try resource($0, "js").absoluteString)\"></script>" }
        var folder = base.absoluteString
        if !folder.hasSuffix("/") { folder += "/" }
        return """
            <!DOCTYPE html>
            <html lang="zh-CN">
            <head>
            <meta charset="utf-8">
            <meta http-equiv="Content-Security-Policy" content="script-src file:; object-src 'none'">
            <base href="\(MarkdownHTML.escape(folder))">
            <link rel="stylesheet" href="\(css)">
            </head>
            <body>
            <script type="application/json" id="sy-source">\(source)</script>
            <script type="application/json" id="sy-options">\(settings)</script>
            \(scripts.joined(separator: "\n"))
            </body>
            </html>
            """
    }
}

extension MarkdownRenderer.PageOptions {
    mutating func use(_ assets: MarkdownRenderer.Assets?) {
        guard let assets, !assets.names.isEmpty else { return }
        self.assets = assets.names
        assetBase = assets.folder.absoluteString
        if !assetBase.hasSuffix("/") { assetBase += "/" }
    }
}

// MARK: - 网页引擎里的一页

/// 不显示的网页视图：载入、读脚本结果、打印成 PDF。
@MainActor
final class RenderedPage: NSObject, WKNavigationDelegate {
    let webView: WKWebView
    private let window: NSWindow
    private var loading: CheckedContinuation<Void, Error>?
    private var printing: CheckedContinuation<Bool, Never>?
    private var temporaryFile: URL?
    /// 只许载入排版页面自己：原文里的内容不能把页面带到别处去（用户自己的网页文件不限制）。
    private var staysOnPage = false

    /// A4 去掉左右页边距的宽度（打印时按 @page 重新排，这个只影响屏幕上的初排）。
    static let contentWidth: CGFloat = 595.28 - 2 * 56.69

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: Self.contentWidth, height: 800), configuration: configuration)
        window = NSWindow(contentRect: webView.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        super.init()
        window.contentView = webView
        webView.navigationDelegate = self
    }

    /// 排一份 Markdown。网页写到临时文件再载入，这样能读到 Markdown 旁边的本地图片。
    static func load(markdown: String, base: URL, options: MarkdownRenderer.PageOptions) async throws -> RenderedPage {
        let html = try MarkdownRenderer.pageHTML(markdown: markdown, base: base, options: options)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("SyTools-Markdown-\(UUID().uuidString).html")
        try html.write(to: file, atomically: true, encoding: .utf8)
        let page = RenderedPage()
        page.temporaryFile = file
        page.staysOnPage = true
        do {
            try await page.load(file: file)
        } catch {
            page.close()
            throw error
        }
        return page
    }

    /// 载入本地网页。网络图片太久没加载完（离线）：30 秒后停下，照样排版。
    func load(file: URL, timeout: TimeInterval = 30) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            loading = continuation
            webView.loadFileURL(file, allowingReadAccessTo: URL(fileURLWithPath: "/"))
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, self.loading != nil else { return }
                self.webView.stopLoading()
                self.finishLoading(nil)
            }
        }
    }

    func meta() async throws -> MarkdownRenderer.Meta {
        guard let json = try await webView.evaluateJavaScript("JSON.stringify(window.__syMeta || null)") as? String,
              let data = json.data(using: .utf8),
              let meta = try? JSONDecoder().decode(MarkdownRenderer.Meta.self, from: data)
        else { throw ConvertError.failed("排版脚本没有运行") }
        if !meta.error.isEmpty { throw ConvertError.failed("Markdown 排版出错：\(meta.error)") }
        return meta
    }

    /// 按 A4 打印成 PDF。页边距由样式里的 @page 决定；网页文件没写 @page 时用这里的 2 厘米。
    func printPDF(to url: URL) async throws {
        let info = NSPrintInfo(dictionary: [.jobSavingURL: url])
        info.jobDisposition = .save
        info.paperSize = NSSize(width: 595.28, height: 841.89)
        info.topMargin = 56.69
        info.bottomMargin = 62.36
        info.leftMargin = 56.69
        info.rightMargin = 56.69
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        let operation = webView.printOperation(with: info)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        operation.view?.frame = webView.bounds
        let success = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            printing = continuation
            operation.runModal(for: window, delegate: self, didRun: #selector(printOperationDidRun(_:success:contextInfo:)), contextInfo: nil)
        }
        guard success, FileManager.default.fileExists(atPath: url.path) else { throw ConvertError.failed("生成 PDF 失败") }
    }

    @objc private func printOperationDidRun(_ operation: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
        printing?.resume(returning: success)
        printing = nil
    }

    func close() {
        webView.stopLoading()
        webView.navigationDelegate = nil
        window.close()
        if let temporaryFile { try? FileManager.default.removeItem(at: temporaryFile) }
        temporaryFile = nil
    }

    private func finishLoading(_ error: Error?) {
        guard let continuation = loading else { return }
        loading = nil
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let isMainFrame = action.targetFrame?.isMainFrame != false
        let isOwnPage = action.request.url?.standardizedFileURL == temporaryFile?.standardizedFileURL
        decisionHandler(staysOnPage && isMainFrame && !isOwnPage ? .cancel : .allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishLoading(nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishLoading((error as NSError).code == NSURLErrorCancelled ? nil : ConvertError.failed("网页载入失败：\(error.localizedDescription)"))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishLoading(ConvertError.failed("网页载入失败：\(error.localizedDescription)"))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishLoading(ConvertError.failed("排版进程意外退出"))
    }
}

/// 一次只打印一份：几份文档同时转 PDF 时排队（打印操作同时跑会互相干扰）。
@MainActor
final class PrintLock {
    static let shared = PrintLock()
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func run<T>(_ work: () async throws -> T) async throws -> T {
        if busy {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            busy = true
        }
        defer {
            if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
        }
        return try await work()
    }
}

// MARK: - PDF 收尾

/// 打印出的 PDF 加工：去掉标题指向自己的辅助链接，加页码、书签目录、文档属性。
@MainActor
enum PDFFinisher {
    struct HeadingPosition: Equatable {
        var pageIndex: Int
        var point: CGPoint
    }

    /// 标题的位置（按文档顺序）：排版时每个标题都链接到自己，链接框和它的目标挨在一起（目标是标题左上角）。
    static func headingPositions(in url: URL) -> [HeadingPosition] {
        guard let document = PDFDocument(url: url) else { return [] }
        return selfLinks(in: document).positions
    }

    private static func selfLinks(in document: PDFDocument) -> (positions: [HeadingPosition], annotations: [(PDFPage, PDFAnnotation)]) {
        var positions: [HeadingPosition] = []
        var seen = Set<String>()
        var annotations: [(PDFPage, PDFAnnotation)] = []
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            for annotation in page.annotations where annotation.type == "Link" && annotation.url == nil {
                guard let destination = annotation.destination ?? (annotation.action as? PDFActionGoTo)?.destination,
                      let target = destination.page, document.index(for: target) == index else { continue }
                let point = destination.point
                let bounds = annotation.bounds
                guard abs(point.x - bounds.minX) < 8, point.y >= bounds.minY - 2, point.y - bounds.maxY < 28 else { continue }
                annotations.append((page, annotation))
                let key = "\(index)/\(Int(point.x.rounded()))/\(Int(point.y.rounded()))"
                if seen.insert(key).inserted { positions.append(HeadingPosition(pageIndex: index, point: point)) }
            }
        }
        positions.sort { $0.pageIndex != $1.pageIndex ? $0.pageIndex < $1.pageIndex : $0.point.y > $1.point.y }
        return (positions, annotations)
    }

    static func finish(_ printed: URL, to output: URL, headings: [MarkdownRenderer.Meta.Heading], positions: [HeadingPosition],
                       title: String, author: String) throws {
        guard let data = try? Data(contentsOf: printed), let document = PDFDocument(data: data) else {
            throw ConvertError.failed("生成 PDF 失败")
        }
        let delegate = NumberedPages.Delegate()
        document.delegate = delegate
        // 页码：每页底部居中「3 / 12」（不含中文，不用再嵌一份中文字体）。
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) as? NumberedPages.Page else { continue }
            page.number = index + 1
            page.total = document.pageCount
        }
        for (page, annotation) in selfLinks(in: document).annotations { page.removeAnnotation(annotation) }

        // 书签目录：一到四级标题，按级别嵌套。
        if !headings.isEmpty, headings.count == positions.count {
            let root = PDFOutline()
            var stack: [(level: Int, item: PDFOutline)] = []
            for (heading, position) in zip(headings, positions) where heading.level <= 4 {
                guard let page = document.page(at: position.pageIndex) else { continue }
                let item = PDFOutline()
                item.label = heading.text
                item.destination = PDFDestination(page: page, at: CGPoint(x: position.point.x, y: position.point.y + 6))
                while let last = stack.last, last.level >= heading.level { stack.removeLast() }
                let parent = stack.last?.item ?? root
                parent.insertChild(item, at: parent.numberOfChildren)
                stack.append((heading.level, item))
            }
            for index in 0..<root.numberOfChildren { root.child(at: index)?.isOpen = true }
            document.outlineRoot = root
        }

        var attributes: [AnyHashable: Any] = [PDFDocumentAttribute.creatorAttribute: "SyTools"]
        if !title.isEmpty { attributes[PDFDocumentAttribute.titleAttribute] = title }
        if !author.isEmpty { attributes[PDFDocumentAttribute.authorAttribute] = author }
        document.documentAttributes = attributes
        guard document.write(to: output) else { throw ConvertError.failed("写 PDF 失败") }
        withExtendedLifetime(delegate) {}
    }
}

/// 带页码的页面：PDFKit 写文件时用这里的 draw，页码就画进了页面内容。
enum NumberedPages {
    final class Delegate: NSObject, PDFDocumentDelegate {
        func classForPage() -> AnyClass { Page.self }
    }

    final class Page: PDFPage {
        var number = 0
        var total = 0

        override func draw(with box: PDFDisplayBox, to context: CGContext) {
            super.draw(with: box, to: context)
            guard number > 0 else { return }
            let text = "\(number) / \(total)" as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .regular),
                .foregroundColor: NSColor(white: 0.45, alpha: 1),
            ]
            let bounds = self.bounds(for: box)
            let size = text.size(withAttributes: attributes)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            text.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.minY + 30), withAttributes: attributes)
            NSGraphicsContext.restoreGraphicsState()
        }
    }
}
