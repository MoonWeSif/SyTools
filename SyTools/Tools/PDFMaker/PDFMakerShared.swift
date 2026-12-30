import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

// 「Markdown 编辑」和「图片转 PDF」两个窗口共用的部分（docs/converter-design.md 13、14）：
// 读剪贴板、边改边更新的 PDF 预览、导出和拷贝。

// MARK: - 剪贴板

/// 剪贴板里有什么：文件、图片本身（截图、网页里复制的图）、还是文字。
nonisolated enum ClipboardContent: Equatable {
    struct Image: Equatable {
        var data: Data
        var fileExtension: String
    }

    case files([URL])
    case images([Image])
    case text(String)
    case empty

    private static let imageTypes: [(NSPasteboard.PasteboardType, String)] = [
        (.png, "png"), (NSPasteboard.PasteboardType(UTType.jpeg.identifier), "jpg"),
        (NSPasteboard.PasteboardType(UTType.heic.identifier), "heic"), (NSPasteboard.PasteboardType(UTType.gif.identifier), "gif"),
        (NSPasteboard.PasteboardType(UTType.webP.identifier), "webp"), (.tiff, "tiff"),
    ]

    static func read(_ pasteboard: NSPasteboard) -> ClipboardContent {
        let files = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if !files.isEmpty { return .files(files.map(\.standardizedFileURL)) }
        // 表格、文稿里复制的内容常常同时带一张图片，以文字为准；网页里复制的图片带的「文字」只是它的地址，以图片为准。
        let text = pasteboard.string(forType: .string) ?? ""
        let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasText, !MarkdownFormatting.isWebAddress(text) { return .text(text) }
        let images = (pasteboard.pasteboardItems ?? []).compactMap(image)
        if !images.isEmpty { return .images(images) }
        return hasText ? .text(text) : .empty
    }

    private static func image(_ item: NSPasteboardItem) -> Image? {
        for (type, fileExtension) in imageTypes {
            guard let data = item.data(forType: type), !data.isEmpty else { continue }
            // TIFF 不压缩，几十兆很常见：换成 PNG 存，画面一样。
            if type == .tiff {
                guard let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) else { continue }
                return Image(data: png, fileExtension: "png")
            }
            return Image(data: data, fileExtension: fileExtension)
        }
        return nil
    }
}

extension ClipboardContent {
    /// 剪贴板里大概是什么：只看类型、不读内容，启动器边输入边用。
    enum Kind {
        case text, image, other

        @MainActor static func current() -> Kind {
            let pasteboard = BookmarkActions.pasteboard
            if pasteboard.availableType(from: [.fileURL]) != nil { return .other }
            if pasteboard.availableType(from: [.string]) != nil { return .text }
            return pasteboard.availableType(from: [.png, .tiff]) != nil ? .image : .other
        }
    }
}

// MARK: - 导出

enum PDFExport {
    /// 存到哪：弹存储对话框，记住上次的文件夹。同名时由系统询问是否替换。
    static func chooseDestination(name: String, type: UTType, window: NSWindow?) async -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = fileName(name) + "." + (type.preferredFilenameExtension ?? "")
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        if let path = UserDefaults.standard.string(forKey: folderKey), FileManager.default.fileExists(atPath: path) {
            panel.directoryURL = URL(fileURLWithPath: path, isDirectory: true)
        }
        let response = if let window { await panel.beginSheetModal(for: window) } else { await panel.begin() }
        guard response == .OK, let url = panel.url else { return nil }
        UserDefaults.standard.set(url.deletingLastPathComponent().path, forKey: folderKey)
        return url
    }

    static let folderKey = "pdfMaker.exportFolder"

    /// 用标题当文件名：去掉文件名里不能用的字符，太长的截短。
    nonisolated static func fileName(_ title: String) -> String {
        let cleaned = title.components(separatedBy: CharacterSet(charactersIn: "/:\\\n\r\t")).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return cleaned.isEmpty ? "未命名" : String(cleaned.prefix(60)).trimmingCharacters(in: .whitespaces)
    }

    /// 写到最终位置（用户已经在对话框里同意替换）。先放旁边再换过去，中途失败不会弄坏原来的文件。
    nonisolated static func place(_ temporary: URL, at destination: URL) throws {
        if FileManager.default.fileExists(atPath: destination.path) {
            let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let staged = folder.appendingPathComponent(destination.lastPathComponent)
            try FileManager.default.copyItem(at: temporary, to: staged)
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: staged)
        } else {
            try FileManager.default.copyItem(at: temporary, to: destination)
        }
    }

    /// 拷贝成文件：可以直接粘贴到聊天窗口、访达、邮件里。
    static func copy(_ url: URL) {
        let pasteboard = BookmarkActions.pasteboard
        pasteboard.clearContents()
        pasteboard.writeObjects([url as NSURL])
    }
}

