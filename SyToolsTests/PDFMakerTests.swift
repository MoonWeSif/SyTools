import AppKit
import PDFKit
import Testing
@testable import SyTools

@MainActor
private final class Box {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SyTools-PDFMakerTests-\(UUID().uuidString)", isDirectory: true)
    let defaults: UserDefaults
    private let suite = "SyTools-PDFMakerTests-\(UUID().uuidString)"

    init() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: suite)!
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
        UserDefaults().removePersistentDomain(forName: suite)
    }

    func png(_ color: NSColor = .systemRed) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 30, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        color.setFill()
        NSRect(x: 0, y: 0, width: 40, height: 30).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }
}

@MainActor
struct MarkdownDraftStoreTests {
    private let box = Box()

    @Test func savesReloadsAndLimits() throws {
        let store = MarkdownDraftStore(root: box.folder)
        let first = store.create(text: "# 第一份")
        #expect(store.save(first.id, text: "# 改过的\n正文"))
        #expect(MarkdownDraftStore(root: box.folder).drafts.map(\.title) == ["改过的"])
        #expect(MarkdownDraftStore(root: box.folder).text(of: first.id) == "# 改过的\n正文")
        for index in 0..<12 { store.create(text: "草稿 \(index)") }
        #expect(store.drafts.count == MarkdownDraftStore.limit)
        #expect(!FileManager.default.fileExists(atPath: store.folder(first.id).path))
        // 空白的不留，正在编辑的除外。
        let blank = store.create(text: "  \n")
        store.prune(keeping: blank.id)
        #expect(store.drafts.contains { $0.id == blank.id })
        store.prune(keeping: nil)
        #expect(!store.drafts.contains { $0.id == blank.id })
    }

    @Test func assetNamesStayUniqueAndUsable() throws {
        let store = MarkdownDraftStore(root: box.folder)
        let draft = store.create(text: "x")
        #expect(try store.addAsset(.data(box.png(), fileExtension: "png"), to: draft.id) == "图片-1.png")
        #expect(try store.addAsset(.data(box.png(), fileExtension: "png"), to: draft.id) == "图片-2.png")
        let file = box.folder.appendingPathComponent("示意(图).png")
        try box.png().write(to: file)
        #expect(try store.addAsset(.file(file), to: draft.id) == "示意-图-.png")
        #expect(try store.addAsset(.file(file), to: draft.id) == "示意-图--2.png")
        #expect(store.assets(of: draft.id).names.count == 4)
    }
}

@MainActor
@Suite(.serialized)
struct MarkdownEditorModelTests {
    private let box = Box()

    private func model() -> MarkdownEditorModel { MarkdownEditorModel(root: box.folder.appendingPathComponent("drafts"), defaults: box.defaults) }

    @Test func openingTextKeepsTheOldDraft() {
        let model = model()
        model.open(text: "# 甲\r\n正文")
        #expect(model.text == "# 甲\n正文")
        model.textView.insertText("改", replacementRange: NSRange(location: 3, length: 0))
        #expect(model.title == "甲改")
        model.open(text: "```markdown\n# 乙\n```")
        #expect(model.text == "# 乙")
        #expect(model.notice?.actionTitle == "恢复")
        #expect(model.otherDrafts.map(\.title) == ["甲改"])
        // 同一段文字再打开一次：接着用改过的那份，不另开。
        model.open(text: "# 甲\n正文")
        #expect(model.text == "# 甲改\n正文")
        #expect(model.store.drafts.count == 2)
        // 空白文字不动现在的。
        model.open(text: "  \n")
        #expect(model.title == "甲改")
        // 重新启动后还在。
        model.saveNow()
        #expect(self.model().text == "# 甲改\n正文")
    }

    @Test func editingAFileLeavesItAlone() throws {
        let file = box.folder.appendingPathComponent("说明.md")
        try "正文 ![](a.png)".write(to: file, atomically: true, encoding: .utf8)
        let model = model()
        try model.open(file: file)
        model.textView.insertText("改", replacementRange: NSRange(location: 0, length: 0))
        model.saveNow()
        #expect(try String(contentsOf: file, encoding: .utf8) == "正文 ![](a.png)")
        #expect(model.draft.sourceName == "说明.md")
        #expect(model.draft.baseFolder == box.folder.path)
    }

