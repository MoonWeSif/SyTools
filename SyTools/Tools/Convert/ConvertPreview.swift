import AppKit
import AVKit
import PDFKit
import Quartz
import SwiftUI
import UniformTypeIdentifiers

// 格式转换的预览（docs/converter-design.md 10.2）：右侧预览栏，「原文件 | 转换后」两边；
// 还没转的图片和文档先在临时文件夹生成一份看效果，关窗时清掉。

// MARK: - 预览计划

/// 预览栏的两边。
enum ConvertPreviewSide: String, CaseIterable, Identifiable {
    case source, output

    var id: String { rawValue }
    var title: String { self == .source ? "原文件" : "转换后" }
}

/// 一份预览效果的身份：源文件（连同修改时间）、格式、这一类的选项、文件名都一样，就是同一份，不用重新生成。
nonisolated struct ConvertPreviewKey: Hashable, Sendable {
    let sources: [URL]
    let format: OutputFormat
    let category: ConvertCategory
    let options: ConvertOptions
    let tools: ToolAvailability
    let fileName: String
    /// 只影响这一类的选项、源文件修改时间、装了哪些外部工具，编码在一起比较。
    private let fingerprint: Data

    init(sources: [URL], format: OutputFormat, category: ConvertCategory, options: ConvertOptions, tools: ToolAvailability, fileName: String) {
        self.sources = sources
        self.format = format
        self.category = category
        self.options = options
        self.tools = tools
        self.fileName = fileName
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var data: Data
        switch category {
        case .image: data = (try? encoder.encode(options.image)) ?? Data()
        case .document: data = (try? encoder.encode(options.document)) ?? Data()
        case .video, .audio: data = (try? encoder.encode(options)) ?? Data()
        }
        for source in sources {
            let modified = (try? source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
            data.append(contentsOf: withUnsafeBytes(of: modified) { Array($0) })
        }
        data.append(contentsOf: ExternalTool.allCases.map { tools.has($0) ? 1 : 0 })
        fingerprint = data
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sources == rhs.sources && lhs.format == rhs.format && lhs.fileName == rhs.fileName && lhs.fingerprint == rhs.fingerprint
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(sources)
        hasher.combine(format)
        hasher.combine(fileName)
        hasher.combine(fingerprint)
    }
}

/// 「转换后」那一边该显示什么。
enum ConvertPreviewPlan: Equatable {
    /// 已经转好：显示保存下来的文件。
    case saved(URL, size: Int64)
    /// 还没转：先生成一份看效果（不保存）。
    case draft(ConvertPreviewKey)
    case running(Double?)
    /// 不提前生成（视频、音频、PDF 拆成图片），或者缺工具：说明原因。
    case unavailable(String)
    case failed(String)
}

// MARK: - 临时的预览效果

/// 生成并缓存预览效果。文件放在系统临时文件夹自己的子文件夹里，关窗（clear）时整个删掉。
@Observable
final class ConvertPreviewStore {
    enum Draft: Equatable {
        case ready(URL, size: Int64)
        case failed(String)
    }

    /// 生成时要提醒的话（「简化转换」「有图片没带上」）。
    private(set) var notes: [ConvertPreviewKey: String] = [:]

    private(set) var drafts: [ConvertPreviewKey: Draft] = [:]
    @ObservationIgnored private var inFlight: [ConvertPreviewKey: Task<(Draft, String?), Never>] = [:]
    @ObservationIgnored private var order: [ConvertPreviewKey] = []
    /// clear 一次加一；清掉之前开始生成的，生成完直接丢掉。
    @ObservationIgnored private var epoch = 0
    let folder: URL

    static let folderPrefix = "SyTools-ConvertPreview-"
    /// 最多留这么多份，多了删最早的。
    static let limit = 24

    init(parent: URL = FileManager.default.temporaryDirectory) {
        folder = parent.appendingPathComponent(Self.folderPrefix + UUID().uuidString, isDirectory: true)
    }

    func draft(for key: ConvertPreviewKey) -> Draft? { drafts[key] }

    /// 生成一份预览效果；已经有了就直接返回，正在生成就等它。
    @discardableResult
    func generate(_ key: ConvertPreviewKey) async -> Draft {
        if let draft = drafts[key] { return draft }
        if let task = inFlight[key] { return await task.value.0 }
        let epoch = epoch
        let folder = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let task = Task { await Self.make(key, in: folder) }
        inFlight[key] = task
        let (draft, note) = await task.value
        guard epoch == self.epoch else {
            try? FileManager.default.removeItem(at: folder)
            return draft
        }
        inFlight[key] = nil
        remember(key, draft)
        notes[key] = note
        return draft
    }

    private static func make(_ key: ConvertPreviewKey, in folder: URL) async -> (Draft, String?) {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let output = folder.appendingPathComponent(key.fileName)
            let request = ConvertRequest(sources: key.sources, format: key.format, output: output, options: key.options, tools: key.tools)
            var note: String?
            switch key.category {
            case .image: try await ImageConverter.convert(request, progress: { _ in })
            case .document: note = try await DocumentConverter.convert(request, progress: { _ in })
            case .video, .audio: throw ConvertError.failed("视频和音频不提前生成预览")
            }
            guard FileManager.default.fileExists(atPath: output.path) else { throw ConvertError.failed("没有生成输出文件") }
            return (.ready(output, size: PreviewFileInfo.size(of: output)), note)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            return (.failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription), nil)
        }
    }

    private func remember(_ key: ConvertPreviewKey, _ draft: Draft) {
        drafts[key] = draft
        order.append(key)
        while order.count > Self.limit {
            let old = order.removeFirst()
            if case let .ready(url, _)? = drafts[old] { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            drafts[old] = nil
            notes[old] = nil
        }
    }

    /// 关窗时：删掉所有预览效果。
    func clear() {
        epoch += 1
        drafts = [:]
        notes = [:]
        order = []
        inFlight = [:]
        try? FileManager.default.removeItem(at: folder)
    }

    /// 启动时清掉上次没来得及删的（崩溃、强制退出）。只删半天以前的：调试版和正式版可能同时开着，别删了对方正在用的。
    nonisolated static func removeLeftovers(in parent: URL = FileManager.default.temporaryDirectory, olderThan age: TimeInterval = 12 * 3600) {
        let children = (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for child in children where child.lastPathComponent.hasPrefix(folderPrefix) {
            let modified = (try? child.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if Date().timeIntervalSince(modified) > age { try? FileManager.default.removeItem(at: child) }
        }
    }
}

// MARK: - 文件信息

/// 预览栏底下一行的信息：大小、页数和纸张、像素尺寸。
nonisolated enum PreviewFileInfo {
    static func size(of url: URL) -> Int64 {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
        if !isDirectory.boolValue { return Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return pages(in: url).reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// 文件夹里的文件（PDF 拆出来的每页图片），按名字自然排序。
    static func pages(in folder: URL) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return files.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// 「共 3 页 · A4」「1920 × 1080」「共 12 张图片」；看不出来时 nil。
    static func details(_ url: URL) -> String? {
        if isDirectory(url) {
            let count = pages(in: url).count
            return count > 0 ? "共 \(count) 张图片" : nil
        }
        if url.pathExtension.lowercased() == "pdf" {
            guard let document = CGPDFDocument(url as CFURL), document.numberOfPages > 0 else { return nil }
            var parts = ["共 \(document.numberOfPages) 页"]
            if let page = document.page(at: 1) {
                var box = page.getBoxRect(.cropBox)
                if page.rotationAngle % 180 != 0 { box.size = CGSize(width: box.height, height: box.width) }
                parts.append(paperName(box.size))
            }
            return parts.joined(separator: " · ")
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              var width = properties[kCGImagePropertyPixelWidth] as? Int, var height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        if let orientation = properties[kCGImagePropertyOrientation] as? Int, (5...8).contains(orientation) { swap(&width, &height) }
        var text = "\(width) × \(height)"
        let frames = CGImageSourceGetCount(source)
        if frames > 1, ["gif", "png", "webp", "heic", "heics", "avif"].contains(url.pathExtension.lowercased()) { text += " · \(frames) 帧" }
        return text
    }

    /// 纸张名：常见尺寸写名字（「A4」「A4 横向」「Letter」），其他写毫米。
    static func paperName(_ size: CGSize) -> String {
        let papers: [(String, CGFloat, CGFloat)] = [
            ("A3", 841.89, 1190.55), ("A4", 595.28, 841.89), ("A5", 419.53, 595.28),
            ("B5", 498.90, 708.66), ("Letter", 612, 792), ("Legal", 612, 1008),
        ]
        for (name, width, height) in papers {
            if abs(size.width - width) < 3, abs(size.height - height) < 3 { return name }
            if abs(size.width - height) < 3, abs(size.height - width) < 3 { return name + " 横向" }
        }
        let millimeters = { (points: CGFloat) in Int((points / 72 * 25.4).rounded()) }
        return "\(millimeters(size.width)) × \(millimeters(size.height)) 毫米"
    }

    /// 「1.2 MB（小了 62%）」。文档不比：Markdown 转成 PDF 大几百倍是正常的，比了反而误导。
    static func sizeChange(from original: Int64, to size: Int64, category: ConvertCategory) -> String {
        let text = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        guard category != .document, original > 0, size > 0 else { return text }
        let ratio = Double(size) / Double(original)
        if ratio < 0.98 { return "\(text)（小了 \(Int(((1 - ratio) * 100).rounded()))%）" }
        if ratio > 1.02 { return "\(text)（大了 \(Int(((ratio - 1) * 100).rounded()))%）" }
        return text
    }
}

// MARK: - 预览栏

struct ConvertPreviewPane: View {
    @Bindable var model: ConvertModel
    let store: ConvertPreviewStore
    @Binding var side: ConvertPreviewSide

    var body: some View {
        if let item = model.selectedItem {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Text(item.name)
                        .font(AppFont.subsectionTitle)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(item.source.path)
                    Spacer(minLength: 8)
                    Picker("预览", selection: $side) {
                        ForEach(ConvertPreviewSide.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                Divider()
                switch side {
                case .source:
                    PreviewFileView(url: item.source)
                    InfoBar(url: item.source, parts: ["原文件", ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file)])
                case .output:
                    OutputPreview(item: item, plan: model.previewPlan(for: item), store: store)
                        .id(item.id)
                }
            }
        } else {
            ContentUnavailableView {
                Label("没有选中文件", systemImage: "eye")
            } description: {
                Text("点列表里的文件，在这里看原文件和转换后的效果。")
                    .font(AppFont.secondary)
            }
        }
    }
}

/// 「转换后」：已转好的文件、预览效果，或者说明为什么没有。
private struct OutputPreview: View {
    let item: ConvertItem
    let plan: ConvertPreviewPlan
    let store: ConvertPreviewStore
    /// 改了选项、新的效果还在生成时，先留着上一份（不闪成空白）。
    @State private var lastReady: URL?

    var body: some View {
        switch plan {
        case let .saved(url, size):
            PreviewFileView(url: url)
            if let note = item.note { NoteBar(text: note) }
            WordPreviewHint(url: url)
            InfoBar(url: url, parts: ["已保存", PreviewFileInfo.sizeChange(from: item.size, to: size, category: item.category)]) {
                CopyFileButton(url: url)
                Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.borderless)
                    .help("在访达中显示")
            }
        case let .draft(key):
            draft(key)
        case let .running(progress):
            PreviewMessage(symbol: "hourglass", text: "正在转换，转好后在这里显示结果。") {
                if let progress { ProgressView(value: progress).frame(width: 180) } else { ProgressView().controlSize(.small) }
            }
        case let .unavailable(text):
            PreviewMessage(symbol: "eye.slash", text: text)
        case let .failed(text):
            PreviewMessage(symbol: "xmark.octagon", text: "转换失败：\(text)", tint: .red)
        }
    }

    @ViewBuilder
    private func draft(_ key: ConvertPreviewKey) -> some View {
        let draft = store.draft(for: key)
        Group {
            switch draft {
            case let .ready(url, _)?:
                PreviewFileView(url: url)
            case let .failed(message)?:
                PreviewMessage(symbol: "exclamationmark.triangle", text: "生成预览失败：\(message)", tint: .orange)
            case nil:
                if let lastReady {
                    PreviewFileView(url: lastReady)
                        .overlay(alignment: .top) {
                            Label("正在更新预览…", systemImage: "arrow.triangle.2.circlepath")
                                .font(AppFont.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(.regularMaterial, in: Capsule())
                                .padding(.top, 10)
                        }
                } else {
                    PreviewMessage(symbol: "doc.viewfinder", text: "正在生成预览…") { ProgressView().controlSize(.small) }
                }
            }
        }
        .task(id: key) {
            if store.draft(for: key) == nil {
                // 拖画质滑块时会连续变：停一下再生成。
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                await store.generate(key)
            }
            if case let .ready(url, _)? = store.draft(for: key) { lastReady = url }
        }
        if case let .ready(url, size)? = draft {
            if let note = store.notes[key] { NoteBar(text: note) }
            WordPreviewHint(url: url)
            InfoBar(url: url, parts: draftParts(key, size: size))
        } else {
            InfoBar(url: nil, parts: [draft == nil ? "正在生成预览" : "预览效果"])
        }
    }

    /// 「预览效果，还没保存 · 预计 1.2 MB（小了 62%）」；合成 PDF 时写明几张合成一个。
    private func draftParts(_ key: ConvertPreviewKey, size: Int64) -> [String] {
        if key.sources.count > 1 {
            return ["预览效果，还没保存", "\(key.sources.count) 张图片合成一个 PDF", "预计 " + ByteCountFormatter.string(fromByteCount: size, countStyle: .file)]
        }
        return ["预览效果，还没保存", "预计 " + PreviewFileInfo.sizeChange(from: item.size, to: size, category: item.category)]
    }
}

/// 预览区：PDF 用可翻页缩放的 PDF 视图；图片自己画（透明处垫棋盘格，动图会动）；视频音频用系统播放器；
/// 文件夹（PDF 拆成的图片）逐张列出；其他（Word、文本、网页……）交给系统的快速查看。
/// 图片和视频不交给快速查看：嵌在窗口里的快速查看对它们经常一片空白（2026-12-11 实测）。
struct PreviewFileView: View {
    let url: URL

    private var type: UTType? { UTType(filenameExtension: url.pathExtension) }

    var body: some View {
        Group {
            if PreviewFileInfo.isDirectory(url) {
                PagesFolderView(folder: url)
            } else if type?.conforms(to: .pdf) == true {
                PDFKitView(url: url)
            } else if type?.conforms(to: .image) == true {
                ImagePreview(url: url)
            } else if type?.conforms(to: .audiovisualContent) == true {
                MediaPlayerView(url: url)
            } else {
                QuickLookView(url: url)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 信息栏上面的提醒：转好了，但有东西没带上。
private struct NoteBar: View {
    let text: String

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            Label(text, systemImage: "exclamationmark.triangle")
                .font(AppFont.secondary)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        }
    }
}

/// 系统的快速查看画不全 Word：说一声，别让人以为编号、脚注丢了。
private struct WordPreviewHint: View {
    let url: URL

    var body: some View {
        if url.pathExtension.lowercased() == "docx" {
            VStack(spacing: 0) {
                Divider()
                Label("这里的预览不显示编号、公式、脚注和表格线，文件里都有，用 Word 打开就能看到。", systemImage: "info.circle")
                    .font(AppFont.secondary)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
            }
        }
    }
}

/// 底下一行：状态 · 大小 · 页数纸张或像素尺寸。
private struct InfoBar<Trailing: View>: View {
    let url: URL?
    let parts: [String]
    @ViewBuilder var trailing: () -> Trailing
    @State private var details: String?

    init(url: URL?, parts: [String], @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }) {
        self.url = url
        self.parts = parts
        self.trailing = trailing
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                Text((parts + [details].compactMap { $0 }).joined(separator: " · "))
                    .font(AppFont.secondary)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
                trailing()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 34)
        }
        .task(id: url) {
            guard let url else { details = nil; return }
            details = await Task.detached(priority: .userInitiated) { PreviewFileInfo.details(url) }.value
        }
    }
}

private struct PreviewMessage<Accessory: View>: View {
    let symbol: String
    let text: String
    var tint: Color = .secondary
    @ViewBuilder var accessory: () -> Accessory

    init(symbol: String, text: String, tint: Color = .secondary, @ViewBuilder accessory: @escaping () -> Accessory = { EmptyView() }) {
        self.symbol = symbol
        self.text = text
        self.tint = tint
        self.accessory = accessory
    }

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(tint)
            Text(text)
                .font(AppFont.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            accessory()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 具体的预览视图

/// PDF：连续滚动，能缩放、选文字。
private struct PDFKitView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displaysPageBreaks = true
        view.backgroundColor = .underPageBackgroundColor
        view.document = PDFDocument(url: url)
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        guard view.document?.documentURL?.standardizedFileURL != url.standardizedFileURL else { return }
        view.document = PDFDocument(url: url)
        view.autoScales = true
    }
}

/// 其他文件交给系统的快速查看：图片、视频音频（能播放）、Word、文本、网页……
private struct QuickLookView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView {
        let view: QLPreviewView = QLPreviewView(frame: .zero, style: .normal)
        view.shouldCloseWithWindow = false
        view.previewItem = url as NSURL
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {
        if (view.previewItem as? NSURL) as URL? != url { view.previewItem = url as NSURL }
    }

    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) {
        view.close()
    }
}

/// 图片：缩到能放下（不放大），透明的地方垫棋盘格；多帧的 GIF、APNG 交给 NSImageView 播放。
private struct ImagePreview: View {
    let url: URL
    @State private var loaded: Loaded?

    private enum Loaded {
        case still(CGImage, hasAlpha: Bool)
        case animated(NSImage)
        case failed
    }

    var body: some View {
        ZStack {
            Color(nsColor: .underPageBackgroundColor)
            switch loaded {
            case let .still(image, hasAlpha)?:
                Image(decorative: image, scale: 2)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .background { if hasAlpha { Checkerboard() } }
                    .frame(maxWidth: CGFloat(image.width) / 2, maxHeight: CGFloat(image.height) / 2)
                    .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
                    .padding(16)
            case let .animated(image)?:
                AnimatedImageView(image: image).padding(16)
            case .failed?:
                Text("这张图片打不开").font(AppFont.body).foregroundStyle(.secondary)
            case nil:
                ProgressView().controlSize(.small)
            }
        }
        .task(id: url) { loaded = await Self.load(url) }
    }

    private static func load(_ url: URL) async -> Loaded {
        await Task.detached(priority: .userInitiated) { () -> Loaded in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else { return .failed }
            if CGImageSourceGetCount(source) > 1, ["gif", "png", "apng"].contains(url.pathExtension.lowercased()),
               let image = NSImage(contentsOf: url) {
                return .animated(image)
            }
            // 大图缩到长边 3200 像素再显示，够看清压缩效果，也不会占太多内存。
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 3200,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return .failed }
            let alpha = image.alphaInfo
            return .still(image, hasAlpha: ![.none, .noneSkipFirst, .noneSkipLast].contains(alpha))
        }.value
    }
}

/// 透明背景的棋盘格。
private struct Checkerboard: View {
    var body: some View {
        Canvas { context, size in
            let cell: CGFloat = 8
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
            for row in 0..<Int((size.height / cell).rounded(.up)) {
                for column in 0..<Int((size.width / cell).rounded(.up)) where (row + column).isMultiple(of: 2) {
                    context.fill(Path(CGRect(x: CGFloat(column) * cell, y: CGFloat(row) * cell, width: cell, height: cell)),
                                 with: .color(Color(white: 0.85)))
                }
            }
        }
    }
}

private struct AnimatedImageView: NSViewRepresentable {
    let image: NSImage

    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyDown
        view.animates = true
        view.image = image
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return view
    }

    func updateNSView(_ view: NSImageView, context: Context) {
        if view.image !== image { view.image = image }
    }
}

/// 视频、音频：系统播放器控件，不自动播放。
private struct MediaPlayerView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        view.player = AVPlayer(url: url)
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        guard (view.player?.currentItem?.asset as? AVURLAsset)?.url != url else { return }
        view.player?.pause()
        view.player = AVPlayer(url: url)
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}

