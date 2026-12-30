import CoreTransferable
import Foundation
import UniformTypeIdentifiers

nonisolated struct Bookmark: Identifiable, Hashable, Codable, Sendable {
    var id: String
    var title: String
    var url: String
    var notes: String
    var folderID: String?
    /// 旧版 D 书签里的标签，暂不提供界面，仅保留数据。
    var tags: [String]
    var starred: Bool
    var createdAt: Date
    var updatedAt: Date
    /// 显示用：所有设备打开次数之和（由使用记录计算，不参与同步合并）。
    var lastOpenedAt: Date?
    var openCount: Int
    /// 每个可同步字段的修改时间戳，键为 `BookmarkField.rawValue`。
    var stamps: [String: SyncStamp]

    init(
        id: String = Bookmark.makeID(),
        title: String,
        url: String,
        notes: String = "",
        folderID: String? = nil,
        tags: [String] = [],
        starred: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date? = nil,
        lastOpenedAt: Date? = nil,
        openCount: Int = 0,
        stamps: [String: SyncStamp] = [:]
    ) {
        self.id = id
        self.title = title
        self.url = url
        self.notes = notes
        self.folderID = folderID
        self.tags = tags
        self.starred = starred
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.lastOpenedAt = lastOpenedAt
        self.openCount = openCount
        self.stamps = stamps
    }

    static func makeID() -> String { "bookmark_" + UUID().uuidString.lowercased() }

    private enum CodingKeys: String, CodingKey {
        case id, title, url, notes, folderID, tags, starred, createdAt, updatedAt, lastOpenedAt, openCount, stamps
    }

    /// 宽容解码：以后新增字段不会让旧文件读不出来。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        folderID = try c.decodeIfPresent(String.self, forKey: .folderID)
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        starred = (try? c.decodeIfPresent(Bool.self, forKey: .starred)) ?? false
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        lastOpenedAt = try c.decodeIfPresent(Date.self, forKey: .lastOpenedAt)
        openCount = try c.decodeIfPresent(Int.self, forKey: .openCount) ?? 0
        stamps = (try? c.decodeIfPresent([String: SyncStamp].self, forKey: .stamps)) ?? [:]
    }

    var host: String { URLHelpers.host(of: url) }
    var displayHost: String { URLHelpers.displayHost(of: url) }
    var displayTitle: String { title.isEmpty ? displayHost : title }
    var lastOpenedSortDate: Date { lastOpenedAt ?? .distantPast }
}

nonisolated struct BookmarkFolder: Identifiable, Hashable, Codable, Sendable {
    var id: String
    var name: String
    var parentID: String?
    /// SF Symbol 名称；nil 表示默认的文件夹图标。
    var symbol: String?
    /// `FolderColor.rawValue`；nil 表示跟随系统强调色。不认识的值（更新版本加的颜色）原样保留。
    var color: String?
    /// 在同级文件夹里的手动顺序，从 0 开始。nil 表示从未排过：排在有顺序的文件夹后面，按名称排。
    var position: Int?
    var createdAt: Date
    /// 每个可同步字段的修改时间戳，键为 `FolderField.rawValue`。
    var stamps: [String: SyncStamp]

    init(
        id: String = BookmarkFolder.makeID(),
        name: String,
        parentID: String? = nil,
        symbol: String? = nil,
        color: String? = nil,
        position: Int? = nil,
        createdAt: Date = Date(),
        stamps: [String: SyncStamp] = [:]
    ) {
        self.id = id
        self.name = name
        self.parentID = parentID
        self.symbol = symbol
        self.color = color
        self.position = position
        self.createdAt = createdAt
        self.stamps = stamps
    }

    static func makeID() -> String { "folder_" + UUID().uuidString.lowercased() }

    private enum CodingKeys: String, CodingKey { case id, name, parentID, symbol, color, position, createdAt, stamps }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "未命名文件夹"
        parentID = try c.decodeIfPresent(String.self, forKey: .parentID)
        symbol = try? c.decodeIfPresent(String.self, forKey: .symbol)
        color = try? c.decodeIfPresent(String.self, forKey: .color)
        position = try? c.decodeIfPresent(Int.self, forKey: .position)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        stamps = (try? c.decodeIfPresent([String: SyncStamp].self, forKey: .stamps)) ?? [:]
    }
}

