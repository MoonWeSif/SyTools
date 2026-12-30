import AppKit
import Observation
import UniformTypeIdentifiers

/// 查看器里打开的一张照片。
struct ExifDocument: Identifiable {
    let id: String
    let url: URL
    var metadata: PhotoMetadata?
    var presentation: ExifPresentation?
    var preview: NSImage?
    var thumbnail: NSImage?

    var isLoading: Bool { metadata == nil }
    var name: String { url.lastPathComponent }
}

/// 照片信息查看器的状态：打开的照片、选中的那张、搜索、显示原始值。
@Observable
final class ExifViewerModel {
    private(set) var documents: [ExifDocument] = []
    var selectedID: String?
    var query = ""
    var showsRaw = UserDefaults.standard.bool(forKey: "exif.showsRaw") {
        didSet { UserDefaults.standard.set(showsRaw, forKey: "exif.showsRaw") }
    }
    var showsMap = UserDefaults.standard.object(forKey: "exif.showMap") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showsMap, forKey: "exif.showMap") }
    }
    /// 窗口顶上的提示（访达里没选中照片、没有权限……），关掉或打开照片后消失。
    var notice: String?
    /// 选中的行（⌘C 复制它的值）。
    var selectedRowID: String?
    /// 各组的展开状态（没记录的按默认）。
    var expanded: [String: Bool] = [:]
    /// 内容凭证卡片里展开的部分（「照片编号/assertions」……）。
    var expandedC2PA: Set<String> = []
    /// 内容凭证卡片正在看的清单（默认当前清单）。
    var shownManifest: [String: String] = [:]

    var selected: ExifDocument? { documents.first { $0.id == selectedID } }

    /// 打开几张照片：已经开着的直接选中；新的加到列表后面，在后台读取。返回实际打开的张数。
    @discardableResult
    func open(_ urls: [URL]) -> Int {
        var firstID: String?
        var opened = 0
        for url in urls.map(\.standardizedFileURL) {
            let id = url.path
            if documents.contains(where: { $0.id == id }) {
                firstID = firstID ?? id
                continue
            }
            documents.append(ExifDocument(id: id, url: url))
            firstID = firstID ?? id
            opened += 1
            load(url, id: id)
        }
        if let firstID {
            selectedID = firstID
            notice = nil
        }
        return opened
    }

    func remove(_ id: String) {
        guard let index = documents.firstIndex(where: { $0.id == id }) else { return }
        documents.remove(at: index)
        if selectedID == id {
            selectedID = documents.indices.contains(index) ? documents[index].id : documents.last?.id
        }
    }

    func isExpanded(_ section: ExifSection) -> Bool {
        if !query.isEmpty { return true }
        return expanded[section.id] ?? section.expandedByDefault
    }

    func toggle(_ section: ExifSection) {
        expanded[section.id] = !isExpanded(section)
    }

    private func load(_ url: URL, id: String) {
        Task {
            let loaded = await Task.detached(priority: .userInitiated) { () -> (PhotoMetadata, ExifPresentation, CGImage?, CGImage?) in
                let metadata = PhotoMetadataReader.read(url)
                let presentation = ExifPresenter.present(metadata)
                let preview = PhotoMetadataReader.preview(url, maxPixels: 1400)
                let thumbnail = PhotoMetadataReader.preview(url, maxPixels: 96)
                return (metadata, presentation, preview, thumbnail)
            }.value
            guard let index = documents.firstIndex(where: { $0.id == id }) else { return }
            documents[index].metadata = loaded.0
            documents[index].presentation = loaded.1
            documents[index].preview = loaded.2.map { NSImage(cgImage: $0, size: .zero) }
            documents[index].thumbnail = loaded.3.map { NSImage(cgImage: $0, size: .zero) }
        }
    }

    // MARK: - 复制

    func copy(_ text: String) {
        let pasteboard = BookmarkActions.pasteboard
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    func copyAll(asJSON: Bool) {
        guard let document = selected, let metadata = document.metadata, let presentation = document.presentation else { return }
        copy(asJSON ? ExifPresenter.json(metadata) : ExifPresenter.plainText(metadata, presentation: presentation))
    }

    /// 选中行的值（⌘C）。
    func copySelectedRow() -> Bool {
        guard let id = selectedRowID, let row = findRow(id) else { return false }
        copy(showsRaw ? row.raw : row.value)
        return true
    }

    func findRow(_ id: String) -> ExifRow? {
        func search(_ rows: [ExifRow]) -> ExifRow? {
            for row in rows {
                if row.id == id { return row }
                if let found = search(row.children) { return found }
            }
            return nil
        }
        func walk(_ sections: [ExifSection]) -> ExifRow? {
            for section in sections {
                if let found = search(section.rows) ?? walk(section.subsections) { return found }
            }
            return nil
        }
        return selected?.presentation.flatMap { walk($0.sections) }
    }

    /// 能看的文件：图片（含 RAW）。其他文件也能打开（可能带内容凭证），读不了会提示。
    static func isSupported(_ url: URL) -> Bool {
        guard let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType else { return false }
        return type.conforms(to: .image)
    }
}