/// PDF 拆成的每页图片：逐张往下排。
private struct PagesFolderView: View {
    let folder: URL
    @State private var pages: [URL] = []

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                ForEach(pages, id: \.self) { PageThumbnail(url: $0) }
            }
            .padding(14)
        }
        .background(Color(nsColor: .underPageBackgroundColor))
        .task(id: folder) { pages = PreviewFileInfo.pages(in: folder) }
    }
}

private struct PageThumbnail: View {
    let url: URL
    @State private var image: CGImage?

    var body: some View {
        VStack(spacing: 4) {
            Group {
                if let image {
                    Image(decorative: image, scale: 2).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Rectangle().fill(.quaternary).aspectRatio(0.707, contentMode: .fit)
                }
            }
            .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
            Text(url.lastPathComponent)
                .font(AppFont.meta)
                .foregroundStyle(.secondary)
        }
        .task(id: url) {
            image = await Task.detached(priority: .userInitiated) {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil as CGImage? }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 1600,
                ]
                return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            }.value
        }
    }
}

// MARK: - 空格键：快速查看

/// 系统的「快速查看」面板。放进窗口的响应链里（面板顺着响应链找谁来提供内容）。
final class ConvertQuickLook: NSResponder, QLPreviewPanelDataSource {
    private(set) var urls: [URL] = []