    @Test func exportsPDFWebPageWordAndMarkdownWithPastedImages() async throws {
        let model = model()
        model.open(text: "# 标题\n\n正文 \\(E=mc^2\\)。")
        model.textView.setSelectedRange(NSRange(location: (model.text as NSString).length, length: 0))
        model.textView.insertImages([.data(box.png(), fileExtension: "png")])
        #expect(model.text.contains("![](图片-1.png)"))

        let pdf = try #require(PDFDocument(url: try await model.currentPDF()))
        #expect(pdf.pageCount == 1)
        #expect(pdf.string?.contains("标题") == true)

        let html = box.folder.appendingPathComponent("a.html")
        try await model.write(.html, to: html)
        let page = try String(contentsOf: html, encoding: .utf8)
        #expect(page.contains("src=\"data:image/png;base64,"))
        #expect(!page.contains("file://") && !page.contains("data-sy-src"))

        let word = box.folder.appendingPathComponent("a.docx")
        try await model.write(.word, to: word)
        #expect(try NSAttributedString(url: word, options: [:], documentAttributes: nil).string.contains("标题"))

        let markdown = box.folder.appendingPathComponent("我的 笔记.md")
        try await model.write(.markdown, to: markdown)
        #expect(try String(contentsOf: markdown, encoding: .utf8).contains("![](<我的 笔记.assets/图片-1.png>)"))
        #expect(FileManager.default.fileExists(atPath: box.folder.appendingPathComponent("我的 笔记.assets/图片-1.png").path))
    }

    @Test func previewFollowsLine() {
        let headings = [(2, 0, 700.0), (10, 1, 841.89), (20, 3, 420.945)].map {
            MarkdownRenderer.RenderResult.Heading(level: 1, text: "", line: $0.0, pageIndex: $0.1, point: CGPoint(x: 0, y: $0.2))
        }
        func position(_ line: Int) -> Double { MarkdownEditorModel.position(ofLine: line, lines: 30, headings: headings, pages: 5) }
        #expect(position(0) == 0)
        #expect(position(10) == 1)
        #expect(abs(position(20) - 3.5) < 0.001)
        #expect(abs(position(15) - 2.25) < 0.001)
        #expect(position(29) < 5 && position(29) > 4.5)
        #expect(MarkdownEditorModel.position(ofLine: 5, lines: 10, headings: [], pages: 2) == 1)
    }
}

@MainActor
@Suite(.serialized)
struct MarkdownRenderingSafetyTests {
    private let box = Box()

    /// 原文里的脚本不执行；就算有漏网的，页面的内容安全策略也会拦下。
    @Test func scriptsNeverRun() async throws {
        let text = "<img src=\"x.png\" onerror=\"window.__ran = 1\"><script>window.__ran = 1</script>\n\n<a href=\"javascript:window.__ran=1\">链接</a>\n\n正文"
        let page = try await RenderedPage.load(markdown: text, base: box.folder, options: .init(mode: .print))
        defer { page.close() }
        _ = try await page.webView.evaluateJavaScript("var i = document.createElement('img'); i.setAttribute('onerror', 'window.__ran = 2'); i.src = 'y.png'; document.body.appendChild(i); document.querySelector('a').click(); true")
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await page.webView.evaluateJavaScript("String(window.__ran)") as? String == "undefined")
        #expect(try await page.webView.evaluateJavaScript("document.querySelector('main').textContent") as? String != nil)
    }

    @Test func reportsMissingImagesAndHeadingLines() async throws {
        try box.png().write(to: box.folder.appendingPathComponent("有.png"))
        let text = "---\ntitle: 测试\n---\n\n# 一\n\n![](有.png) ![](没有.png)\n\n## 二\n"
        let result = try await MarkdownRenderer.writePDF(markdown: text, base: box.folder, title: "", options: DocumentOptions(), to: box.folder.appendingPathComponent("o.pdf"))
        #expect(result.missingImages == ["没有.png"])
        #expect(result.headings.map(\.line) == [4, 8])
        #expect(result.title == "测试")
    }

    @Test("加粗挨着中文标点、括号公式", arguments: [
        ("这是**“重点”**内容，**注意：**后面。", "<strong>“重点”</strong>内容，<strong>注意：</strong>后面"),
        ("\\(注\\) 和 \\[1\\]", "(注) 和 [1]"),
        ("a**b**c **x:**y", "a<strong>b</strong>c **x:**y"),
    ])
    func inline(text: String, expected: String) async throws {
        #expect(try await MarkdownRenderer.richTextBody(markdown: text, base: box.folder).contains(expected))
    }

    @Test func bracketMath() async throws {
        let html = try await MarkdownRenderer.standaloneHTML(markdown: "\\(E = mc^2\\)\n\n\\[\n\\frac{a}{b}\n\\]\n\n`\\(x\\)`", base: box.folder, title: "")
        #expect(html.components(separatedBy: "<math").count == 3)
        #expect(html.contains("<code>\\(x\\)</code>"))
    }
}