/// 一个窗口自己的临时文件夹：粘贴的图片、预览、拷贝和拖出去的 PDF 放在这里。
/// 名字里带进程号：SyTools 退出后，留下的在下次用到时清掉；还在运行的不管放了多久都不动。
final class MakerWorkspace {
    nonisolated static let prefix = "SyTools-PDFMaker-"
    let folder: URL

    init() {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(Self.prefix)\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Task.detached(priority: .background) { Self.removeLeftovers() }
    }

    func file(_ name: String) -> URL { folder.appendingPathComponent(name) }

    /// 这个文件是不是放在临时文件夹里（粘贴的图片、处理后的图片）：是的话，旁边不能放转好的文件。
    nonisolated static func holds(_ url: URL) -> Bool { url.pathComponents.contains { $0.hasPrefix(prefix) } }

    /// 给拖出去、拷贝用的一份，文件名就是文档标题。
    func shareCopy(of url: URL, name: String) throws -> URL {
        let shared = folder.appendingPathComponent("分享", isDirectory: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let target = shared.appendingPathComponent(PDFExport.fileName(name) + ".pdf")
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.copyItem(at: url, to: target)
        return target
    }

    nonisolated static func removeLeftovers(in parent: URL = FileManager.default.temporaryDirectory, olderThan age: TimeInterval = 12 * 3600) {
        let children = (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for child in children where child.lastPathComponent.hasPrefix(prefix) {
            // kill(pid, 0) 不发信号，只看进程在不在。
            if let owner = pid_t(child.lastPathComponent.dropFirst(prefix.count).prefix { $0 != "-" }), owner > 0, kill(owner, 0) == 0 { continue }
            let modified = (try? child.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if Date().timeIntervalSince(modified) > age { try? FileManager.default.removeItem(at: child) }
        }
    }
}

// MARK: - 底部的提示

/// 窗口底部的一条提示，可以带一个操作（撤销、在访达中显示、选文件夹）。
struct MakerNotice: Identifiable, Equatable {
    enum Kind { case info, success, warning }

    let id = UUID()
    var kind: Kind = .info
    var text: String
    var actionTitle: String?
    var action: () -> Void = {}

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    static func saved(_ url: URL) -> MakerNotice {
        MakerNotice(kind: .success, text: "已导出「\(url.lastPathComponent)」", actionTitle: "在访达中显示") {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
}

struct MakerNoticeView: View {
    let notice: MakerNotice
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(notice.text).lineLimit(1).truncationMode(.middle).help(notice.text)
            if let title = notice.actionTitle {
                Button(title, action: notice.action).buttonStyle(.link)
            }
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("关掉这条提示")
        }
        .font(AppFont.secondary)
    }

    private var symbol: String {
        switch notice.kind {
        case .info: "info.circle"
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        }
    }

    private var tint: Color {
        switch notice.kind {
        case .info: .secondary
        case .success: .green
        case .warning: .orange
        }
    }
}

// MARK: - 预览

/// 预览里显示的一份 PDF。
struct PreviewDocument: Equatable {
    let url: URL
    let pageCount: Int
    let paper: String
    let size: Int64

    init?(url: URL) {
        guard let document = CGPDFDocument(url as CFURL), document.numberOfPages > 0 else { return nil }
        self.url = url
        pageCount = document.numberOfPages
        var sizes = Set<String>()
        for number in 1...min(document.numberOfPages, 200) {
            if let page = document.page(at: number) { sizes.insert(PreviewFileInfo.paperName(page.getBoxRect(.cropBox).size)) }
        }
        let bases = Set(sizes.map { $0.replacingOccurrences(of: " 横向", with: "") })
        paper = sizes.count == 1 ? sizes.first! : (bases.count == 1 ? bases.first! : "多种尺寸")
        size = PreviewFileInfo.size(of: url)
    }

    var summary: String { "\(pageCount) 页 · \(paper) · \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))" }
}

/// 预览滚到哪：第几页（从 0 数）、离页顶多远（0–1）。serial 变了才滚。
struct PreviewTarget: Equatable {
    var serial: Int
    var page: Int
    var offset: Double
}

/// 边改边更新的 PDF 预览：换新的一份时滚动位置和缩放不变，也不闪白。
struct LivePDFView: NSViewRepresentable {
    let document: PreviewDocument?
    var target: PreviewTarget?

    func makeNSView(context: Context) -> LivePDFContainer { LivePDFContainer() }

    func updateNSView(_ view: LivePDFContainer, context: Context) {
        view.show(document?.url)
        if let target { view.scroll(to: target) }
    }
}

/// 两个叠在一起的 PDF 视图轮流用：新的一份先在看不见的那个里排好、画好，再切过去。
final class LivePDFContainer: NSView {
    private let views = [PDFView(), PDFView()]
    private var active = 0
    private var shown: URL?
    private var swap: DispatchWorkItem?
    private var isSwapping = false
    private var lastTarget: PreviewTarget?
    private var pendingTarget: PreviewTarget?
    #if DEBUG
    var visibleView: PDFView { views[active] }
    #endif

    override init(frame: NSRect) {
        super.init(frame: frame)
        for view in views {
            view.autoScales = true
            view.displayMode = .singlePageContinuous
            view.displaysPageBreaks = true
            view.backgroundColor = .underPageBackgroundColor
            view.autoresizingMask = [.width, .height]
            view.frame = bounds
            addSubview(view)
        }
        views[1].isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ url: URL?) {
        guard url != shown else { return }
        shown = url
        swap?.cancel()
        isSwapping = false
        guard let url else {
            views.forEach { $0.document = nil }
            return
        }
        let front = views[active]
        // 读进内存：预览文件会被下一份换掉。
        guard let data = try? Data(contentsOf: url), let document = PDFDocument(data: data) else { return }
        guard front.document != nil else {
            front.document = document
            fitWidth(front)
            applyPendingTarget()
            return
        }
        let next = 1 - active
        let back = views[next]
        let position = topOffset(front)
        let scale = front.autoScales ? nil : front.scaleFactor
        back.frame = bounds
        back.document = document
        if let scale { back.autoScales = false; back.scaleFactor = scale } else { fitWidth(back) }
        // 上面那层要在看不见的情况下先画好：给一点点不透明度，系统才会画。
        if next == 1 { back.alphaValue = 0.01 }
        back.isHidden = false
        if let position { setTopOffset(position, in: back) }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // 等待时用户可能又滚动了：按最新的位置来。
            if let latest = self.topOffset(front) { self.setTopOffset(latest, in: back) }
            back.alphaValue = 1
            front.isHidden = true
            front.document = nil
            self.active = next
            self.isSwapping = false
            self.applyPendingTarget()
        }
        swap = work
        isSwapping = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    /// 缩放到页宽。滚动条一直显示时要占一条宽度，它出现后再算一次，不然页面右边会被盖住。
    private func fitWidth(_ view: PDFView) {
        view.autoScales = true
        view.layoutDocumentView()
        view.layoutSubtreeIfNeeded()
        view.scaleFactor = view.scaleFactorForSizeToFit
        view.autoScales = true
        view.layoutDocumentView()
    }

    /// 滚到指定位置；已经在视野里就不动。
    func scroll(to target: PreviewTarget) {
        guard target.serial != lastTarget?.serial else { return }
        lastTarget = target
        pendingTarget = target
        if !isSwapping { applyPendingTarget() }
    }

    private func applyPendingTarget() {
        guard let target = pendingTarget else { return }
        let view = views[active]
        guard let document = view.document, let page = document.page(at: min(target.page, document.pageCount - 1)),
              let scroll = view.documentView?.enclosingScrollView, bounds.height > 0 else { return }
        pendingTarget = nil
        let box = page.bounds(for: view.displayBox)
        let point = view.convert(NSPoint(x: box.minX, y: box.maxY - box.height * target.offset), from: page)
        let fromTop = view.isFlipped ? point.y : view.bounds.height - point.y
        guard fromTop < view.bounds.height * 0.1 || fromTop > view.bounds.height * 0.8 else { return }
        guard let current = topOffset(view) else { return }
        let limit = max(0, (view.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height)
        setTopOffset(min(max(0, current + fromTop - view.bounds.height * 0.3), limit), in: view)
    }

    /// 可见区域顶边离文档顶边多远（文档变长变短时，按顶边算才不会跳）。
    private func topOffset(_ view: PDFView) -> CGFloat? {
        guard let content = view.documentView, let clip = content.enclosingScrollView?.contentView else { return nil }
        return clip.isFlipped ? clip.bounds.minY : content.frame.height - clip.bounds.maxY
    }

    private func setTopOffset(_ offset: CGFloat, in view: PDFView) {
        guard let content = view.documentView, let scroll = content.enclosingScrollView else { return }
        let clip = scroll.contentView
        var origin = clip.bounds.origin
        origin.y = clip.isFlipped ? offset : content.frame.height - clip.bounds.height - offset
        clip.scroll(to: origin)
        scroll.reflectScrolledClipView(clip)
    }
}

/// 预览顶上左边：PDF 图标（可以拖出去）、页数、纸张、大小。
struct PreviewSummary: View {
    let document: PreviewDocument?
    let isUpdating: Bool
    /// 拖出去时才准备好带标题的那一份。
    let makeShareCopy: () -> URL?

    var body: some View {
        HStack(spacing: 8) {
            if let document {
                Label(document.summary, systemImage: "doc.richtext")
                    .lineLimit(1)
                    .contentShape(Rectangle())
                    .onDrag { makeShareCopy().flatMap(NSItemProvider.init(contentsOf:)) ?? NSItemProvider() }
                    .help("按住拖到访达、聊天窗口里，就是这份 PDF")
            } else {
                Text(isUpdating ? "正在排版…" : "预览")
            }
            if isUpdating, document != nil { ProgressView().controlSize(.mini) }
        }
        .font(AppFont.secondary)
        .foregroundStyle(.secondary)
    }
}
