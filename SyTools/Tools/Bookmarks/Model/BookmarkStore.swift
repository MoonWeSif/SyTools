import Foundation
import Observation

nonisolated struct ImportedLibrary: Sendable {
    var folders: [BookmarkFolder]
    var bookmarks: [Bookmark]
}

nonisolated struct ImportSummary: Sendable {
    var addedBookmarks = 0
    var addedFolders = 0
    var skippedDuplicates = 0
}

/// 书签数据的唯一来源。所有修改都在主线程进行，自动保存到 JSON 文件。
///
/// 每次修改都会对比修改前后的数据：变了的字段打上新的时间戳（用于同步合并），
/// 并通过 `onChange` 报告哪些记录需要上传或删除。撤销只撤销那一步涉及的字段和条目。
@Observable
final class BookmarkStore {
    private(set) var bookmarks: [Bookmark] = []
    private(set) var folders: [BookmarkFolder] = []
    /// 数据文件读取失败时的提示（原文件已另存，不会被覆盖）。
    private(set) var loadError: String?

    /// 内容发生变化（不含打开次数）时回调，参数是需要同步的记录。
    @ObservationIgnored var onChange: ((LocalChangeSet) -> Void)?
    /// 本机打开次数变化时回调。
    @ObservationIgnored var onUsageChange: (() -> Void)?
    @ObservationIgnored let fileURL: URL
    @ObservationIgnored let device: DeviceIdentity
    @ObservationIgnored private(set) var clock = HybridClock()
    /// 设备 ID → 书签 ID → 打开记录。书签上的 openCount / lastOpenedAt 由它汇总得出。
    @ObservationIgnored private(set) var usage: [String: [String: UsageEntry]] = [:]
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var searchCache: [String: BookmarkSearchKeys] = [:]

    private struct Snapshot {
        var bookmarks: [Bookmark]
        var folders: [BookmarkFolder]
    }

    /// 一次修改涉及的条目，用于撤销。
    private struct LibraryPatch {
        enum Change<Value, Field: Hashable> {
            case added
            case removed(Value)
            case modified(Value, Set<Field>)
        }

        var bookmarks: [String: Change<Bookmark, BookmarkField>] = [:]
        var folders: [String: Change<BookmarkFolder, FolderField>] = [:]

        var isEmpty: Bool { bookmarks.isEmpty && folders.isEmpty }
        /// 涉及的记录数：撤销 / 重做时据此决定要不要加动画（撤销一次导入就不加）。
        var recordCount: Int { bookmarks.count + folders.count }
    }

    init(fileURL: URL, device: DeviceIdentity) {
        self.fileURL = fileURL
        self.device = device
        load()
    }

    // MARK: - 读写

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            let library = try BookmarkLibrary.decoder.decode(BookmarkLibrary.self, from: data)
            var seenBookmarks = Set<String>()
            var seenFolders = Set<String>()
            bookmarks = library.bookmarks.filter { seenBookmarks.insert($0.id).inserted }
            folders = library.folders.filter { seenFolders.insert($0.id).inserted }
            usage = library.usage
            clock = HybridClock(last: library.clock)

