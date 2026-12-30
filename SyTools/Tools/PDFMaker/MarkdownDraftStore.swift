import Foundation

/// 一份 Markdown 草稿的信息；正文和图片放在它自己的文件夹里。
nonisolated struct MarkdownDraft: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var updatedAt = Date()
    /// 正文的标题，草稿列表里显示。
    var title = ""
    /// 从已有的 .md 文件打开的：原文件所在的文件夹（相对路径的图片在这里找）和文件名。
    var baseFolder: String?
    var sourceName: String?
    /// 刚放进来时的原文。再用同一段文字打开时，接着用已经改过的这份，不另开一份。
    var original = ""
}

/// Markdown 草稿：只存在本机，边写边存，最多留 10 份（docs/converter-design.md 13.6）。
/// 每份一个文件夹：draft.json、text.md、assets/（粘贴进来的图片）。
@Observable
final class MarkdownDraftStore {
    static let limit = 10

    /// 最近改过的在前面。
    private(set) var drafts: [MarkdownDraft] = []
    @ObservationIgnored let root: URL
    @ObservationIgnored private let files = FileManager.default

    init(root: URL) {
        self.root = root
        let folders = (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        drafts = folders.compactMap { folder in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("draft.json")),
                  let draft = try? JSONDecoder().decode(MarkdownDraft.self, from: data),
                  draft.id.uuidString == folder.lastPathComponent else { return nil }
            return draft
        }
        .sorted { $0.updatedAt > $1.updatedAt }
    }

    func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    func assetsFolder(_ id: UUID) -> URL { folder(id).appendingPathComponent("assets", isDirectory: true) }

    func text(of id: UUID) -> String {
        (try? String(contentsOf: folder(id).appendingPathComponent("text.md"), encoding: .utf8)) ?? ""
    }

    func assets(of id: UUID) -> MarkdownRenderer.Assets {
        let names = (try? files.contentsOfDirectory(atPath: assetsFolder(id).path)) ?? []
        return MarkdownRenderer.Assets(folder: assetsFolder(id), names: names.filter { !$0.hasPrefix(".") }.sorted())
    }

    @discardableResult
    func create(text: String, baseFolder: URL? = nil, sourceName: String? = nil) -> MarkdownDraft {
        var draft = MarkdownDraft()
        draft.baseFolder = baseFolder?.path
        draft.sourceName = sourceName
        draft.original = text
        draft.title = MarkdownFormatting.title(of: text)
        drafts.insert(draft, at: 0)
        write(draft, text: text)
        prune(keeping: draft.id)
        return draft
    }

    /// 保存正文。返回是否写成功。
    @discardableResult
    func save(_ id: UUID, text: String) -> Bool {
        guard let index = drafts.firstIndex(where: { $0.id == id }) else { return false }
        var draft = drafts[index]
        draft.updatedAt = Date()
        draft.title = MarkdownFormatting.title(of: text)
        drafts.remove(at: index)
        drafts.insert(draft, at: 0)
        return write(draft, text: text)
    }

    /// 打开了某一份：算最近用过，下次启动接着改它。
    func touch(_ id: UUID) {
        guard let index = drafts.firstIndex(where: { $0.id == id }) else { return }
        var draft = drafts.remove(at: index)
        draft.updatedAt = Date()
        drafts.insert(draft, at: 0)
        write(draft, text: nil)
    }

    func setBaseFolder(_ folder: URL?, for id: UUID) {
        guard let index = drafts.firstIndex(where: { $0.id == id }) else { return }
        drafts[index].baseFolder = folder?.path
        write(drafts[index], text: nil)
    }

    func delete(_ id: UUID) {
        drafts.removeAll { $0.id == id }
        try? files.removeItem(at: folder(id))
    }

    /// 清掉其他草稿，正在编辑的留着。
    func deleteAll(except current: UUID?) {
        for draft in drafts where draft.id != current { delete(draft.id) }
    }

    /// 空白的草稿不留；超出数量的从最旧的删。
    func prune(keeping current: UUID?) {
        for draft in drafts where draft.id != current && text(of: draft.id).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { delete(draft.id) }
        while drafts.count > Self.limit, let oldest = drafts.last(where: { $0.id != current }) { delete(oldest.id) }
    }

    /// 存一张图片，返回在原文里引用的名字（同名时加编号）。
    func addAsset(_ source: MarkdownTextView.ImageSource, to id: UUID) throws -> String {
        let folder = assetsFolder(id)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let base: String, fileExtension: String
        switch source {
        case let .file(url): (base, fileExtension) = (url.deletingPathExtension().lastPathComponent, url.pathExtension.lowercased())
        case let .data(_, type): (base, fileExtension) = ("图片-1", type)
        }
        // 原文里写成 ![](名字)：括号和尖括号换掉，免得引用被截断。
        let clean = base.components(separatedBy: CharacterSet(charactersIn: "()[]<>\\")).joined(separator: "-")
        let stem = clean.hasPrefix("图片-") ? "图片" : clean
        var number = clean == stem ? 0 : 1
        var name = number == 0 ? "\(stem).\(fileExtension)" : "\(stem)-\(number).\(fileExtension)"
        while files.fileExists(atPath: folder.appendingPathComponent(name).path) {
            number = max(number + 1, 2)
            name = "\(stem)-\(number).\(fileExtension)"
        }
        let target = folder.appendingPathComponent(name)
        switch source {
        case let .file(url): try files.copyItem(at: url, to: target)
        case let .data(data, _): try data.write(to: target)
        }
        return name
    }

    @discardableResult
    private func write(_ draft: MarkdownDraft, text: String?) -> Bool {
        do {
            let folder = folder(draft.id)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            if let text { try text.write(to: folder.appendingPathComponent("text.md"), atomically: true, encoding: .utf8) }
            try JSONEncoder().encode(draft).write(to: folder.appendingPathComponent("draft.json"), options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
