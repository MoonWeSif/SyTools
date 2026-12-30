import AppKit
import ImageIO
import Observation
import UniformTypeIdentifiers

/// 图片转 PDF 窗口的状态：图片列表、选中、版式、预览、导出（docs/converter-design.md 14）。
@Observable
final class ImagePDFModel {
    private(set) var images: [ImagePage] = []
    var selection: Set<UUID> = []
    private(set) var preview: PreviewDocument?
    private(set) var isRendering = false
    private(set) var renderError: String?
    /// 每张图片在 PDF 的第几页。
    private(set) var pageNumbers: [UUID: ClosedRange<Int>] = [:]
    private(set) var thumbnails: [UUID: NSImage] = [:]
    private(set) var target: PreviewTarget?
    /// 正在裁剪的那张。
    var cropping: ImagePage?
    var notice: MakerNotice? {
        didSet { if let notice { expire(notice) } }
    }
    var showsPreview: Bool {
        didSet {
            defaults.set(showsPreview, forKey: Self.showsPreviewKey)
            if showsPreview { scheduleRender() }
        }
    }
    var settings: ImagePDFSettings {
        didSet {
            guard settings != oldValue else { return }
            if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: Self.settingsKey) }
            scheduleRender()
        }
    }

    static let settingsKey = "imagePDF.settings"
    static let showsPreviewKey = "imagePDF.showsPreview"

    @ObservationIgnored let undoManager = UndoManager()
    @ObservationIgnored private let workspace = MakerWorkspace()
    @ObservationIgnored private let renderer = ImagePDFRenderer()
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var renderTimer: Task<Void, Never>?
    @ObservationIgnored private var renderNumber = 0
    @ObservationIgnored private var renderedKey: RenderKey?
    @ObservationIgnored private var thumbnailEdits: [UUID: ImageEdit] = [:]
    @ObservationIgnored private var pastedCount = 0
    /// 正在准备带去格式转换的图片，别重复点。
    @ObservationIgnored private var isPreparing = false
    /// 窗口开着才生成预览。
    @ObservationIgnored var isActive = false

    private struct RenderKey: Equatable {
        var images: [ImagePage]
        var settings: ImagePDFSettings
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        settings = defaults.data(forKey: Self.settingsKey).flatMap { try? JSONDecoder().decode(ImagePDFSettings.self, from: $0) } ?? ImagePDFSettings()
        showsPreview = defaults.object(forKey: Self.showsPreviewKey) as? Bool ?? true
        undoManager.groupsByEvent = false
    }

    /// 导出的默认文件名：一张图就用它的名字，多张写「第一张 等 5 张」。
    var title: String {
        guard let first = images.first else { return "图片" }
        let name = (first.name as NSString).deletingPathExtension
        return images.count == 1 ? name : "\(name) 等 \(images.count) 张"
    }

    var selectedImages: [ImagePage] { images.filter { selection.contains($0.id) } }

    // MARK: - 加图片

    /// 读一张图片的信息；不是图片返回 nil。
    nonisolated static func load(_ url: URL) -> ImagePage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary), CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0
        else { return nil }
        let isTurned = (5...8).contains(properties[kCGImagePropertyOrientation] as? Int ?? 1)
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let taken = (exif?[kCGImagePropertyExifDateTimeOriginal] as? String).flatMap(formatter.date)
        return ImagePage(file: url, name: url.lastPathComponent, pixels: isTurned ? CGSize(width: height, height: width) : CGSize(width: width, height: height),
                         date: taken ?? (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate))
    }

    /// 加文件（文件夹展开一层），插到第 index 张前面，默认放最后。加进来的自动选中。
    func add(_ urls: [URL], at index: Int? = nil) {
        var files: [URL] = []
        for url in urls {
            if PreviewFileInfo.isDirectory(url) { files += PreviewFileInfo.pages(in: url).filter { InputClassifier.category(of: $0) == .image } } else { files.append(url) }
        }
        let loaded = files.compactMap(Self.load)
        if loaded.count < files.count { notice = MakerNotice(kind: .warning, text: "有 \(files.count - loaded.count) 个文件不是能读的图片，没有加进来") }
        guard !loaded.isEmpty else { return }
        change("添加图片") {
            let position = min(max(0, index ?? images.count), images.count)
            images.insert(contentsOf: loaded, at: position)
            selection = Set(loaded.map(\.id))
        }
    }

    /// 剪贴板里的图片本身（截图、网页里复制的图）：先存成文件。
    func add(_ pasted: [ClipboardContent.Image], at index: Int? = nil) {
        let folder = workspace.file("粘贴")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let urls = pasted.compactMap { image -> URL? in
            pastedCount += 1
            let url = folder.appendingPathComponent("粘贴的图片 \(pastedCount).\(image.fileExtension)")
            return (try? image.data.write(to: url)) == nil ? nil : url
        }
        add(urls, at: index)
    }

    /// 放拖进来的文件的地方（从「照片」、浏览器里拖时由对方写进来）。
    func inbox() -> URL {
        let folder = workspace.file("拖入/\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// ⌘V。选中了图片就插在它后面，否则放最后。
    func paste(from pasteboard: NSPasteboard) {
        let position = images.lastIndex { selection.contains($0.id) }.map { $0 + 1 }
        switch ClipboardContent.read(pasteboard) {
        case let .files(urls): add(urls, at: position)
        case let .images(images): add(images, at: position)
        case .text: notice = MakerNotice(kind: .warning, text: "剪贴板里是文字，不是图片。文字转 PDF 请用「Markdown 编辑」", actionTitle: "打开") { AppServices.shared.markdownEditor.showWithClipboard() }
        case .empty: notice = MakerNotice(kind: .warning, text: "剪贴板里没有图片")
        }
    }

    // MARK: - 排序、删除、处理

    /// 每次改动记一步撤销：整个列表很小，直接记改动前的样子。
    private func change(_ name: String, _ work: () -> Void) {
        let before = (images, selection)
        work()
        guard before.0 != images else { return }
        registerUndo(name, before.0, before.1)
        changed()
    }

    private func registerUndo(_ name: String, _ oldImages: [ImagePage], _ oldSelection: Set<UUID>) {
        // 每次操作明确算一步，不靠系统按事件分组（拖放、异步加图片时不一定有事件）。
        let isNewStep = !undoManager.isUndoing && !undoManager.isRedoing
        if isNewStep { undoManager.beginUndoGrouping() }
        defer { if isNewStep { undoManager.endUndoGrouping() } }
        undoManager.registerUndo(withTarget: self) { model in
            let current = (model.images, model.selection)
            model.images = oldImages
            model.selection = oldSelection
            model.registerUndo(name, current.0, current.1)
            model.changed()
        }
        undoManager.setActionName(name)
    }

    private func changed() {
        refreshThumbnails()
        scheduleRender()
    }

    /// 把这些图片移到第 index 张前面（index 按移动前的列表数）。
    func move(_ ids: Set<UUID>, to index: Int) {
        change("调整顺序") {
            let moving = images.filter { ids.contains($0.id) }
            let position = images[..<min(index, images.count)].filter { !ids.contains($0.id) }.count
            var rest = images.filter { !ids.contains($0.id) }
            rest.insert(contentsOf: moving, at: position)
            images = rest
        }
    }

    /// 选中的往前、往后挪一位；选中的不连续时先聚到一起。
    func moveSelection(by step: Int) {
        let indices = images.indices.filter { selection.contains(images[$0].id) }
        guard let first = indices.first, let last = indices.last else { return }
        move(selection, to: step < 0 ? max(0, first - 1) : min(images.count, last + 2))
    }

    enum SortOrder { case name, date, reversed }

    func sort(_ order: SortOrder) {
        change("排序") {
            switch order {
            case .name: images.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            case .date: images.sort { ($0.date ?? .distantFuture, $0.name) < ($1.date ?? .distantFuture, $1.name) }
            case .reversed: images.reverse()
            }
        }
    }

    func selectAll() { selection = Set(images.map(\.id)) }

    func removeSelection() {
        guard let first = images.firstIndex(where: { selection.contains($0.id) }) else { return }
        change("删除图片") {
            images.removeAll { selection.contains($0.id) }
            // 选中下一张，连着按删除可以一张张删。
            selection = images.isEmpty ? [] : [images[min(first, images.count - 1)].id]
        }
    }

    func removeAll() {
        change("全部清空") {
            images = []
            selection = []
        }
    }

    func duplicateSelection() {
        change("复制图片") {
            var copies = Set<UUID>()
            images = images.flatMap { image -> [ImagePage] in
                guard selection.contains(image.id) else { return [image] }
                var copy = image
                copy.id = UUID()
                copies.insert(copy.id)
                return [image, copy]
            }
            selection = copies
        }
    }

    func edit(_ name: String, _ work: (inout ImageEdit) -> Void) {
        change(name) {
            for index in images.indices where selection.contains(images[index].id) { work(&images[index].edit) }
        }
    }

    func rotate(clockwise: Bool) { edit("旋转") { $0.rotate(clockwise: clockwise) } }
    func flip() { edit("翻转") { $0.flip() } }
    func setFilter(_ filter: ImageEdit.Filter) { edit("调整颜色") { $0.filter = filter } }

    /// 选中的都是同一种颜色处理时返回它。
    var commonFilter: ImageEdit.Filter? {
        let filters = Set(selectedImages.map(\.edit.filter))
        return filters.count == 1 ? filters.first : nil
    }

    func beginCropping(_ id: UUID? = nil) {
        guard let image = images.first(where: { $0.id == id ?? selectedImages.first?.id }) else { return }
        selection = [image.id]
        cropping = image
    }

    /// crop 是在看到的画面（已经翻转、旋转）上框的范围；nil 或整张就是不裁。
    func finishCropping(_ id: UUID, crop: CGRect?) {
        cropping = nil
        change("裁剪") {
            guard let index = images.firstIndex(where: { $0.id == id }) else { return }
            let isWhole = crop.map { $0.width > 0.995 && $0.height > 0.995 } ?? true
            images[index].edit.crop = isWhole ? nil : crop.map { images[index].edit.toOriginal($0) }
        }
    }

    // MARK: - 缩略图

    private func refreshThumbnails() {
        let ids = Set(images.map(\.id))
        thumbnails = thumbnails.filter { ids.contains($0.key) }
        thumbnailEdits = thumbnailEdits.filter { ids.contains($0.key) }
        let stale = images.filter { thumbnailEdits[$0.id] != $0.edit }
        for image in stale { thumbnailEdits[image.id] = image.edit }
        guard !stale.isEmpty else { return }
        Task {
            await withTaskGroup(of: (ImagePage, CGImage?).self) { group in
                var rest = stale[...]
                func next() {
                    guard let image = rest.popFirst() else { return }
                    group.addTask(priority: .userInitiated) { (image, ImagePDFRenderer.edited(image, maxPixel: 360)) }
                }
                for _ in 0..<4 { next() }
                while let (image, picture) = await group.next() {
                    if let picture, thumbnailEdits[image.id] == image.edit { thumbnails[image.id] = NSImage(cgImage: picture, size: .zero) }
                    next()
                }
            }
        }
    }

    // MARK: - 预览

    func scheduleRender() {
        guard isActive, showsPreview else { return }
        renderTimer?.cancel()
        renderTimer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            await self?.render()
        }
    }

    private var currentKey: RenderKey { RenderKey(images: images, settings: settings) }

    private func render() async {
        guard !isRendering else { return }
        isRendering = true
        defer { isRendering = false }
        while isActive {
            let key = currentKey
            guard key != renderedKey else { return }
            guard !key.images.isEmpty else {
                renderedKey = key
                preview = nil
                pageNumbers = [:]
                renderError = nil
                return
            }
            renderNumber += 1
            let output = workspace.file("预览-\(renderNumber).pdf")
            do {
                let result = try await renderer.render(key.images, settings: key.settings, title: title, to: output)
                let previous = preview?.url
                preview = PreviewDocument(url: output)
                pageNumbers = result.pages
                renderError = result.unreadable.isEmpty ? nil : "读不出来：\(result.unreadable.joined(separator: "、"))"
                if let previous { try? FileManager.default.removeItem(at: previous) }
            } catch {
                renderError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            renderedKey = key
        }
    }

    /// 点了一张图片：预览滚到它那一页。
    func revealInPreview(_ id: UUID) {
        guard let page = pageNumbers[id]?.lowerBound else { return }
        target = PreviewTarget(serial: (target?.serial ?? 0) + 1, page: page - 1, offset: 0.05)
    }

    private func expire(_ notice: MakerNotice) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            if self?.notice == notice { self?.notice = nil }
        }
    }

    // MARK: - 导出

    func currentPDF() async throws -> URL {
        let key = currentKey
        if key == renderedKey, renderError == nil, let preview { return preview.url }
        let output = workspace.file("导出.pdf")
        try? FileManager.default.removeItem(at: output)
        _ = try await renderer.render(key.images, settings: key.settings, title: title, to: output)
        return output
    }

    func exportPDF(window: NSWindow?) {
        guard !images.isEmpty else { return }
        Task {
            guard let destination = await PDFExport.chooseDestination(name: title, type: .pdf, window: window) else { return }
            do {
                try PDFExport.place(try await currentPDF(), at: destination)
                notice = .saved(destination)
            } catch {
                notice = MakerNotice(kind: .warning, text: "导出失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
            }
        }
    }

    func copyPDF() {
        guard !images.isEmpty else { return }
        Task {
            do {
                PDFExport.copy(try workspace.shareCopy(of: try await currentPDF(), name: title))
                notice = MakerNotice(kind: .success, text: "已拷贝 PDF，可以粘贴到聊天窗口或访达里")
            } catch {
                notice = MakerNotice(kind: .warning, text: "拷贝失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
            }
        }
    }

    /// 准备带去格式转换的图片：处理过的（裁剪、旋转、调色）按现在的样子存一份，没处理过的直接用原文件。
    func processed(_ pages: [ImagePage]) async -> [ConvertModel.Processed] {
        let folder = workspace.file("处理后/\(UUID().uuidString)")
        return await Task.detached(priority: .userInitiated) {
            pages.enumerated().compactMap { index, page in
                guard page.edit != ImageEdit() else { return ConvertModel.Processed(source: page.file, origin: page.file) }
                // 每张一个文件夹：不同文件夹来的图片可能同名。
                let own = folder.appendingPathComponent("\(index)", isDirectory: true)
                try? FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
                return ImagePDFRenderer.export(page, to: own).map { ConvertModel.Processed(source: $0, origin: page.file) }
            }
        }.value
    }

    /// 「转成图片格式…」：不要 PDF，要 JPEG、PNG 这些。带去格式转换窗口，这边的列表不动。
    func convertToImages(_ pages: [ImagePage]) {
        guard !pages.isEmpty, !isPreparing else { return }
        isPreparing = true
        let edited = pages.filter { $0.edit != ImageEdit() }.count
        if edited > 0 { notice = MakerNotice(text: "正在按处理后的样子准备 \(edited) 张图片…") }
        Task {
            let images = await processed(pages)
            isPreparing = false
            notice = images.count < pages.count ? MakerNotice(kind: .warning, text: "有 \(pages.count - images.count) 张图片读不了，没有带过去") : nil
            if !images.isEmpty { AppServices.shared.convert.show(processed: images) }
        }
    }

    func shareCopy() -> URL? { preview.flatMap { try? workspace.shareCopy(of: $0.url, name: title) } }
}
