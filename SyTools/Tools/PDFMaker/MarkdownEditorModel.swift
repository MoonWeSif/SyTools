import AppKit
import Observation
import UniformTypeIdentifiers

/// Markdown 编辑窗口的状态：正在改的草稿、预览、导出（docs/converter-design.md 13）。
@Observable
final class MarkdownEditorModel {
    enum ViewMode: String, CaseIterable {
        case editor, both, preview
    }

    enum SaveState { case saved, saving, failed }

    let store: MarkdownDraftStore
    private(set) var draft: MarkdownDraft
    /// 编辑区里的文字（以编辑区为准，每次改动同步过来）。
    private(set) var text = ""
    private(set) var characterCount = 0
    private(set) var format = MarkdownFormatting.State()
    private(set) var saveState = SaveState.saved
    private(set) var preview: PreviewDocument?
    private(set) var isRendering = false
    private(set) var renderError: String?
    private(set) var missingImages: [String] = []
    private(set) var target: PreviewTarget?
    var notice: MakerNotice? {
        didSet { if let notice { expire(notice) } }
    }

    var options: DocumentOptions {
        didSet {
            guard options != oldValue else { return }
            if let data = try? JSONEncoder().encode(options) { defaults.set(data, forKey: Self.optionsKey) }
            scheduleRender(after: .zero)
        }
    }
    var followsCaret: Bool {
        didSet {
            defaults.set(followsCaret, forKey: Self.followsKey)
            if followsCaret { follow(force: true) }
        }
    }
    var viewMode: ViewMode {
        didSet {
            defaults.set(viewMode.rawValue, forKey: Self.viewModeKey)
            if viewMode != .editor { scheduleRender(after: .zero) }
        }
    }

    static let optionsKey = "markdownEditor.options"
    static let followsKey = "markdownEditor.followsCaret"
    static let viewModeKey = "markdownEditor.viewMode"

    @ObservationIgnored let scrollView: NSScrollView
    @ObservationIgnored let textView: MarkdownTextView
    @ObservationIgnored private let workspace = MakerWorkspace()
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var headings: [MarkdownRenderer.RenderResult.Heading] = []
    @ObservationIgnored private var renderTimer: Task<Void, Never>?
    @ObservationIgnored private var saveTimer: Task<Void, Never>?
    @ObservationIgnored private var renderNumber = 0
    /// 预览对应的内容；和现在的不一样就要重排。
    @ObservationIgnored private var renderedKey: RenderKey?
    @ObservationIgnored private var lastLine = 0
    @ObservationIgnored private var isLoading = false
    /// 窗口开着才排版。
    @ObservationIgnored var isActive = false

    private struct RenderKey: Equatable {
        var text: String
        var options: DocumentOptions
        var base: URL
        var assets: [String]
    }

    init(root: URL, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        store = MarkdownDraftStore(root: root)
        (scrollView, textView) = MarkdownTextView.make()
        options = defaults.data(forKey: Self.optionsKey).flatMap { try? JSONDecoder().decode(DocumentOptions.self, from: $0) } ?? DocumentOptions()
        followsCaret = defaults.object(forKey: Self.followsKey) as? Bool ?? true
        viewMode = defaults.string(forKey: Self.viewModeKey).flatMap(ViewMode.init) ?? .both
        draft = store.drafts.first ?? store.create(text: "")
        textView.actions = MarkdownTextActions(
            textChanged: { [weak self] in self?.textChanged() },
            selectionChanged: { [weak self] in self?.selectionChanged() },
            addImages: { [weak self] in self?.addImages($0) ?? [] },
            pasted: { [weak self] in self?.pasted(removedOuterFence: $0) }
        )
        load(draft)
    }

    var isEmpty: Bool { text.allSatisfy(\.isWhitespace) }
    var title: String {
        let title = MarkdownFormatting.title(of: text)
        return title.isEmpty ? (draft.sourceName.map { ($0 as NSString).deletingPathExtension } ?? "未命名") : title
    }
    /// 其他草稿（「最近的草稿」菜单）。
    var otherDrafts: [MarkdownDraft] { store.drafts.filter { $0.id != draft.id && !$0.title.isEmpty } }