            let needsMigration = library.version < BookmarkLibrary.currentVersion
            if needsMigration {
                copyCurrentFile(toBackupLabeled: "before-v\(BookmarkLibrary.currentVersion)")
            }
            let fileFields = library.fields ?? .original
            dropStampsWithoutValues(fileFields)
            let filledStamps = fillMissingStamps()
            for stamp in bookmarks.flatMap(\.stamps.values) + folders.flatMap(\.stamps.values) {
                clock.observe(stamp)
            }
            adoptLegacyUsage()
            refreshUsageTotals()
            let removedDuplicates = bookmarks.count != library.bookmarks.count || folders.count != library.folders.count
            if needsMigration || filledStamps || removedDuplicates || fileFields != .current {
                saveNow()
            }
        } catch {
            let stamp = Int(Date().timeIntervalSince1970)
            let rescue = fileURL.deletingLastPathComponent().appendingPathComponent("bookmarks-unreadable-\(stamp).json")
            try? FileManager.default.moveItem(at: fileURL, to: rescue)
            loadError = "书签文件无法读取，已另存为 \(rescue.lastPathComponent)。可以在「设置 › 数据」里从备份恢复。"
        }
    }

    /// 文件是不认识某些字段的旧版本写的：这些字段在文件里没有值，只可能有从云端带过来的时间戳。
    /// 丢掉这些时间戳（视为从未设置），真实的值由同步重新拉取时取回。
    private func dropStampsWithoutValues(_ fileFields: KnownFields) {
        let bookmarkKeys = fileFields.newlyKnownBookmarkFields.map(\.rawValue)
        let folderKeys = fileFields.newlyKnownFolderFields.map(\.rawValue)
        if !bookmarkKeys.isEmpty {
            for index in bookmarks.indices {
                for key in bookmarkKeys { bookmarks[index].stamps.removeValue(forKey: key) }
            }
        }
        if !folderKeys.isEmpty {
            for index in folders.indices {
                for key in folderKeys { folders[index].stamps.removeValue(forKey: key) }
            }
        }
    }

    /// 没有时间戳的原有字段（旧数据）用记录自身的时间补上。所有设备对同一份旧数据算出的结果相同。
    /// 之后新增的字段不补：没有时间戳表示从未设置过。
    private func fillMissingStamps() -> Bool {
        var changed = false
        for index in bookmarks.indices {
            for field in BookmarkField.original where bookmarks[index].stamps[field.rawValue] == nil {
                bookmarks[index].stamps[field.rawValue] = .legacy(bookmarks[index].updatedAt)
                changed = true
            }
        }
        for index in folders.indices {
            for field in FolderField.original where folders[index].stamps[field.rawValue] == nil {
                folders[index].stamps[field.rawValue] = .legacy(folders[index].createdAt)
                changed = true
            }
        }
        return changed
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        guard loadError == nil || !bookmarks.isEmpty || !folders.isEmpty else {
            // 读取失败且没有新数据时不写空文件，避免覆盖用户要从备份恢复的状态。
            return
        }
        let library = BookmarkLibrary(folders: folders, bookmarks: bookmarks, clock: clock.last, usage: usage)
        do {
            let data = try BookmarkLibrary.encoder.encode(library)
            makeDailyBackupIfNeeded()
            try data.write(to: fileURL, options: .atomic)
        } catch {
            NSLog("SyTools: 保存书签失败: \(error)")
        }
    }

    /// 每天第一次保存前，把旧文件复制一份到 Backups，保留最近 14 份。
    private func makeDailyBackupIfNeeded() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let target = AppPaths.backupsDirectory(for: fileURL).appendingPathComponent("daily-\(formatter.string(from: Date())).json")
        guard !fm.fileExists(atPath: target.path) else { return }
        try? fm.copyItem(at: fileURL, to: target)
        pruneBackups(prefix: "daily-", keep: 14)
    }

    /// 在覆盖性操作（如从云端删除大量数据）之前手动备份。
    @discardableResult
    func makeBackup(label: String) -> URL? {
        saveNow()
        return copyCurrentFile(toBackupLabeled: label)
    }

    @discardableResult
    private func copyCurrentFile(toBackupLabeled label: String) -> URL? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let target = AppPaths.backupsDirectory(for: fileURL).appendingPathComponent("\(label)-\(formatter.string(from: Date())).json")
        do {
            try FileManager.default.copyItem(at: fileURL, to: target)
            pruneBackups(prefix: "\(label)-", keep: 10)
            return target
        } catch {
            return nil
        }
    }

    private func pruneBackups(prefix: String, keep: Int) {
        let fm = FileManager.default
        let directory = AppPaths.backupsDirectory(for: fileURL)
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        let matching = names.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".json") }.sorted()
        for name in matching.dropLast(keep) {
            try? fm.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    // MARK: - 修改的统一入口（记录时间戳、支持撤销）

    /// - Parameter animatedCount: 这次修改涉及的记录数。给出时，界面上的行增删、计数变化等带动画
    ///   （超过上限或系统减弱动态效果时不加）；nil 表示不加动画（导入、同步、编辑文字等）。
    private func mutate(_ actionName: String, undoManager: UndoManager?, animatedCount: Int? = nil, _ body: () -> Void) {
        // 时间戳、打开次数也在同一个动画事务里改，界面只刷新一次。
        let recorded: (LibraryPatch, LocalChangeSet)? = Motion.changes(count: animatedCount) {
            let before = Snapshot(bookmarks: bookmarks, folders: folders)
            body()
            let (patch, changes) = recordChanges(since: before)
            guard !patch.isEmpty else { return nil }
            // 重新出现的书签（撤销删除等）带着旧的打开次数，按打开记录重新计算。
            let added = Set(patch.bookmarks.compactMap { id, change in
                if case .added = change { return id } else { return nil }
            })
            if !added.isEmpty { refreshUsageTotals(for: added) }
            return (patch, changes)
        }
        guard let (patch, changes) = recorded else { return }
        if let undoManager {
            registerUndo(of: patch, actionName: actionName, undoManager: undoManager)
        }
        scheduleSave()
        onChange?(changes)
    }

    /// 对比修改前后：变了的字段打上新时间戳，没变的字段保留原来的时间戳。
    private func recordChanges(since before: Snapshot) -> (LibraryPatch, LocalChangeSet) {
        var patch = LibraryPatch()
        var changes = LocalChangeSet()
        var stamp: SyncStamp?
        func nextStamp() -> SyncStamp {
            if let stamp { return stamp }
            let new = clock.tick(node: device.id)
            stamp = new
            return new
        }
        let now = Date()

        let oldBookmarks = Dictionary(before.bookmarks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var presentBookmarks = Set<String>()
        for index in bookmarks.indices {
            let id = bookmarks[index].id
            guard presentBookmarks.insert(id).inserted else { continue }
            if let old = oldBookmarks[id] {
                let fields = bookmarks[index].changedFields(comparedTo: old)
                var stamps = old.stamps
                if !fields.isEmpty {
                    let stamp = nextStamp()
                    for field in fields { stamps[field.rawValue] = stamp }
                    bookmarks[index].updatedAt = now
                    patch.bookmarks[id] = .modified(old, fields)
                    changes.saved.insert(.bookmark(id))
                }
                bookmarks[index].stamps = stamps
            } else {
                // 新出现的记录（新建、导入、撤销删除）：所有字段打上新时间戳，
                // 不认识的字段的时间戳保留（撤销删除时，云端可能还留着这些字段的值）。
                let stamp = nextStamp()
                var stamps = bookmarks[index].stamps.filter { BookmarkField(rawValue: $0.key) == nil }
                for field in BookmarkField.allCases { stamps[field.rawValue] = stamp }
                bookmarks[index].stamps = stamps
                patch.bookmarks[id] = .added
                changes.saved.insert(.bookmark(id))
            }
        }
        for (id, old) in oldBookmarks where !presentBookmarks.contains(id) {
            _ = nextStamp()
            patch.bookmarks[id] = .removed(old)
            changes.deleted.insert(.bookmark(id))
        }

        let oldFolders = Dictionary(before.folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var presentFolders = Set<String>()
        for index in folders.indices {
            let id = folders[index].id
            guard presentFolders.insert(id).inserted else { continue }
            if let old = oldFolders[id] {
                let fields = folders[index].changedFields(comparedTo: old)
                var stamps = old.stamps
                if !fields.isEmpty {
                    let stamp = nextStamp()
                    for field in fields { stamps[field.rawValue] = stamp }
                    patch.folders[id] = .modified(old, fields)
                    changes.saved.insert(.folder(id))
                }
                folders[index].stamps = stamps
            } else {
                let stamp = nextStamp()
                var stamps = folders[index].stamps.filter { FolderField(rawValue: $0.key) == nil }
                for field in FolderField.allCases { stamps[field.rawValue] = stamp }
                folders[index].stamps = stamps
                patch.folders[id] = .added
                changes.saved.insert(.folder(id))
            }
        }
        for (id, old) in oldFolders where !presentFolders.contains(id) {
            _ = nextStamp()
            patch.folders[id] = .removed(old)
            changes.deleted.insert(.folder(id))
        }
        changes.stamp = stamp
        return (patch, changes)
    }

    /// 撤销时只回退这一步改过的字段和条目，不影响之后从其他设备同步来的修改。
    /// 撤销本身也经过 `mutate`，所以会自动登记重做。
    private func registerUndo(of patch: LibraryPatch, actionName: String, undoManager: UndoManager) {
        undoManager.registerUndo(withTarget: self) { store in
            store.mutate(actionName, undoManager: undoManager, animatedCount: patch.recordCount) { store.revert(patch) }
        }
        undoManager.setActionName(actionName)
    }

    private func revert(_ patch: LibraryPatch) {
        for (id, change) in patch.folders {
            switch change {
            case .added:
                folders.removeAll { $0.id == id }
            case .removed(let old):
                if !folders.contains(where: { $0.id == id }) { folders.append(old) }
            case .modified(let old, let fields):
                if let index = folders.firstIndex(where: { $0.id == id }) {
                    for field in fields { folders[index].copyValue(of: field, from: old) }
                }
            }
        }
        for (id, change) in patch.bookmarks {
            switch change {
            case .added:
                bookmarks.removeAll { $0.id == id }
            case .removed(let old):
                if !bookmarks.contains(where: { $0.id == id }) { bookmarks.append(old) }
            case .modified(let old, let fields):
                if let index = bookmarks.firstIndex(where: { $0.id == id }) {
                    for field in fields { bookmarks[index].copyValue(of: field, from: old) }
                }
            }
        }
    }

    // MARK: - 打开记录

    /// 记录打开次数。不计入撤销；只改本机的打开记录。
    func recordOpen(_ id: String) {
        guard bookmarks.contains(where: { $0.id == id }) else { return }
        var entry = usage[device.id]?[id] ?? UsageEntry(count: 0, lastOpenedAt: nil)
        entry.count += 1
        entry.lastOpenedAt = Date()
        usage[device.id, default: [:]][id] = entry
        refreshUsageTotals(for: [id])
        scheduleSave()
        onUsageChange?()
    }

    /// 本机的全部打开记录，用于上传。包括已删除书签的记录：书签被撤销删除或在其他设备恢复后，
    /// 各设备算出的打开次数仍然一致。
    var localUsage: [String: UsageEntry] {
        usage[device.id] ?? [:]
    }

    /// 没有任何设备记录、但书签本身带着打开次数（旧数据、导入、恢复）时，算作本机的记录。
    private func adoptLegacyUsage() {
        var recorded = Set<String>()
        for entries in usage.values { recorded.formUnion(entries.keys) }
        for bookmark in bookmarks where !recorded.contains(bookmark.id) && (bookmark.openCount > 0 || bookmark.lastOpenedAt != nil) {
            usage[device.id, default: [:]][bookmark.id] = UsageEntry(count: bookmark.openCount, lastOpenedAt: bookmark.lastOpenedAt)
        }
    }

    private func refreshUsageTotals(for ids: Set<String>? = nil) {
        for index in bookmarks.indices {
            let id = bookmarks[index].id
            if let ids, !ids.contains(id) { continue }
            var count = 0
            var last: Date?
            for entries in usage.values {
                guard let entry = entries[id] else { continue }
                count += entry.count
                if let opened = entry.lastOpenedAt, last.map({ opened > $0 }) ?? true { last = opened }
            }
            if bookmarks[index].openCount != count { bookmarks[index].openCount = count }
            if bookmarks[index].lastOpenedAt != last { bookmarks[index].lastOpenedAt = last }
        }
    }

    // MARK: - 书签

    @discardableResult
    func addBookmark(_ draft: BookmarkDraft, undoManager: UndoManager? = nil) -> Bookmark {
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let bookmark = Bookmark(
            title: title.isEmpty ? URLHelpers.displayHost(of: draft.url) : title,
            url: draft.url,
            notes: draft.notes,
            folderID: validFolderID(draft.folderID)
        )
        mutate("添加书签", undoManager: undoManager, animatedCount: 1) { bookmarks.append(bookmark) }
        return bookmark
    }

    func updateBookmark(
        id: String,
        actionName: String = "编辑书签",
        undoManager: UndoManager? = nil,
        _ change: (inout Bookmark) -> Void
    ) {
        guard let index = bookmarks.firstIndex(where: { $0.id == id }) else { return }
        var updated = bookmarks[index]
        change(&updated)
        // 只在这次修改了文件夹时检查有效性：书签所在的文件夹可能还没从其他设备同步过来。
        if updated.folderID != bookmarks[index].folderID {
            updated.folderID = validFolderID(updated.folderID)
        }
        guard updated != bookmarks[index] else { return }
        // 换文件夹、加减星标会让这一行进出当前列表，带动画；改文字不加。
        let movesRow = updated.folderID != bookmarks[index].folderID || updated.starred != bookmarks[index].starred
        updated.updatedAt = Date()
        mutate(actionName, undoManager: undoManager, animatedCount: movesRow ? 1 : nil) { bookmarks[index] = updated }
    }

    func deleteBookmarks(_ ids: Set<String>, undoManager: UndoManager? = nil) {
        let count = bookmarks.count(where: { ids.contains($0.id) })
        guard count > 0 else { return }
        mutate(count == 1 ? "删除书签" : "删除 \(count) 个书签", undoManager: undoManager, animatedCount: count) {
            bookmarks.removeAll { ids.contains($0.id) }
        }
    }

    func moveBookmarks(_ ids: Set<String>, to folderID: String?, undoManager: UndoManager? = nil) {
        let target = validFolderID(folderID)
        let indices = bookmarks.indices.filter { ids.contains(bookmarks[$0].id) && bookmarks[$0].folderID != target }
        guard !indices.isEmpty else { return }
        let now = Date()
        mutate("移动书签", undoManager: undoManager, animatedCount: indices.count) {
            for index in indices {
                bookmarks[index].folderID = target
                bookmarks[index].updatedAt = now
            }
        }
    }

    func setStarred(_ ids: Set<String>, _ starred: Bool, undoManager: UndoManager? = nil) {
        let indices = bookmarks.indices.filter { ids.contains(bookmarks[$0].id) && bookmarks[$0].starred != starred }
        guard !indices.isEmpty else { return }
        mutate(starred ? "加星标" : "取消星标", undoManager: undoManager, animatedCount: indices.count) {
            for index in indices { bookmarks[index].starred = starred }
        }
    }

    func bookmark(id: String) -> Bookmark? {
        bookmarks.first { $0.id == id }
    }

    func existingBookmark(forURL url: String) -> Bookmark? {
        let key = URLHelpers.comparableKey(url)
        guard !key.isEmpty else { return nil }
        return bookmarks.first { URLHelpers.comparableKey($0.url) == key }
    }

    var unfiledBookmarks: [Bookmark] {
        let ids = Set(folders.map(\.id))
        return bookmarks.filter { bookmark in
            guard let folderID = bookmark.folderID else { return true }
            return !ids.contains(folderID)
        }
    }

    func bookmarkCount(inFolder id: String) -> Int {
        bookmarks.count(where: { $0.folderID == id })
    }

    /// 「最近添加」包含多少天内添加的书签。
    static let recentDays = 30

    var starredBookmarks: [Bookmark] { bookmarks.filter(\.starred) }

    /// 侧边栏某一项对应的书签。文件夹默认只含直接放在里面的书签。
    func bookmarks(for item: SidebarItem?, includingSubfolders: Bool = false, now: Date = Date()) -> [Bookmark] {
        switch item ?? .all {
        case .all:
            return bookmarks
        case .starred:
            return starredBookmarks
        case .recent:
            let cutoff = now.addingTimeInterval(-Double(Self.recentDays) * 86_400)
            return bookmarks.filter { $0.createdAt >= cutoff }
        case .frequent:
            return FrequentRanking.top(bookmarks, now: now)
        case .unfiled:
            return unfiledBookmarks
        case .folder(let id):
            if includingSubfolders {
                let ids = descendantFolderIDs(of: id).union([id])
                return bookmarks.filter { $0.folderID.map(ids.contains) ?? false }
            }
            return bookmarks.filter { $0.folderID == id }
        }
    }

    // MARK: - 文件夹

    /// 新建的文件夹排在同级末尾。
    @discardableResult
    func addFolder(name: String, parentID: String?, undoManager: UndoManager? = nil) -> BookmarkFolder {
        let parent = validFolderID(parentID)
        let siblings = childFolders(of: parent).map(\.id)
        let folder = BookmarkFolder(name: name, parentID: parent, position: siblings.count)
        mutate("新建文件夹", undoManager: undoManager, animatedCount: 1) {
            assignPositions(siblings)
            folders.append(folder)
        }
        return folder
    }

    func uniqueFolderName(_ base: String, parentID: String?) -> String {
        let siblings = Set(childFolders(of: parentID).map(\.name))
        guard siblings.contains(base) else { return base }
        var index = 2
        while siblings.contains("\(base) \(index)") { index += 1 }
        return "\(base) \(index)"
    }

    func renameFolder(id: String, to name: String, undoManager: UndoManager? = nil) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = folders.firstIndex(where: { $0.id == id }), folders[index].name != trimmed else { return }
        mutate("重命名文件夹", undoManager: undoManager, animatedCount: 1) { folders[index].name = trimmed }
    }

    /// 文件夹的图标和颜色。nil 表示默认图标 / 跟随强调色。
    func setFolderAppearance(id: String, symbol: String?, color: String?, undoManager: UndoManager? = nil) {
        guard let index = folders.firstIndex(where: { $0.id == id }),
              folders[index].symbol != symbol || folders[index].color != color
        else { return }
        mutate("更改文件夹图标", undoManager: undoManager, animatedCount: 1) {
            folders[index].symbol = symbol
            folders[index].color = color
        }
    }

    /// 把文件夹移到 `parentID`（nil 为顶层）里、排在 `beforeID` 前面；`beforeID` 为 nil 或不在那一级时排在末尾。
    /// 拒绝移到自身或自己的子孙里。位置和父文件夹都没变时不算修改，返回 false。
    /// 移动后，原来所在的一级和新放进的一级都重新编号（0、1、2……），编号没变的文件夹不记修改。
    @discardableResult
    func moveFolder(id: String, to parentID: String?, before beforeID: String? = nil, undoManager: UndoManager? = nil) -> Bool {
        guard let plan = planFolderMove(id: id, to: parentID, before: beforeID) else { return false }
        mutate("移动文件夹", undoManager: undoManager, animatedCount: 1) {
            folders[plan.index].parentID = plan.target
            assignPositions(plan.order)
            assignPositions(plan.remaining)
        }
        return true
    }

    /// 这样移动是否允许、并且真的会有变化（拖动时用来决定显不显示落点）。
    func canMoveFolder(id: String, to parentID: String?, before beforeID: String? = nil) -> Bool {
        planFolderMove(id: id, to: parentID, before: beforeID) != nil
    }

    private struct FolderMovePlan {
        var index: Int
        var target: String?
        /// 新放进的那一级移动后的顺序。
        var order: [String]
        /// 原来那一级剩下的文件夹（换了一级时才有）。
        var remaining: [String]
    }

    private func planFolderMove(id: String, to parentID: String?, before beforeID: String?) -> FolderMovePlan? {
        let target = validFolderID(parentID)
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return nil }
        if let target, target == id || descendantFolderIDs(of: id).contains(target) { return nil }
        let source = effectiveParentID(of: folders[index])
        let current = childFolders(of: target).map(\.id)
        var order = current.filter { $0 != id }
        let insertAt = beforeID.flatMap { order.firstIndex(of: $0) } ?? order.count
        order.insert(id, at: insertAt)
        guard folders[index].parentID != target || order != current else { return nil }
        let remaining = source == target ? [] : childFolders(of: source).map(\.id).filter { $0 != id }
        return FolderMovePlan(index: index, target: target, order: order, remaining: remaining)
    }

    /// 在同级里上移（-1）或下移（+1）一位。已经在最前 / 最后时返回 false。
    @discardableResult
    func moveFolderWithinSiblings(id: String, by offset: Int, undoManager: UndoManager? = nil) -> Bool {
        guard let folder = folder(id: id), offset == -1 || offset == 1 else { return false }
        let parent = effectiveParentID(of: folder)
        let order = childFolders(of: parent).map(\.id)
        guard let index = order.firstIndex(of: id) else { return false }
        let newIndex = index + offset
        guard order.indices.contains(newIndex) else { return false }
        // 上移：排到前一个前面；下移：排到后一个的后面，即再后一个的前面（没有就是末尾）。
        let before = offset < 0 ? order[newIndex] : (newIndex + 1 < order.count ? order[newIndex + 1] : nil)
        return moveFolder(id: id, to: parent, before: before, undoManager: undoManager)
    }

    /// 所有文件夹在各自那一级里按名称重新编号。
    func sortAllFoldersByName(undoManager: UndoManager? = nil) {
        let ids = Set(folders.map(\.id))
        var groups: [String?: [BookmarkFolder]] = [:]
        for folder in folders { groups[effectiveParentID(of: folder, validIDs: ids), default: []].append(folder) }
        let orders = groups.values.map { group in
            group.sorted { a, b in
                let byName = a.name.localizedStandardCompare(b.name)
                return byName == .orderedSame ? a.id < b.id : byName == .orderedAscending
            }.map(\.id)
        }
        mutate("按名称排列文件夹", undoManager: undoManager, animatedCount: folders.count) {
            for order in orders { assignPositions(order) }
        }
    }

    /// 按给定顺序把这些文件夹编号为 0、1、2……；编号没变的不动（不记修改）。
    private func assignPositions(_ order: [String]) {
        for (position, id) in order.enumerated() {
            guard let index = folders.firstIndex(where: { $0.id == id }), folders[index].position != position else { continue }
            folders[index].position = position
        }
    }

    /// keepContents 为 true 时，子文件夹和书签移到上一级；否则一并删除。
    func deleteFolder(id: String, keepContents: Bool, undoManager: UndoManager? = nil) {
        guard let folder = self.folder(id: id) else { return }
        let removedIDs = keepContents ? [id] : descendantFolderIDs(of: id).union([id])
        let affected = removedIDs.count + bookmarks.count(where: { $0.folderID.map(removedIDs.contains) ?? false })
        let now = Date()
        // 保留内容时，子文件夹放到被删文件夹原来的位置上，保持原来的先后顺序。
        let parent = effectiveParentID(of: folder)
        let mergedOrder = childFolders(of: parent).map(\.id).flatMap { sibling in
            sibling == id ? childFolders(of: id).map(\.id) : [sibling]
        }
        mutate("删除文件夹", undoManager: undoManager, animatedCount: affected) {
            if keepContents {
                for index in folders.indices where folders[index].parentID == id {
                    folders[index].parentID = folder.parentID
                }
                assignPositions(mergedOrder)
                for index in bookmarks.indices where bookmarks[index].folderID == id {
                    bookmarks[index].folderID = folder.parentID
                    bookmarks[index].updatedAt = now
                }
            } else {
                bookmarks.removeAll { $0.folderID.map(removedIDs.contains) ?? false }
            }
            folders.removeAll { removedIDs.contains($0.id) }
        }
    }

    func folder(id: String?) -> BookmarkFolder? {
        guard let id else { return nil }
        return folders.first { $0.id == id }
    }

    func validFolderID(_ id: String?) -> String? {
        folder(id: id) != nil ? id : nil
    }

    /// 父文件夹无效（不存在或指向自身）的文件夹视为顶层。
    private func effectiveParentID(of folder: BookmarkFolder, validIDs: Set<String>) -> String? {
        guard let parent = folder.parentID, parent != folder.id, validIDs.contains(parent) else { return nil }
        return parent
    }

    func effectiveParentID(of folder: BookmarkFolder) -> String? {
        guard let parent = folder.parentID, parent != folder.id, self.folder(id: parent) != nil else { return nil }
        return parent
    }

    /// 某一级的子文件夹，按显示顺序（`BookmarkFolder.displayOrder`）。
    func childFolders(of parentID: String?) -> [BookmarkFolder] {
        let ids = Set(folders.map(\.id))
        return folders
            .filter { effectiveParentID(of: $0, validIDs: ids) == parentID }
            .sorted(by: BookmarkFolder.displayOrder)
    }

    func folderTree() -> [FolderNode] {
        let ids = Set(folders.map(\.id))
        var children: [String?: [BookmarkFolder]] = [:]
        for folder in folders {
            children[effectiveParentID(of: folder, validIDs: ids), default: []].append(folder)
        }
        var visited = Set<String>()
        func build(_ parent: String?) -> [FolderNode] {
            (children[parent] ?? [])
                .sorted(by: BookmarkFolder.displayOrder)
                .compactMap { folder in
                    guard visited.insert(folder.id).inserted else { return nil }
                    return FolderNode(folder: folder, children: build(folder.id))
                }
        }
        var roots = build(nil)
        // 数据里如果有循环引用（A→B→A），这些文件夹不会出现在树里，把它们挂到顶层。
        for folder in folders where !visited.contains(folder.id) {
            visited.insert(folder.id)
            roots.append(FolderNode(folder: folder, children: build(folder.id)))
        }
        return roots
    }

    func flattenedFolders() -> [FolderEntry] {
        var result: [FolderEntry] = []
        func walk(_ nodes: [FolderNode], depth: Int) {
            for node in nodes {
                result.append(FolderEntry(folder: node.folder, depth: depth))
                walk(node.children, depth: depth + 1)
            }
        }
        walk(folderTree(), depth: 0)
        return result
    }

    func descendantFolderIDs(of id: String) -> Set<String> {
        var result = Set<String>()
        var queue = [id]
        while let current = queue.popLast() {
            for folder in folders where folder.parentID == current && folder.id != id && !result.contains(folder.id) {
                result.insert(folder.id)
                queue.append(folder.id)
            }
        }
        return result
    }

    func ancestorFolderIDs(of id: String) -> [String] {
        var result: [String] = []
        var current = self.folder(id: id)?.parentID
        while let parent = current, !result.contains(parent), parent != id, let folder = self.folder(id: parent) {
            result.append(parent)
            current = folder.parentID
        }
        return result
    }

    /// 「开发 › 前端」
    func folderPath(_ id: String?) -> String {
        guard let id, let folder = self.folder(id: id) else { return "" }
        let names = ancestorFolderIDs(of: id).reversed().compactMap { self.folder(id: $0)?.name }
        return (names + [folder.name]).joined(separator: " › ")
    }

    // MARK: - 搜索

    func search(_ query: String, in candidates: [Bookmark]? = nil) -> [(bookmark: Bookmark, score: Double)] {
        let tokens = FuzzyMatcher.tokens(of: query)
        let pool = candidates ?? bookmarks
        guard !tokens.isEmpty else { return pool.map { ($0, 0) } }

        let folderNames = Dictionary(folders.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let now = Date()
        var results: [(bookmark: Bookmark, score: Double)] = []
        for bookmark in pool {
            let keys = searchKeys(for: bookmark, folderName: bookmark.folderID.flatMap { folderNames[$0] } ?? "")
            var total = 0.0
            var matchedAll = true
            for token in tokens {
                guard let score = keys.score(token: token) else {
                    matchedAll = false
                    break
                }
                total += score
            }
            guard matchedAll else { continue }
            var score = total / Double(tokens.count)
            score += min(Double(bookmark.openCount), 30) * 0.8
            if let opened = bookmark.lastOpenedAt, now.timeIntervalSince(opened) < 7 * 86_400 { score += 6 }
            results.append((bookmark, score))
        }
        return results.sorted { $0.score > $1.score }
    }

    private func searchKeys(for bookmark: Bookmark, folderName: String) -> BookmarkSearchKeys {
        let fingerprint = [bookmark.title, bookmark.url, bookmark.notes, folderName].joined(separator: "\u{1}")
        if let cached = searchCache[bookmark.id], cached.fingerprint == fingerprint {
            return cached
        }
        let keys = BookmarkSearchKeys(fingerprint: fingerprint, bookmark: bookmark, folderName: folderName)
        searchCache[bookmark.id] = keys
        return keys
    }

    // MARK: - 批量操作（导入、同步）

    /// 导入：保留文件夹结构，同名同级文件夹合并，跳过已存在的网址。
    @discardableResult
    func merge(_ imported: ImportedLibrary, undoManager: UndoManager? = nil) -> ImportSummary {
        var summary = ImportSummary()
        var newFolders = folders
        var newBookmarks = bookmarks
        var folderMap: [String: String] = [:]
        let localFolderIDs = Set(folders.map(\.id))

        for folder in Self.parentsFirst(imported.folders) {
            let parent = folder.parentID.flatMap { folderMap[$0] }
            if localFolderIDs.contains(folder.id) {
                folderMap[folder.id] = folder.id
                continue
            }
            if let match = newFolders.first(where: { $0.name == folder.name && $0.parentID == parent }) {
                folderMap[folder.id] = match.id
                continue
            }
            var copy = folder
            copy.parentID = parent
            if newFolders.contains(where: { $0.id == copy.id }) {
                copy.id = BookmarkFolder.makeID()
            }
            newFolders.append(copy)
            folderMap[folder.id] = copy.id
            summary.addedFolders += 1
        }

        var seenIDs = Set(newBookmarks.map(\.id))
        var seenURLs = Set(newBookmarks.map { URLHelpers.comparableKey($0.url) })
        for bookmark in imported.bookmarks {
            let key = URLHelpers.comparableKey(bookmark.url)
            guard !key.isEmpty else { continue }
            if seenIDs.contains(bookmark.id) || seenURLs.contains(key) {
                summary.skippedDuplicates += 1
                continue
            }
            var copy = bookmark
            copy.folderID = bookmark.folderID.flatMap { folderMap[$0] }
            newBookmarks.append(copy)
            seenIDs.insert(copy.id)
            seenURLs.insert(key)
            summary.addedBookmarks += 1
        }

        if summary.addedBookmarks > 0 || summary.addedFolders > 0 {
            mutate("导入书签", undoManager: undoManager) {
                folders = newFolders
                bookmarks = newBookmarks
            }
            adoptLegacyUsage()
            refreshUsageTotals()
        }
        return summary
    }

    /// 用另一份数据（备份）整体替换本地。差异会作为本机的新修改同步到其他设备。
    func replaceLibrary(with library: ImportedLibrary, actionName: String = "恢复备份", undoManager: UndoManager? = nil) {
        var seenBookmarks = Set<String>()
        var seenFolders = Set<String>()
        mutate(actionName, undoManager: undoManager) {
            folders = library.folders.filter { seenFolders.insert($0.id).inserted }
            bookmarks = library.bookmarks.filter { seenBookmarks.insert($0.id).inserted }
        }
        adoptLegacyUsage()
        refreshUsageTotals()
        if loadError != nil { loadError = nil }
        saveNow()
    }

    // MARK: - 同步

    /// 当前所有书签和文件夹的引用。
    var allRecordRefs: [RecordRef] {
        bookmarks.map { .bookmark($0.id) } + folders.map { .folder($0.id) }
    }

    func contains(_ ref: RecordRef) -> Bool {
        switch ref.kind {
        case .bookmark: bookmarks.contains { $0.id == ref.id }
        case .folder: folders.contains { $0.id == ref.id }
        case .device: false
        }
    }

    /// 应用云端的修改：按字段合并，不记撤销、不打新时间戳。
    /// 返回本机有更新字段、需要再上传的记录。
    @discardableResult
    func applyRemote(bookmarks incomingBookmarks: [Bookmark], folders incomingFolders: [BookmarkFolder]) -> Set<RecordRef> {
        guard !incomingBookmarks.isEmpty || !incomingFolders.isEmpty else { return [] }
        var needsUpload = Set<RecordRef>()
        var changed = false

        var newFolders = folders
        var folderIndex = Dictionary(newFolders.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        for remote in incomingFolders {
            remote.stamps.values.forEach { clock.observe($0) }
            let existing = folderIndex[remote.id]
            let outcome = FieldMerge.merge(local: existing.map { newFolders[$0] }, remote: remote)
            if outcome.localHasNewer { needsUpload.insert(.folder(remote.id)) }
            guard outcome.changed else { continue }
            changed = true
            if let existing {
                newFolders[existing] = outcome.merged
            } else {
                folderIndex[remote.id] = newFolders.count
                newFolders.append(outcome.merged)
            }
        }

        var newBookmarks = bookmarks
        var bookmarkIndex = Dictionary(newBookmarks.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        var touched = Set<String>()
        for remote in incomingBookmarks {
            remote.stamps.values.forEach { clock.observe($0) }
            let existing = bookmarkIndex[remote.id]
            let outcome = FieldMerge.merge(local: existing.map { newBookmarks[$0] }, remote: remote)
            if outcome.localHasNewer { needsUpload.insert(.bookmark(remote.id)) }
            guard outcome.changed else { continue }
            changed = true
            touched.insert(remote.id)
            if let existing {
                newBookmarks[existing] = outcome.merged
            } else {
                var inserted = outcome.merged
                inserted.openCount = 0
                inserted.lastOpenedAt = nil
                bookmarkIndex[remote.id] = newBookmarks.count
                newBookmarks.append(inserted)
            }
        }

        guard changed else { return needsUpload }
        folders = newFolders
        bookmarks = newBookmarks
        refreshUsageTotals(for: touched)
        saveNow()
        return needsUpload
    }

    /// 应用云端的删除。不级联：文件夹被删后，里面的书签显示在「未分类」，子文件夹显示在顶层。
    @discardableResult
    func applyRemoteDeletions(_ refs: [RecordRef]) -> Int {
        let bookmarkIDs = Set(refs.filter { $0.kind == .bookmark }.map(\.id))
        let folderIDs = Set(refs.filter { $0.kind == .folder }.map(\.id))
        let before = bookmarks.count + folders.count
        if !bookmarkIDs.isEmpty, bookmarks.contains(where: { bookmarkIDs.contains($0.id) }) {
            bookmarks.removeAll { bookmarkIDs.contains($0.id) }
        }
        if !folderIDs.isEmpty, folders.contains(where: { folderIDs.contains($0.id) }) {
            folders.removeAll { folderIDs.contains($0.id) }
        }
        let removed = before - (bookmarks.count + folders.count)
        if removed > 0 { saveNow() }
        return removed
    }

    /// 其他设备的打开记录（整份替换）。
    func applyRemoteUsage(deviceID: String, entries: [String: UsageEntry]) {
        guard deviceID != device.id, usage[deviceID] != entries else { return }
        let affected = Set(entries.keys).union(usage[deviceID].map { Set($0.keys) } ?? [])
        usage[deviceID] = entries
        refreshUsageTotals(for: affected)
        scheduleSave()
    }

    /// 云端存着的本机打开记录（例如重装之后）：逐条取较大的值。
    /// 返回本机是否有云端没有的记录（需要上传本机的设备记录）。
    func mergeOwnRemoteUsage(_ entries: [String: UsageEntry]) -> Bool {
        var local = usage[device.id] ?? [:]
        var changedIDs = Set<String>()
        for (id, remote) in entries {
            let current = local[id]
            let merged = UsageEntry(
                count: max(current?.count ?? 0, remote.count),
                lastOpenedAt: [current?.lastOpenedAt, remote.lastOpenedAt].compactMap { $0 }.max()
            )
            if merged != current {
                local[id] = merged
                changedIDs.insert(id)
            }
        }
        if !changedIDs.isEmpty {
            usage[device.id] = local
            refreshUsageTotals(for: changedIDs)
            scheduleSave()
        }
        return localUsage.contains { id, entry in entries[id] != entry }
    }

    func removeUsage(deviceID: String) {
        guard deviceID != device.id, let removed = usage.removeValue(forKey: deviceID) else { return }
        refreshUsageTotals(for: Set(removed.keys))
        scheduleSave()
    }

    /// 第一次在这个 iCloud 账户下同步：云端数据已合并进本地之后，处理本机独有的重复项。
    /// - 名称和上级都相同的文件夹合并为云端那一个；
    /// - 网址相同的书签只保留云端那一条，本机的备注、打开记录补进去。
    /// 返回合并掉的书签数和文件夹数。
    @discardableResult
    func reconcileForFirstSync(serverRefs: Set<RecordRef>) -> (bookmarks: Int, folders: Int) {
        let serverFolders = folders.filter { serverRefs.contains(.folder($0.id)) }
        var folderMap: [String: String] = [:]
        for folder in Self.parentsFirst(folders) where !serverRefs.contains(.folder(folder.id)) {
            let parent = folder.parentID.map { folderMap[$0] ?? $0 }
            if let match = serverFolders.first(where: { $0.name == folder.name && $0.parentID == parent }) {
                folderMap[folder.id] = match.id
            }
        }

        var serverByURL: [String: String] = [:]
        for bookmark in bookmarks where serverRefs.contains(.bookmark(bookmark.id)) {
            let key = URLHelpers.comparableKey(bookmark.url)
            if !key.isEmpty, serverByURL[key] == nil { serverByURL[key] = bookmark.id }
        }
        var bookmarkMap: [String: String] = [:]
        for bookmark in bookmarks where !serverRefs.contains(.bookmark(bookmark.id)) {
            let key = URLHelpers.comparableKey(bookmark.url)
            if !key.isEmpty, let match = serverByURL[key] { bookmarkMap[bookmark.id] = match }
        }
        guard !folderMap.isEmpty || !bookmarkMap.isEmpty else { return (0, 0) }

        mutate("合并 iCloud 数据", undoManager: nil) {
            for index in folders.indices {
                if let parent = folders[index].parentID, let mapped = folderMap[parent] {
                    folders[index].parentID = mapped
                }
            }
            for index in bookmarks.indices {
                if let folder = bookmarks[index].folderID, let mapped = folderMap[folder] {
                    bookmarks[index].folderID = mapped
                }
            }
            folders.removeAll { folderMap[$0.id] != nil }

            for (localID, serverID) in bookmarkMap {
                guard let local = bookmarks.first(where: { $0.id == localID }),
                      let serverIndex = bookmarks.firstIndex(where: { $0.id == serverID })
                else { continue }
                if bookmarks[serverIndex].notes.isEmpty, !local.notes.isEmpty {
                    bookmarks[serverIndex].notes = local.notes
                }
            }
            bookmarks.removeAll { bookmarkMap[$0.id] != nil }
        }

        // 本机的打开记录挪到保留下来的那条书签上。
        var own = usage[device.id] ?? [:]
        for (localID, serverID) in bookmarkMap {
            guard let moved = own.removeValue(forKey: localID) else { continue }
            let existing = own[serverID]
            own[serverID] = UsageEntry(
                count: (existing?.count ?? 0) + moved.count,
                lastOpenedAt: [existing?.lastOpenedAt, moved.lastOpenedAt].compactMap { $0 }.max()
            )
        }
        usage[device.id] = own
        refreshUsageTotals()
        saveNow()
        onUsageChange?()
        return (bookmarkMap.count, folderMap.count)
    }

    var currentLibrary: ImportedLibrary {
        ImportedLibrary(folders: folders, bookmarks: bookmarks)
    }

    /// 父文件夹排在子文件夹前面，保证导入时父级先建好。
    private static func parentsFirst(_ folders: [BookmarkFolder]) -> [BookmarkFolder] {
        let ids = Set(folders.map(\.id))
        var placed = Set<String>()
        var result: [BookmarkFolder] = []
        var remaining = folders
        while !remaining.isEmpty {
            let ready = remaining.filter { folder in
                guard let parent = folder.parentID, ids.contains(parent), parent != folder.id else { return true }
                return placed.contains(parent)
            }
            if ready.isEmpty {
                // 循环引用：剩下的直接放到顶层。
                result.append(contentsOf: remaining.map { var f = $0; f.parentID = nil; return f })
                break
            }
            for folder in ready { placed.insert(folder.id) }
            result.append(contentsOf: ready)
            remaining.removeAll { placed.contains($0.id) }
        }
        return result
    }
}

/// 单条书签的搜索键缓存（拼音转换比较耗时，只在内容变化时重算）。
nonisolated struct BookmarkSearchKeys: Sendable {
    let fingerprint: String
    let title: TextKeys
    let host: String
    let url: String
    let notes: String
    let folder: TextKeys

    init(fingerprint: String, bookmark: Bookmark, folderName: String) {
        self.fingerprint = fingerprint
        title = TextKeys(bookmark.displayTitle)
        host = bookmark.displayHost.lowercased()
        url = bookmark.url.lowercased()
        notes = bookmark.notes.lowercased()
        folder = folderName.isEmpty ? .empty : TextKeys(folderName)
    }

    func score(token: String) -> Double? {
        var best = FuzzyMatcher.score(token: token, in: title)
        func consider(_ value: Double) { best = max(best ?? 0, value) }
        if host.hasPrefix(token) {
            consider(75)
        } else if host.contains(token) {
            consider(50)
        }
        if url.contains(token) { consider(30) }
        if !notes.isEmpty, notes.contains(token) { consider(25) }
        if let folderScore = FuzzyMatcher.score(token: token, in: folder) { consider(folderScore * 0.35) }
        return best
    }
}