    private var panelIfOurs: QLPreviewPanel? {
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(),
              (panel.dataSource as AnyObject?) === self else { return nil }
        return panel
    }

    var isShowing: Bool { panelIfOurs?.isVisible == true }

    /// 空格：没开就打开，开着就关上。
    func toggle(_ urls: [URL]) {
        if let panel = panelIfOurs, panel.isVisible {
            panel.orderOut(nil)
            return
        }
        guard !urls.isEmpty, let panel = QLPreviewPanel.shared() else { return }
        self.urls = urls
        panel.updateController()
        panel.makeKeyAndOrderFront(nil)
        // 正常情况下面板顺着响应链找到这里（beginPreviewPanelControl）；窗口不是主窗口时找不到，直接指定。
        if (panel.dataSource as AnyObject?) !== self { panel.dataSource = self }
        panel.reloadData()
    }

    /// 换了选中的文件或者预览的一边：面板开着就跟着换。
    func update(_ urls: [URL]) {
        self.urls = urls
        guard let panel = panelIfOurs, panel.isVisible else { return }
        if urls.isEmpty { panel.orderOut(nil) } else { panel.reloadData() }
    }

    func close() {
        panelIfOurs?.orderOut(nil)
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { urls.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        urls.indices.contains(index) ? urls[index] as NSURL : nil
    }
}