    private var base: URL { draft.baseFolder.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? store.assetsFolder(draft.id) }

    // MARK: - 草稿

    /// 放进一段新文字。现在这份有内容就留在「最近的草稿」里；同一段文字已经在改了就接着改。
    func open(text raw: String, base: URL? = nil, sourceName: String? = nil) {
        let normalized = MarkdownTextView.normalized(raw)
        guard !normalized.allSatisfy(\.isWhitespace) else { return }
        saveNow()
        if let existing = store.drafts.first(where: { $0.original == normalized && $0.baseFolder == base?.path }) {
            if existing.id != draft.id { open(existing) }
            return
        }
        let unwrapped = MarkdownFormatting.unwrapOuterFence(normalized)
        var created = store.create(text: normalized, baseFolder: base, sourceName: sourceName)
        if let unwrapped {
            store.save(created.id, text: unwrapped)
            created = store.drafts.first { $0.id == created.id } ?? created
        }
        load(created)
        if unwrapped != nil { showFenceNotice(restoring: normalized) }
    }

    func open(file url: URL) throws {
        open(text: try DocumentConverter.readText(url), base: url.deletingLastPathComponent(), sourceName: url.lastPathComponent)
    }

    func open(_ other: MarkdownDraft) {
        saveNow()
        store.touch(other.id)
        load(store.drafts.first { $0.id == other.id } ?? other)
    }

    /// 新的空白草稿。
    func newDraft() {
        guard !isEmpty else { return }
        saveNow()
        load(store.create(text: ""))
    }

    func delete(_ other: MarkdownDraft) { store.delete(other.id) }
    func deleteOtherDrafts() { store.deleteAll(except: draft.id) }

    private func load(_ new: MarkdownDraft) {
        draft = new
        notice = nil
        headings = []
        lastLine = 0
        isLoading = true
        textView.load(store.text(of: new.id))
        isLoading = false
        saveState = .saved
        scheduleRender(after: .zero)
    }