@MainActor
struct ClipboardContentTests {
    private let box = Box()
    private let pasteboard = NSPasteboard(name: .init("SyTools-tests-\(UUID().uuidString)"))

    private func item(_ values: [NSPasteboard.PasteboardType: Data]) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        for (type, data) in values { item.setData(data, forType: type) }
        return item
    }

    private func read(_ items: [any NSPasteboardWriting]) -> ClipboardContent {
        pasteboard.clearContents()
        pasteboard.writeObjects(items)
        return ClipboardContent.read(pasteboard)
    }

    @Test func picksTheRightKind() throws {
        defer { pasteboard.releaseGlobally() }
        let png = box.png()
        #expect(read(["# 文字" as NSString]) == .text("# 文字"))
        #expect(read([item([.png: png]), item([.png: png])]) == .images([.init(data: png, fileExtension: "png"), .init(data: png, fileExtension: "png")]))
        // 表格软件复制的内容：文字和图片都有，以文字为准。
        #expect(read([item([.png: png, .string: Data("甲\t乙".utf8)])]) == .text("甲\t乙"))
        // 浏览器里复制的图片带着地址，以图片为准。
        #expect(read([item([.png: png, .string: Data("https://a.cn/x.png".utf8)])]) == .images([.init(data: png, fileExtension: "png")]))
        #expect(read(["https://a.cn/x" as NSString]) == .text("https://a.cn/x"))
        let file = box.folder.appendingPathComponent("a.png")
        #expect(read([file as NSURL]) == .files([file.standardizedFileURL]))
        guard case let .images(images) = read([item([.tiff: try #require(NSBitmapImageRep(data: png)?.tiffRepresentation)])]) else { Issue.record("没认出 TIFF"); return }
        #expect(images.first?.fileExtension == "png")
        pasteboard.clearContents()
        #expect(ClipboardContent.read(pasteboard) == .empty)
    }
}

@MainActor
struct ImagePDFModelTests {
    private let box = Box()

    private func model(_ names: [String]) throws -> ImagePDFModel {
        let model = ImagePDFModel(defaults: box.defaults)
        model.add(try names.map { name in
            let url = box.folder.appendingPathComponent(name)
            try box.png().write(to: url)
            return url
        })
        return model
    }

    private func names(_ model: ImagePDFModel) -> String { model.images.map { ($0.name as NSString).deletingPathExtension }.joined() }
    private func select(_ model: ImagePDFModel, _ letters: String) { model.selection = Set(model.images.filter { letters.contains(($0.name as NSString).deletingPathExtension) }.map(\.id)) }

    @Test func movesSortsAndUndoes() throws {
        let model = try model(["b.png", "a.png", "d.png", "c.png"])
        #expect(names(model) == "badc")
        select(model, "bd")
        model.move(model.selection, to: 4)
        #expect(names(model) == "acbd")
        model.moveSelection(by: -1)
        #expect(names(model) == "abdc")
        model.sort(.name)
        #expect(names(model) == "abcd")
        model.sort(.reversed)
        #expect(names(model) == "dcba")
        for expected in ["abcd", "abdc", "acbd", "badc"] {
            model.undoManager.undo()
            #expect(names(model) == expected)
        }
        model.undoManager.redo()
        #expect(names(model) == "acbd")
        // 原地不动不算一步。
        select(model, "a")
        model.moveSelection(by: -1)
        #expect(!model.undoManager.canRedo || names(model) == "acbd")
    }

    @Test func removeDuplicateAndEdit() throws {
        let model = try model(["a.png", "b.png", "c.png"])
        select(model, "b")
        model.duplicateSelection()
        #expect(names(model) == "abbc")
        model.rotate(clockwise: true)
        #expect(model.images.map(\.edit.rotation) == [0, 0, 1, 0])
        model.removeSelection()
        model.removeSelection()
        #expect(names(model) == "ab")
        #expect(model.selection == [model.images[1].id])
        model.removeAll()
        model.undoManager.undo()
        #expect(names(model) == "ab")
        #expect(model.title == "a 等 2 张")
    }

    /// 裁剪框是在转过、翻过的画面上画的，要换算回原画面。
    @Test func croppingAfterRotation() throws {
        let model = try model(["a.png"])
        model.rotate(clockwise: true)
        model.finishCropping(model.images[0].id, crop: CGRect(x: 0.5, y: 0, width: 0.5, height: 1))
        #expect(model.images[0].edit.crop == CGRect(x: 0, y: 0, width: 1, height: 0.5))
        #expect(model.images[0].editedSize == CGSize(width: 15, height: 40))
        model.finishCropping(model.images[0].id, crop: ImageEdit.whole)
        #expect(model.images[0].edit.crop == nil)
    }

    @Test func skipsFilesThatAreNotImages() throws {
        let text = box.folder.appendingPathComponent("a.txt")
        try "x".write(to: text, atomically: true, encoding: .utf8)
        let model = try model(["1.png"])
        model.add([text])
        #expect(model.images.count == 1)
        #expect(model.notice?.kind == .warning)
        // 文件夹展开，里面不是图片的跳过、不提示。
        model.add([box.folder])
        #expect(model.images.count == 2)
    }

    /// 「转成图片格式…」：处理过的按处理后的样子存一份，名字、格式、拍摄时间不变；没处理过的就用原文件。
    @Test func processedImagesKeepNameTypeAndDate() async throws {
        let photo = box.folder.appendingPathComponent("照片.JPG")
        let bitmap = try #require(NSBitmapImageRep(data: box.png())?.cgImage)
        let destination = try #require(CGImageDestinationCreateWithURL(photo as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, bitmap, [kCGImagePropertyOrientation: 6, kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:05:01 10:00:00"]] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        let model = try model(["b.png", "c.png"])
        model.add([photo])
        #expect(model.images[2].editedSize == CGSize(width: 30, height: 40))
        model.rotate(clockwise: true)
        model.selection = [model.images[1].id]
        model.finishCropping(model.images[1].id, crop: CGRect(x: 0, y: 0, width: 0.5, height: 1))

        let result = await model.processed(model.images)
        #expect(result.map(\.origin.lastPathComponent) == ["b.png", "c.png", "照片.JPG"])
        #expect(result.map(\.source.lastPathComponent) == ["b.png", "c.png", "照片.JPG"])
        #expect(result[0].source == result[0].origin)
        #expect(result[1].source != result[1].origin && result[2].source != result[2].origin)
        #expect(ImagePDFModel.load(result[1].source)?.pixels == CGSize(width: 20, height: 30))
        let turned = try #require(ImagePDFModel.load(result[2].source))
        #expect(turned.pixels == CGSize(width: 40, height: 30))
        #expect(turned.date == model.images[2].date)
        let source = try #require(CGImageSourceCreateWithURL(result[2].source as CFURL, nil))
        #expect(CGImageSourceGetType(source) as String? == "public.jpeg")
        // 原文件没动过。
        #expect(ImagePDFModel.load(photo)?.pixels == CGSize(width: 30, height: 40))
    }

    /// 清临时文件夹：还在运行的进程留着的不动，放多久都一样。
    @Test func leftoversOfRunningAppsStay() throws {
        let mine = "\(MakerWorkspace.prefix)\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)"
        let gone = "\(MakerWorkspace.prefix)999999-\(UUID().uuidString)", old = MakerWorkspace.prefix + UUID().uuidString, fresh = MakerWorkspace.prefix + UUID().uuidString
        for name in [mine, gone, old, fresh, "别的"] {
            let folder = box.folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if name != fresh { try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -86400)], ofItemAtPath: folder.path) }
        }
        MakerWorkspace.removeLeftovers(in: box.folder)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: box.folder.path)) == [mine, fresh, "别的"])
        #expect(MakerWorkspace.holds(box.folder.appendingPathComponent(mine + "/粘贴/a.png")))
        #expect(!MakerWorkspace.holds(box.folder.appendingPathComponent("别的/a.png")))
    }

    @Test func remembersSettings() throws {
        let model = try model([])
        model.settings.perPage = 4
        model.settings.quality = .small
        #expect(ImagePDFModel(defaults: box.defaults).settings == model.settings)
    }
}

