import AppKit
import Observation
import QuickLookThumbnailing

/// 列表里的一个文件。
@Observable
final class ConvertItem: Identifiable {
    enum State: Equatable {
        case waiting
        case running(Double?)
        case done(URL, Int64)
        case failed(String)
        case cancelled

        var isFinished: Bool {
            switch self {
            case .done, .failed, .cancelled: true
            default: false
            }
        }
    }

    let id = UUID()
    /// 拿来转的文件。
    let source: URL
    /// 原来的文件：平时就是 source；在「图片转 PDF」里裁剪、旋转过的图片，source 是处理后的临时文件，这里还是原文件。
    let origin: URL
    let category: ConvertCategory
    let size: Int64
    /// 截图、网页里复制的图片没有原文件，转好后没有「原文件旁边」可放。
    let hasOriginal: Bool
    var thumbnail: NSImage?
    /// 单独改了目标格式（右键「单独转成」）；nil 跟着组走。
    var formatOverride: OutputFormat?
    var state: State = .waiting
    /// 转好了但要提醒一句的（「简化转换」「有图片没带上」）。
    var note: String?

    init(source: URL, origin: URL? = nil, category: ConvertCategory) {
        let origin = origin ?? source
        self.source = source
        self.origin = origin
        self.category = category
        hasOriginal = !MakerWorkspace.holds(origin)
        size = Int64((try? origin.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    var name: String { origin.lastPathComponent }
}

/// 格式转换：文件列表、每类的目标格式和选项、转换队列。
@Observable
final class ConvertModel {
    private(set) var items: [ConvertItem] = []
    private(set) var tools = ToolAvailability()
    private(set) var isRunning = false
    /// 一批转完后的汇总（「完成 14 个，失败 1 个」）。
    var summary: String?
    /// 顶上的提示（有文件不支持……）。
    var notice: String?
    /// 预览栏显示的文件。
    var selectedID: UUID?

    var selectedItem: ConvertItem? { items.first { $0.id == selectedID } }

    /// 每类的目标格式。
    var formats: [ConvertCategory: OutputFormat] {
        didSet {
            if let format = formats[.image], format != .imagePDF { imageFormat = format }
            saveSettings()
        }
    }
    /// 图片上次选的图片格式。PDF 只管手上这一批，不记住：下次加图片又回到这个格式，免得想转 JPEG 却出来 PDF。
    @ObservationIgnored private var imageFormat: OutputFormat
    var options: ConvertOptions {
        didSet { saveSettings() }
    }
    /// 保存到哪：nil 为原文件旁边。
    var outputFolder: URL? {
        didSet { if persistsSettings { UserDefaults.standard.set(outputFolder?.path, forKey: Self.folderKey) } }
    }
    /// 没有原文件的（截图）没选过保存位置时放在这里。
    @ObservationIgnored var downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser
    /// 粘贴的图片先存在这里，退出后清掉。
    @ObservationIgnored private lazy var workspace = MakerWorkspace()

    /// 一批转完时调用（启动器的快捷转换用它发通知）。
    @ObservationIgnored var onBatchFinished: (_ done: [URL], _ failed: Int, _ format: OutputFormat?) -> Void = { _, _, _ in }

    @ObservationIgnored private var runTask: Task<Void, Never>?
    /// 正在转的文件 → 取消它的办法。
    @ObservationIgnored private var itemCancellers: [UUID: () -> Void] = [:]
    @ObservationIgnored private var reserved = Set<String>()

    static let formatsKey = "convert.formats"
    static let optionsKey = "convert.options"
    static let folderKey = "convert.outputFolder"

    /// 测试里不保存设置（不改动 App 自己的偏好设置）。
    @ObservationIgnored private let persistsSettings: Bool

    init(defaults: UserDefaults = .standard, detectTools: Bool = true, persistsSettings: Bool = true) {
        self.persistsSettings = persistsSettings
        var formats: [ConvertCategory: OutputFormat] = [:]
        let saved = defaults.dictionary(forKey: Self.formatsKey) as? [String: String] ?? [:]
        for category in ConvertCategory.allCases {
            formats[category] = saved[category.rawValue].flatMap(OutputFormat.named) ?? OutputFormat.defaultFormat(for: category)
        }
        if formats[.image] == .imagePDF { formats[.image] = OutputFormat.defaultFormat(for: .image) }
        imageFormat = formats[.image] ?? OutputFormat.defaultFormat(for: .image)
        self.formats = formats
        options = defaults.data(forKey: Self.optionsKey).flatMap { try? JSONDecoder().decode(ConvertOptions.self, from: $0) } ?? ConvertOptions()
        outputFolder = defaults.string(forKey: Self.folderKey).map { URL(fileURLWithPath: $0, isDirectory: true) }
        if detectTools { refreshTools() }
    }

    func refreshTools() {
        Task {
            let detected = await Task.detached(priority: .utility) { ToolAvailability.detect() }.value
            tools = detected
        }
    }

    #if DEBUG
    func setTools(_ tools: ToolAvailability) { self.tools = tools }
    #endif

    private func saveSettings() {
        guard persistsSettings else { return }
        UserDefaults.standard.set(savedFormats, forKey: Self.formatsKey)
        if let data = try? JSONEncoder().encode(options) { UserDefaults.standard.set(data, forKey: Self.optionsKey) }
    }

    /// 存进偏好设置的格式（图片存上次的图片格式，不存 PDF）。
    var savedFormats: [String: String] {
        var saved = Dictionary(uniqueKeysWithValues: formats.map { ($0.key.rawValue, $0.value.id) })
        saved[ConvertCategory.image.rawValue] = imageFormat.id
        return saved
    }

    // MARK: - 列表

    /// 按类别分组（固定顺序）。
    var groups: [(category: ConvertCategory, items: [ConvertItem])] {
        ConvertCategory.allCases.compactMap { category in
            let members = items.filter { $0.category == category }
            return members.isEmpty ? nil : (category, members)
        }
    }

    var pendingCount: Int { items.filter { !$0.state.isFinished && !isActive($0) }.count }

    func isActive(_ item: ConvertItem) -> Bool {
        if case .running = item.state { return true }
        return false
    }

    /// 加文件：文件夹展开一层以内的文件；不支持的跳过并提示；已经在列表里的不重复加。返回加进来的。
    @discardableResult
    func add(_ urls: [URL]) -> [ConvertItem] {
        var files: [URL] = []
        for url in urls.map(\.standardizedFileURL) {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                let children = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                files += children.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            } else {
                files.append(url)
            }
        }
        // 上一批转过 PDF：手上没有等着转的图片了，新加的回到图片格式。
        if formats[.image] == .imagePDF, !items.contains(where: { $0.category == .image && !$0.state.isFinished }),
           files.contains(where: { InputClassifier.category(of: $0) == .image }) {
            formats[.image] = imageFormat
        }
        var added: [ConvertItem] = []
        var unsupported = 0
        for file in files {
            if items.contains(where: { $0.source == file && !$0.state.isFinished }) { continue }
            guard let category = InputClassifier.category(of: file) else {
                unsupported += 1
                continue
            }
            let item = ConvertItem(source: file, category: category)
            items.append(item)
            added.append(item)
            loadThumbnail(item)
        }
        notice = unsupported > 0 ? "有 \(unsupported) 个文件不是图片、视频、音频或文档，没有加进来。" : nil
        summary = nil
        if selectedItem == nil { selectedID = added.first?.id }
        return added
    }

    /// 剪贴板里的图片本身（截图、网页里复制的图）：先存成文件，再和图片文件一样加进列表。
    @discardableResult
    func add(_ pasted: [ClipboardContent.Image], at date: Date = .now) -> [ConvertItem] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let name = "图片 " + formatter.string(from: date)
        let urls = pasted.compactMap { image -> URL? in
            let url = OutputNamer.destination(for: workspace.file(name + "." + image.fileExtension), fileExtension: image.fileExtension, folder: nil, sourceIsName: true)
            return (try? image.data.write(to: url)) == nil ? nil : url
        }
        let added = add(urls)
        if urls.count < pasted.count { notice = "有 \(pasted.count - urls.count) 张图片没能存下来，可能是磁盘满了。" }
        return added
    }

    /// 从「图片转 PDF」带过来的一张图片。
    struct Processed: Equatable {
        /// 处理后的样子；没处理过就是原文件。
        var source: URL
        var origin: URL
    }

    /// 从「图片转 PDF」带图片过来转成图片格式。列表里同一个文件还没转的，换成新带来的样子。
    @discardableResult
    func add(processed images: [Processed]) -> [ConvertItem] {
        let origins = Set(images.map(\.origin.standardizedFileURL))
        for item in items where item.state == .waiting && origins.contains(item.origin) { remove(item) }
        if formats[.image] == .imagePDF { formats[.image] = imageFormat }
        var added: [ConvertItem] = []
        for image in images {
            let source = image.source.standardizedFileURL
            // 同一张图片复制了几份又没处理过：转一次就够。
            guard !added.contains(where: { $0.source == source }) else { continue }
            let item = ConvertItem(source: source, origin: image.origin.standardizedFileURL, category: .image)
            items.append(item)
            added.append(item)
            loadThumbnail(item)
        }
        notice = nil
        summary = nil
        if let first = added.first { selectedID = first.id }
        return added
    }

    func remove(_ item: ConvertItem) {
        cancel(item)
        if selectedID == item.id, let index = items.firstIndex(where: { $0.id == item.id }) {
            // 选中的被移除：选它下面那个，没有就选上面那个。
            let rest = items.filter { $0.id != item.id }
            selectedID = rest.isEmpty ? nil : rest[min(index, rest.count - 1)].id
        }
        items.removeAll { $0.id == item.id }
    }

    func clearFinished() {
        items.removeAll { $0.state.isFinished }
        if selectedItem == nil { selectedID = items.first?.id }
        summary = nil
    }

    func clearAll() {
        cancelAll()
        items.removeAll()
        selectedID = nil
        summary = nil
        notice = nil
    }

    /// 这个文件实际要转成的格式。
    func format(for item: ConvertItem) -> OutputFormat {
        let format = item.formatOverride ?? formats[item.category] ?? OutputFormat.defaultFormat(for: item.category)
        // PDF 只能取文字或拆成图片：组里选了别的格式时，PDF 默认拆成图片。
        if item.category == .document, InputClassifier.isPDF(item.source), ![OutputFormat.txt, .pdfPages].contains(format) { return .pdfPages }
        return format
    }

    /// 能不能转：需要外部工具而本机没装、或者格式不适用时返回原因。
    func problem(for item: ConvertItem) -> String? {
        let format = format(for: item)
        if let tool = format.requiredTool, !tools.has(tool) { return "需要 \(tool.title)" }
        // 本来就是这个格式的文档：不重排一遍（会改掉它自己的版式）。
        if isAlready(format, item) { return "已经是 \(format.title)" }
        return nil
    }

    private func isAlready(_ format: OutputFormat, _ item: ConvertItem) -> Bool {
        guard item.category == .document else { return false }
        return InputClassifier.isMarkdown(item.source) ? format == .markdown : format.fileExtension == item.source.pathExtension.lowercased()
    }

    /// 转好的文件放在哪：选过的文件夹，不然就是原文件旁边；没有原文件的放「下载」。
    func folder(for item: ConvertItem) -> URL {
        outputFolder ?? (item.hasOriginal ? item.origin.deletingLastPathComponent() : downloads)
    }

    /// 没选过文件夹时「保存到」显示什么。
    var defaultFolderTitle: String {
        let loose = items.filter { !$0.hasOriginal }.count
        if loose == 0 { return "原文件旁边" }
        return loose == items.count ? "「下载」" : "原文件旁边，截图放「下载」"
    }

    /// 预计的输出文件名（列表里显示）：按实际的命名规则算，同名时显示「名字 2.jpg」，一眼看出不会覆盖原文件。
    func expectedName(for item: ConvertItem) -> String {
        let format = format(for: item)
        let folder = folder(for: item)
        let base = item.source.deletingPathExtension().lastPathComponent
        if format == .pdfPages {
            return OutputNamer.destination(for: folder.appendingPathComponent("\(base) 页面"), fileExtension: "", folder: folder, sourceIsName: true).lastPathComponent
        }
        if format == .imagePDF, options.image.mergeIntoPDF {
            let members = mergeMembers
            if let first = members.first, members.count > 1 {
                let name = mergedName(first: first.source, count: members.count) + ".pdf"
                let folder = self.folder(for: first)
                return OutputNamer.destination(for: folder.appendingPathComponent(name), fileExtension: "pdf", folder: folder, sourceIsName: true).lastPathComponent
            }
        }
        let ext = format.fileExtension.isEmpty ? item.source.pathExtension : format.fileExtension
        return OutputNamer.destination(for: item.source, fileExtension: ext, folder: folder).lastPathComponent
    }

    /// 要合成一个 PDF 的图片（按列表顺序）。
    private var mergeMembers: [ConvertItem] {
        items.filter { $0.category == .image && format(for: $0) == .imagePDF && !$0.state.isFinished }
    }

    /// 预览栏「转换后」该显示什么（docs/converter-design.md 10.2）。
    func previewPlan(for item: ConvertItem) -> ConvertPreviewPlan {
        switch item.state {
        case let .done(url, size): return .saved(url, size: size)
        case let .running(progress): return .running(progress)
        case let .failed(message): return .failed(message)
        case .waiting, .cancelled: break
        }
        let format = format(for: item)
        if isAlready(format, item) { return .unavailable("这个文件已经是 \(format.title)，不用转。") }
        if let problem = problem(for: item) { return .unavailable("转成「\(format.title)」\(problem)，装好后才能预览和转换。") }
        switch item.category {
        case .video, .audio:
            return .unavailable("视频和音频转一次要一会儿，不提前生成；转好后可以在这里播放。\n「原文件」那边可以先看原来的样子。")
        case .image, .document:
            break
        }
        if format == .pdfPages {
            return .unavailable("PDF 的每一页会各转成一张图片，画面和原文件一样；转好后可以在这里逐张查看。")
        }
        var sources = [item.source]
        if format == .imagePDF, options.image.mergeIntoPDF {
            let members = mergeMembers
            if members.count > 1, members.contains(where: { $0.id == item.id }) { sources = members.map(\.source) }
        }
        return .draft(ConvertPreviewKey(sources: sources, format: format, category: item.category, options: options, tools: tools,
                                        fileName: expectedName(for: item)))
    }

    private func mergedName(first: URL, count: Int) -> String {
        let base = first.deletingPathExtension().lastPathComponent
        return count > 1 ? "\(base) 等 \(count) 张" : base
    }

    private func loadThumbnail(_ item: ConvertItem) {
        let request = QLThumbnailGenerator.Request(fileAt: item.source, size: CGSize(width: 64, height: 64), scale: 2, representationTypes: .all)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak item] representation, _ in
            guard let image = representation?.nsImage else { return }
            DispatchQueue.main.async { item?.thumbnail = image }
        }
    }

    // MARK: - 转换

    /// 一个任务：通常一个文件；图片合成 PDF 时是一组文件。
    private struct Job {
        var items: [ConvertItem]
        var format: OutputFormat
    }

    /// 开始转换列表里还没转的文件。
    func start() {
        guard !isRunning else { return }
        let pending = items.filter { !$0.state.isFinished && !isActive($0) }
        guard !pending.isEmpty else { return }
        summary = nil
        var jobs: [ConvertCategory: [Job]] = [:]
        for item in pending {
            if let problem = problem(for: item) {
                item.state = .failed(problem)
                continue
            }
            item.state = .waiting
            let format = format(for: item)
            if format == .imagePDF, options.image.mergeIntoPDF {
                if let index = jobs[.image, default: []].firstIndex(where: { $0.format == .imagePDF }) {
                    jobs[.image]![index].items.append(item)
                    continue
                }
            }
            jobs[item.category, default: []].append(Job(items: [item], format: format))
        }
        let batch = pending
        isRunning = true
        runTask = Task {
            await withTaskGroup(of: Void.self) { group in
                for (category, categoryJobs) in jobs {
                    group.addTask { await self.run(categoryJobs, concurrency: category.concurrency) }
                }
            }
            finishBatch(batch)
        }
    }

    /// 启动器的快捷转换：加进列表（窗口打开时能看到进度），用指定格式马上开始。
    func quickConvert(_ urls: [URL], to format: OutputFormat) -> Int {
        let added = add(urls)
        for item in added { item.formatOverride = InputClassifier.format(matching: format, for: item.source, category: item.category) }
        let accepted = added.filter { $0.formatOverride != nil }
        for item in added where item.formatOverride == nil { remove(item) }
        if isRunning {
            // 正在转别的：等这一批完了再开始。
            Task {
                while isRunning { try? await Task.sleep(for: .milliseconds(200)) }
                start()
            }
        } else {
            start()
        }
        return accepted.count
    }

    private func run(_ jobs: [Job], concurrency: Int) async {
        await withTaskGroup(of: Void.self) { group in
            var iterator = jobs.makeIterator()
            for _ in 0..<concurrency {
                guard let job = iterator.next() else { break }
                group.addTask { await self.perform(job) }
            }
            while await group.next() != nil {
                if let job = iterator.next() { group.addTask { await self.perform(job) } }
            }
        }
    }

    private func perform(_ job: Job) async {
        guard let first = job.items.first, !Task.isCancelled, !job.items.allSatisfy({ $0.state == .cancelled }) else { return }
        let items = job.items.filter { $0.state != .cancelled }
        guard !items.isEmpty else { return }
        items.forEach {
            $0.state = .running(nil)
            $0.note = nil
        }

        // 输出路径：先占住名字，转换写到同一个磁盘上的临时文件夹，成功后再挪过去。
        let folder = folder(for: first)
        let isMerge = job.format == .imagePDF && items.count > 1
        let namingSource: URL
        if job.format == .pdfPages {
            namingSource = folder.appendingPathComponent(first.source.deletingPathExtension().lastPathComponent + " 页面")
        } else if isMerge {
            namingSource = folder.appendingPathComponent(mergedName(first: first.source, count: items.count) + ".pdf")
        } else {
            namingSource = first.source
        }
        let ext = job.format == .pdfPages ? "" : outputExtension(job.format, source: first.source)
        let destination = OutputNamer.destination(for: namingSource, fileExtension: ext, folder: folder, reserved: reserved,
                                                  sourceIsName: namingSource != first.source)
        reserved.insert(destination.standardizedFileURL.path)
        defer { reserved.remove(destination.standardizedFileURL.path) }

        let temporaryFolder: URL
        do {
            temporaryFolder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
        } catch {
            items.forEach { $0.state = .failed("没有权限写到「\(folder.lastPathComponent)」，换个保存位置试试") }
            return
        }
        defer { try? FileManager.default.removeItem(at: temporaryFolder) }
        let temporaryOutput = temporaryFolder.appendingPathComponent(destination.lastPathComponent)
        let request = ConvertRequest(sources: items.map(\.source), format: job.format, output: temporaryOutput, options: options, tools: tools)
        let progress: ConvertProgress = { value in
            Task { @MainActor in items.forEach { if case .running = $0.state { $0.state = .running(value) } } }
        }

        let task = Task { () -> String? in
            switch first.category {
            case .image: try await ImageConverter.convert(request, progress: progress)
            case .video: try await VideoConverter.convert(request, progress: progress)
            case .audio: try await AudioConverter.convert(request, progress: progress)
            case .document: return try await DocumentConverter.convert(request, progress: progress)
            }
            return nil
        }
        for item in items { itemCancellers[item.id] = { task.cancel() } }
        defer { items.forEach { itemCancellers[$0.id] = nil } }

        do {
            let note = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            let final = try moveResults(from: temporaryFolder, main: temporaryOutput, to: destination)
            let size = Self.size(of: final)
            items.forEach {
                $0.state = .done(final, size)
                $0.note = note
            }
        } catch {
            if items.contains(where: { $0.state == .cancelled }) || error is CancellationError || (error as? ConvertError).map({ if case .cancelled = $0 { true } else { false } }) == true {
                items.forEach { $0.state = .cancelled }
            } else {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                items.forEach { $0.state = .failed(message) }
            }
        }
    }

    private func outputExtension(_ format: OutputFormat, source: URL) -> String {
        if format == .keepImage, let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil) {
            return ImageConverter.resolvedFormat(format, source: imageSource).fileExtension
        }
        return format.fileExtension
    }

    /// 把临时文件夹里的结果挪到目标位置。附带的文件（Markdown 的图片文件夹）一起挪。挪的那一刻目标被占了就换个名字。
    private func moveResults(from folder: URL, main: URL, to destination: URL) throws -> URL {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: main.path) else { throw ConvertError.failed("没有生成输出文件") }
        var final = destination
        if fileManager.fileExists(atPath: final.path) {
            final = OutputNamer.destination(for: destination, fileExtension: destination.pathExtension, folder: destination.deletingLastPathComponent(),
                                            reserved: reserved, sourceIsName: true)
        }
        try fileManager.moveItem(at: main, to: final)
        for extra in (try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            let target = OutputNamer.destination(for: destination.deletingLastPathComponent().appendingPathComponent(extra.lastPathComponent),
                                                 fileExtension: extra.pathExtension, folder: destination.deletingLastPathComponent(), sourceIsName: true)
            try? fileManager.moveItem(at: extra, to: target)
        }
        return final
    }

    private static func size(of url: URL) -> Int64 {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
        if !isDirectory.boolValue { return Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        let files = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    private func finishBatch(_ batch: [ConvertItem]) {
        isRunning = false
        runTask = nil
        let done = batch.filter { if case .done = $0.state { true } else { false } }
        let failed = batch.filter { if case .failed = $0.state { true } else { false } }.count
        let cancelled = batch.filter { $0.state == .cancelled }.count
        var parts = ["完成 \(done.count) 个"]
        if failed > 0 { parts.append("失败 \(failed) 个") }
        if cancelled > 0 { parts.append("取消 \(cancelled) 个") }
        summary = parts.joined(separator: "，")
        let outputs = done.compactMap { item -> URL? in if case let .done(url, _) = item.state { url } else { nil } }
        let format = batch.first.map(format(for:))
        onBatchFinished(Array(Set(outputs)).sorted { $0.path < $1.path }, failed, format)
    }

    // MARK: - 取消

    func cancel(_ item: ConvertItem) {
        guard !item.state.isFinished else { return }
        item.state = .cancelled
        itemCancellers[item.id]?()
    }

    func cancelAll() {
        for item in items where !item.state.isFinished { cancel(item) }
    }
}