    private func textChanged() {
        text = textView.string
        characterCount = text.reduce(0) { $0 + ($1.isWhitespace ? 0 : 1) }
        guard !isLoading else { return }
        saveState = .saving
        saveTimer?.cancel()
        saveTimer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            if !Task.isCancelled { self?.saveNow() }
        }
        scheduleRender(after: .milliseconds(500))
    }

    /// 马上存盘（换草稿、关窗、退出之前）。
    func saveNow() {
        saveTimer?.cancel()
        saveTimer = nil
        guard saveState != .saved else { return }
        saveState = store.save(draft.id, text: text) ? .saved : .failed
        if let current = store.drafts.first(where: { $0.id == draft.id }) { draft = current }
    }

    // MARK: - 图片

    private func addImages(_ sources: [MarkdownTextView.ImageSource]) -> [String] {
        sources.compactMap { source in
            do {
                return try store.addAsset(source, to: draft.id)
            } catch {
                notice = MakerNotice(kind: .warning, text: "有图片没加进来：\(error.localizedDescription)")
                return nil
            }
        }
    }

    func chooseImages(window: NSWindow?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.prompt = "插入"
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK else { return }
            self?.textView.insertImages(panel.urls.map { .file($0) })
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: handler) } else { handler(panel.runModal()) }
    }

    /// 相对路径的图片找不到：指定它们所在的文件夹。
    func chooseImageFolder(window: NSWindow?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.message = "选择原文里相对路径的图片所在的文件夹"
        panel.prompt = "用这个文件夹"
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let self, let url = panel.url else { return }
            self.setImageFolder(url)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: handler) } else { handler(panel.runModal()) }
    }

    func setImageFolder(_ url: URL) {
        store.setBaseFolder(url, for: draft.id)
        draft.baseFolder = url.path
        scheduleRender(after: .zero)
    }

    private func pasted(removedOuterFence: Bool) {
        if removedOuterFence {
            notice = MakerNotice(text: "已去掉外层的代码框", actionTitle: "撤销") { [weak self] in
                self?.textView.undoManager?.undo()
                self?.notice = nil
            }
        }
    }

    private func showFenceNotice(restoring original: String) {
        notice = MakerNotice(text: "已去掉外层的代码框", actionTitle: "恢复") { [weak self] in
            guard let self else { return }
            self.textView.apply(.between(self.text, original, selection: NSRange(location: 0, length: 0)))
            self.notice = nil
        }
    }

    // MARK: - 预览

    private func selectionChanged() {
        let selection = textView.selectedRange()
        guard NSMaxRange(selection) <= (text as NSString).length else { return }
        format = MarkdownFormatting.state(in: text, selection: selection)
        follow(force: false)
    }

    func scheduleRender(after delay: Duration) {
        guard isActive, viewMode != .editor else { return }
        renderTimer?.cancel()
        renderTimer = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            await self?.render()
        }
    }

    private var currentKey: RenderKey {
        RenderKey(text: text, options: options, base: base, assets: store.assets(of: draft.id).names)
    }

    /// 排最新的一份。正在排时又改了，排完接着排最新的，中间的跳过。
    private func render() async {
        guard !isRendering else { return }
        isRendering = true
        defer { isRendering = false }
        while isActive {
            let key = currentKey
            guard key != renderedKey else { return }
            guard !isEmpty else {
                renderedKey = key
                preview = nil
                renderError = nil
                missingImages = []
                return
            }
            renderNumber += 1
            let output = workspace.file("预览-\(renderNumber).pdf")
            do {
                let result = try await writePDF(key, to: output)
                let previous = preview?.url
                preview = PreviewDocument(url: output)
                headings = result.headings
                missingImages = result.missingImages
                renderError = nil
                if let previous { try? FileManager.default.removeItem(at: previous) }
            } catch {
                renderError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            renderedKey = key
            if key == currentKey { follow(force: true) }
        }
    }

    private func writePDF(_ key: RenderKey, to output: URL) async throws -> MarkdownRenderer.RenderResult {
        try await MarkdownRenderer.writePDF(markdown: key.text, base: key.base, title: title, options: key.options,
                                            assets: store.assets(of: draft.id), to: output)
    }

    /// 预览滚到光标所在的地方：按前后两个标题的位置估算，已经在视野里就不动。
    private func follow(force: Bool) {
        guard followsCaret, let preview else { return }
        let line = MarkdownFormatting.Lines(text).position(textView.selectedRange().location).line
        guard force || line != lastLine else { return }
        lastLine = line
        let lines = text.components(separatedBy: "\n").count
        let position = Self.position(ofLine: line, lines: lines, headings: headings, pages: preview.pageCount)
        target = PreviewTarget(serial: (target?.serial ?? 0) + 1, page: Int(position), offset: position - position.rounded(.down))
    }

    /// 第几行大约在第几页的哪里（1.5 就是第二页中间）。标题的位置是准的，标题之间按行数平均分。
    nonisolated static func position(ofLine line: Int, lines: Int, headings: [MarkdownRenderer.RenderResult.Heading], pages: Int,
                                     pageHeight: Double = 841.89) -> Double {
        var anchors: [(line: Double, position: Double)] = [(0, 0)]
        for heading in headings where heading.line >= 0 {
            let position = Double(heading.pageIndex) + min(0.999, max(0, (pageHeight - Double(heading.point.y)) / pageHeight))
            anchors.append((Double(heading.line), position))
        }
        anchors.append((Double(max(lines, line + 1)), Double(pages)))
        let next = anchors.firstIndex { $0.line > Double(line) } ?? anchors.count - 1
        let from = anchors[max(0, next - 1)], to = anchors[next]
        let ratio = to.line > from.line ? (Double(line) - from.line) / (to.line - from.line) : 0
        return min(from.position + (to.position - from.position) * ratio, Double(pages) - 0.001)
    }

    /// 普通提示过一会儿自己消失，出错的留着。
    private func expire(_ notice: MakerNotice) {
        guard notice.kind != .warning else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            if self?.notice == notice { self?.notice = nil }
        }
    }

    // MARK: - 导出

    enum ExportFormat: CaseIterable {
        case word, html, markdown

        var title: String {
            switch self {
            case .word: "Word…"
            case .html: "网页…"
            case .markdown: "Markdown 文件…"
            }
        }
    }

    /// 和预览同一份内容的 PDF：预览已经是最新的就直接用。
    func currentPDF() async throws -> URL {
        let key = currentKey
        if key == renderedKey, renderError == nil, let preview { return preview.url }
        let output = workspace.file("导出.pdf")
        try? FileManager.default.removeItem(at: output)
        _ = try await writePDF(key, to: output)
        return output
    }

    func exportPDF(window: NSWindow?) {
        guard !isEmpty else { return }
        Task {
            guard let destination = await PDFExport.chooseDestination(name: title, type: .pdf, window: window) else { return }
            await finish(destination) { try PDFExport.place(try await self.currentPDF(), at: destination) }
        }
    }

    func export(_ format: ExportFormat, window: NSWindow?) {
        guard !isEmpty else { return }
        let type: UTType = switch format {
        case .word: UTType("org.openxmlformats.wordprocessingml.document")!
        case .html: .html
        case .markdown: UTType("net.daringfireball.markdown")!
        }
        Task {
            guard let destination = await PDFExport.chooseDestination(name: title, type: type, window: window) else { return }
            var note: String?
            await finish(destination) { note = try await self.write(format, to: destination) }
            if let note, notice?.kind == .success {
                notice = MakerNotice(kind: .warning, text: "已导出「\(destination.lastPathComponent)」，\(note)", actionTitle: "在访达中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([destination])
                }
            }
        }
    }

    /// 返回要提醒的话（有图片没带上）。
    @discardableResult
    func write(_ format: ExportFormat, to destination: URL) async throws -> String? {
        let assets = store.assets(of: draft.id)
        switch format {
        case .word:
            // 先写到临时文件再换过去：失败时不动原来的同名文件。
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("SyTools-Word-\(UUID().uuidString).docx")
            defer { try? FileManager.default.removeItem(at: file) }
            let note = try await DocumentConverter.writeWord(markdown: text, base: base, title: title, assets: assets, to: file)
            try Data(contentsOf: file).write(to: destination, options: .atomic)
            return note
        case .html:
            try await MarkdownRenderer.standaloneHTML(markdown: text, base: base, title: title, options: options, assets: assets, embedsImages: true)
                .write(to: destination, atomically: true, encoding: .utf8)
        case .markdown:
            // 粘贴进来的图片放在旁边的文件夹里，原文里的引用跟着改。
            var output = text
            let used = assets.names.filter { text.contains($0) }
            if !used.isEmpty {
                let folder = OutputNamer.destination(for: destination.deletingPathExtension().appendingPathExtension("assets"), fileExtension: "assets",
                                                     folder: destination.deletingLastPathComponent(), sourceIsName: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                for name in used {
                    try FileManager.default.copyItem(at: assets.folder.appendingPathComponent(name), to: folder.appendingPathComponent(name))
                    let path = "\(folder.lastPathComponent)/\(name)"
                    output = output.replacingOccurrences(of: "](\(name)", with: path.contains(" ") ? "](<\(path)>" : "](\(path)")
                        .replacingOccurrences(of: "](<\(name)>", with: "](<\(path)>")
                }
            }
            try output.write(to: destination, atomically: true, encoding: .utf8)
        }
        return nil
    }

    private func finish(_ destination: URL, _ work: () async throws -> Void) async {
        do {
            try await work()
            notice = .saved(destination)
        } catch {
            notice = MakerNotice(kind: .warning, text: "导出失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
        }
    }

    func copyPDF() {
        guard !isEmpty else { return }
        Task {
            do {
                PDFExport.copy(try workspace.shareCopy(of: try await currentPDF(), name: title))
                notice = MakerNotice(kind: .success, text: "已拷贝 PDF，可以粘贴到聊天窗口或访达里")
            } catch {
                notice = MakerNotice(kind: .warning, text: "拷贝失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
            }
        }
    }

    /// 从预览拖出去的那一份（预览里正显示的）。
    func shareCopy() -> URL? {
        preview.flatMap { try? workspace.shareCopy(of: $0.url, name: title) }
    }
}