/// 本地数据文件的格式。
/// v1：只有书签和文件夹。v2：增加字段时间戳、时钟和各设备的打开记录。
nonisolated struct BookmarkLibrary: Codable, Sendable {
    static let currentVersion = 2

    var version = BookmarkLibrary.currentVersion
    var folders: [BookmarkFolder] = []
    var bookmarks: [Bookmark] = []
    /// 本机见过的最大时间戳，重启后时钟从这里继续。
    var clock: SyncStamp?
    /// 设备 ID → 书签 ID → 打开记录。
    var usage: [String: [String: UsageEntry]] = [:]
    /// 写这份文件的版本认识哪些字段。用来发现「旧版本写的文件」：旧版本不认识的字段，
    /// 文件里只可能有从云端带过来的时间戳、没有值，读取时要丢掉这些时间戳。
    var fields: KnownFields?

    init(
        folders: [BookmarkFolder] = [],
        bookmarks: [Bookmark] = [],
        clock: SyncStamp? = nil,
        usage: [String: [String: UsageEntry]] = [:],
        fields: KnownFields? = .current
    ) {
        self.folders = folders
        self.bookmarks = bookmarks
        self.clock = clock
        self.usage = usage
        self.fields = fields
    }

    private enum CodingKeys: String, CodingKey { case version, folders, bookmarks, clock, usage, fields }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        folders = try c.decodeIfPresent([BookmarkFolder].self, forKey: .folders) ?? []
        bookmarks = try c.decodeIfPresent([Bookmark].self, forKey: .bookmarks) ?? []
        clock = try? c.decodeIfPresent(SyncStamp.self, forKey: .clock)
        usage = (try? c.decodeIfPresent([String: [String: UsageEntry]].self, forKey: .usage)) ?? [:]
        fields = try? c.decodeIfPresent(KnownFields.self, forKey: .fields)
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// 书签里参与同步合并的字段。
///
/// 新增字段的规则（保证新旧版本混用时同步仍然正确）：
/// - 加在 `allCases` 里，不加进 `original`。缺少时间戳表示「从未设置过」，任何设备的真实修改都比它新；
/// - 值要有默认值，旧数据、旧版本写的云端记录里没有这个值时用默认值；
/// - 旧版本会原样保留它不认识的字段时间戳（见 `FieldMerge`），升级后由 `KnownFields` 和
///   `CloudSyncController` 的重新拉取补回真实的值。
nonisolated enum BookmarkField: String, CaseIterable, Sendable {
    case title, url, notes, folderID, tags
    case starred

    /// 第 2 版数据格式就有的字段：缺少时间戳时用记录的修改时间补（旧数据迁移）。
    static let original: [BookmarkField] = [.title, .url, .notes, .folderID, .tags]
}

/// 文件夹里参与同步合并的字段。规则同 `BookmarkField`。
nonisolated enum FolderField: String, CaseIterable, Sendable {
    case name, parentID
    case symbol, color
    case position

    static let original: [FolderField] = [.name, .parentID]
}

/// 某个版本认识的字段名。
nonisolated struct KnownFields: Codable, Sendable, Equatable {
    var bookmark: [String]
    var folder: [String]

    static let current = KnownFields(
        bookmark: BookmarkField.allCases.map(\.rawValue),
        folder: FolderField.allCases.map(\.rawValue)
    )

    /// 没有记录字段的文件（加入这个标记之前的版本写的）。
    static let original = KnownFields(
        bookmark: BookmarkField.original.map(\.rawValue),
        folder: FolderField.original.map(\.rawValue)
    )

    /// 本版本认识、但写文件的版本不认识的字段。
    var newlyKnownBookmarkFields: [BookmarkField] {
        BookmarkField.allCases.filter { !bookmark.contains($0.rawValue) }
    }

    var newlyKnownFolderFields: [FolderField] {
        FolderField.allCases.filter { !folder.contains($0.rawValue) }
    }

    /// 写进同步状态，用来判断升级后是否需要重新完整拉取。
    var signature: String {
        "bookmark:" + bookmark.sorted().joined(separator: ",") + ";folder:" + folder.sorted().joined(separator: ",")
    }
}

nonisolated extension Bookmark {
    /// 两个版本之间内容不同的字段。
    func changedFields(comparedTo other: Bookmark) -> Set<BookmarkField> {
        Set(BookmarkField.allCases.filter { !hasSameValue(for: $0, as: other) })
    }

    func hasSameValue(for field: BookmarkField, as other: Bookmark) -> Bool {
        switch field {
        case .title: title == other.title
        case .url: url == other.url
        case .notes: notes == other.notes
        case .folderID: folderID == other.folderID
        case .tags: tags == other.tags
        case .starred: starred == other.starred
        }
    }

    /// 把某个字段的值从另一个版本复制过来（不含时间戳）。
    mutating func copyValue(of field: BookmarkField, from other: Bookmark) {
        switch field {
        case .title: title = other.title
        case .url: url = other.url
        case .notes: notes = other.notes
        case .folderID: folderID = other.folderID
        case .tags: tags = other.tags
        case .starred: starred = other.starred
        }
    }

    func stamp(for field: BookmarkField) -> SyncStamp? { stamps[field.rawValue] }

    /// 所有字段时间戳中最新的一个。
    var latestStamp: SyncStamp? { stamps.values.max() }
}

nonisolated extension BookmarkFolder {
    func changedFields(comparedTo other: BookmarkFolder) -> Set<FolderField> {
        Set(FolderField.allCases.filter { !hasSameValue(for: $0, as: other) })
    }

    func hasSameValue(for field: FolderField, as other: BookmarkFolder) -> Bool {
        switch field {
        case .name: name == other.name
        case .parentID: parentID == other.parentID
        case .symbol: symbol == other.symbol
        case .color: color == other.color
        case .position: position == other.position
        }
    }

    mutating func copyValue(of field: FolderField, from other: BookmarkFolder) {
        switch field {
        case .name: name = other.name
        case .parentID: parentID = other.parentID
        case .symbol: symbol = other.symbol
        case .color: color = other.color
        case .position: position = other.position
        }
    }

    func stamp(for field: FolderField) -> SyncStamp? { stamps[field.rawValue] }

    var latestStamp: SyncStamp? { stamps.values.max() }

    /// 同级文件夹的显示顺序：先按手动顺序；没排过的排在后面按名称；编号重复时（例如两台 Mac
    /// 离线时各排了一次）也按名称，最后按 ID，保证每台 Mac 上的顺序一样。
    static func displayOrder(_ a: BookmarkFolder, _ b: BookmarkFolder) -> Bool {
        switch (a.position, b.position) {
        case let (x?, y?) where x != y: return x < y
        case (.some, nil): return true
        case (nil, .some): return false
        default:
            let byName = a.name.localizedStandardCompare(b.name)
            if byName != .orderedSame { return byName == .orderedAscending }
            return a.id < b.id
        }
    }
}

nonisolated struct FolderNode: Identifiable, Hashable, Sendable {
    var folder: BookmarkFolder
    var children: [FolderNode]
    var id: String { folder.id }
}

nonisolated struct FolderEntry: Identifiable, Hashable, Sendable {
    var folder: BookmarkFolder
    var depth: Int
    var id: String { folder.id }
}

nonisolated enum SidebarItem: Hashable, Sendable {
    case all
    case starred
    case recent
    case frequent
    case unfiled
    case folder(String)
}

/// 添加 / 编辑书签时的表单草稿。
nonisolated struct BookmarkDraft: Equatable, Sendable {
    var title = ""
    var url = ""
    var notes = ""
    var folderID: String?

    init(title: String = "", url: String = "", notes: String = "", folderID: String? = nil) {
        self.title = title
        self.url = url
        self.notes = notes
        self.folderID = folderID
    }

    init(_ bookmark: Bookmark) {
        self.init(title: bookmark.title, url: bookmark.url, notes: bookmark.notes, folderID: bookmark.folderID)
    }
}

extension BookmarkDraft {
    /// 只把相对 `baseline`（表单载入时的值）改过的字段写进书签，避免把整张表单写回、
    /// 覆盖其他设备刚同步来的修改。清空的标题和无效的网址不会写入。
    func applyChanges(since baseline: BookmarkDraft, to bookmark: inout Bookmark) {
        if title != baseline.title {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { bookmark.title = trimmed }
        }
        if url != baseline.url, let normalized = URLHelpers.normalizedInput(url) {
            bookmark.url = normalized
        }
        if notes != baseline.notes { bookmark.notes = notes }
        if folderID != baseline.folderID { bookmark.folderID = folderID }
    }

    /// 书签在别处被修改后更新表单：用户没动过的字段换成新值，正在改的字段保留。
    mutating func rebase(from oldBase: BookmarkDraft, onto newBase: BookmarkDraft) {
        if title == oldBase.title { title = newBase.title }
        if url == oldBase.url { url = newBase.url }
        if notes == oldBase.notes { notes = newBase.notes }
        if folderID == oldBase.folderID { folderID = newBase.folderID }
    }
}

extension BookmarkDraft {
    @MainActor
    static func lastUsedFolderID(in store: BookmarkStore) -> String? {
        store.validFolderID(UserDefaults.standard.string(forKey: SettingsKey.lastAddFolderID))
    }
}

struct EditorRequest: Identifiable {
    enum Mode {
        case add(BookmarkDraft)
        case edit(String)
    }

    let id = UUID()
    var mode: Mode
}

/// 拖拽载体：在应用内移动书签 / 文件夹；书签拖到外部时表现为网址。
nonisolated struct SyDragItem: Codable, Transferable, Sendable {
    enum Kind: String, Codable, Sendable {
        case bookmark
        case folder
    }

    var kind: Kind
    var id: String
    var url: String?

    static func bookmark(_ bookmark: Bookmark) -> SyDragItem {
        SyDragItem(kind: .bookmark, id: bookmark.id, url: bookmark.url)
    }

    static func folder(_ id: String) -> SyDragItem {
        SyDragItem(kind: .folder, id: id, url: nil)
    }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .syDragItem)
        // 拖文件夹时额外带上文件夹标记类型（见 `UTType.syFolderDrag`）。
        DataRepresentation(exportedContentType: .syFolderDrag) { item in Data(item.id.utf8) }
            .exportingCondition { $0.kind == .folder }
        ProxyRepresentation(exporting: { (item: SyDragItem) -> URL in
            URL(string: item.url ?? "") ?? URL(string: "about:blank")!
        })
        .exportingCondition { item in
            item.kind == .bookmark && URL(string: item.url ?? "")?.scheme != nil
        }
    }
}

extension UTType {
    nonisolated static let syDragItem = UTType(exportedAs: "com.syferie.sytools.drag-item")
    /// 拖文件夹时额外带上的标记类型：悬停时读不到拖动内容，靠它区分拖的是文件夹还是书签。
    nonisolated static let syFolderDrag = UTType(exportedAs: "com.syferie.sytools.folder-drag")
}