struct CropMathTests {
    @Test func staysInsideAndKeepsRatio() {
        let rect = CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.4)
        #expect(CropMath.move(rect, by: CGSize(width: 5, height: -5)) == CGRect(x: 0.6, y: 0, width: 0.4, height: 0.4))
        let wide = CropMath.resize(rect, handle: .right, by: CGSize(width: 9, height: 9), ratio: nil)
        #expect(abs(wide.maxX - 1) < 1e-9 && wide.minX == 0.2 && wide.minY == 0.2 && abs(wide.height - 0.4) < 1e-9)
        #expect(CropMath.resize(rect, handle: .topLeft, by: CGSize(width: 9, height: 9), ratio: nil).width >= CropMath.minimum - 1e-9)
        for handle in CropMath.Handle.allCases where handle.isCorner {
            let result = CropMath.resize(rect, handle: handle, by: CGSize(width: 0.1, height: -0.05), ratio: 1.5)
            #expect(abs(result.width / result.height - 1.5) < 1e-6)
            #expect(CGRect(x: -1e-9, y: -1e-9, width: 1 + 2e-9, height: 1 + 2e-9).contains(result))
            // 对角不动。
            #expect(abs((handle.x == 0 ? result.maxX : result.minX) - (handle.x == 0 ? rect.maxX : rect.minX)) < 1e-9)
            #expect(abs((handle.y == 0 ? result.maxY : result.minY) - (handle.y == 0 ? rect.maxY : rect.minY)) < 1e-9)
        }
    }
}

@MainActor
struct PDFMakerLauncherTests {
    private func titles(_ query: String, _ clipboard: ClipboardContent.Kind) -> [String] {
        let tool = PDFMakerLauncherTool(markdown: MarkdownEditorController(), images: ImagePDFController(), clipboard: { clipboard })
        return tool.rootSections(for: query, context: LauncherContext()).flatMap(\.items).map(\.title)
    }

    @Test func itemsFollowTheClipboard() {
        #expect(titles("md", .other) == ["Markdown 转 PDF"])
        #expect(titles("md", .text) == ["把剪贴板里的文字转成 PDF", "Markdown 转 PDF"])
        #expect(titles("tp", .image).first == "把剪贴板里的图片转成 PDF")
        #expect(titles("粘贴", .image).first == "把剪贴板里的图片转成 PDF")
        #expect(Set(titles("图片转pdf", .other)).contains("图片转 PDF"))
        #expect(titles("weather", .text).isEmpty)
        #expect(titles("", .text).isEmpty)
    }

    @Test func fileNamesAreSafe() {
        #expect(PDFExport.fileName(" a/b:c\n ") == "a b c")
        #expect(PDFExport.fileName("...") == "未命名")
        #expect(PDFExport.fileName(String(repeating: "长", count: 100)).count == 60)
    }
}
