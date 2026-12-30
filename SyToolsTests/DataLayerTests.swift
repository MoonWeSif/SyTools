import Foundation
import SwiftUI
import Testing
@testable import SyTools

/// 测试用的临时目录和书签库。
struct TestLibrary {
    let directory: URL
    let device: DeviceIdentity

    init(device: String = "dA") {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyToolsTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.device = DeviceIdentity(id: device, name: "Mac \(device)")
    }

    var fileURL: URL { directory.appendingPathComponent("bookmarks.json") }

    func makeStore() -> BookmarkStore {
        BookmarkStore(fileURL: fileURL, device: device)
    }
}

@Suite("时钟和时间戳")
struct ClockTests {
    @Test func stampRoundTripAndOrdering() throws {
        let stamp = SyncStamp(millis: 1_700_000_000_123, counter: 4, node: "d-with-dash")
        #expect(SyncStamp(string: stamp.description) == stamp)
        let data = try JSONEncoder().encode(stamp)
        #expect(try JSONDecoder().decode(SyncStamp.self, from: data) == stamp)

        #expect(SyncStamp(millis: 1, counter: 9, node: "z") < SyncStamp(millis: 2, counter: 0, node: "a"))
        #expect(SyncStamp(millis: 2, counter: 0, node: "z") < SyncStamp(millis: 2, counter: 1, node: "a"))
        #expect(SyncStamp(millis: 2, counter: 1, node: "a") < SyncStamp(millis: 2, counter: 1, node: "b"))
    }

    @Test func tickIsMonotonicWhenWallClockGoesBackwards() {
        var clock = HybridClock()
        let now = Date()
        let first = clock.tick(node: "a", now: now)
        let second = clock.tick(node: "a", now: now.addingTimeInterval(-600))
        #expect(second > first)
    }

    @Test func editAfterSeeingRemoteChangeIsOrderedAfterIt() {
        // 本机时间慢了 10 分钟。
        var clock = HybridClock()
        let remote = SyncStamp(millis: Int64(Date().timeIntervalSince1970 * 1000) + 600_000, counter: 0, node: "fast")
        clock.observe(remote)
        let local = clock.tick(node: "slow", now: Date())
        #expect(local > remote)
    }
}

@Suite("记录修改")
struct ChangeRecordingTests {
    @Test func addStampsEveryFieldAndReportsSave() {
        let library = TestLibrary()
        let store = library.makeStore()
        var reported: [LocalChangeSet] = []
        store.onChange = { reported.append($0) }

        let bookmark = store.addBookmark(BookmarkDraft(title: "Swift", url: "https://swift.org"))
        let saved = store.bookmark(id: bookmark.id)!
        #expect(Set(saved.stamps.keys) == Set(BookmarkField.allCases.map(\.rawValue)))
        #expect(reported.last?.saved == [.bookmark(bookmark.id)])
    }

    @Test func editOnlyRestampsChangedFields() {
        let library = TestLibrary()
        let store = library.makeStore()
        let bookmark = store.addBookmark(BookmarkDraft(title: "Swift", url: "https://swift.org"))
        let before = store.bookmark(id: bookmark.id)!

        store.updateBookmark(id: bookmark.id) { $0.notes = "语言" }
        let after = store.bookmark(id: bookmark.id)!
        #expect(after.stamp(for: .notes)! > before.stamp(for: .notes)!)
        #expect(after.stamp(for: .title) == before.stamp(for: .title))
        #expect(after.stamp(for: .url) == before.stamp(for: .url))
    }

    @Test func deleteReportsDeletionWithStamp() {
        let library = TestLibrary()
        let store = library.makeStore()
        var reported: [LocalChangeSet] = []
        store.onChange = { reported.append($0) }
        let bookmark = store.addBookmark(BookmarkDraft(title: "A", url: "https://a.com"))
        let addStamp = store.bookmark(id: bookmark.id)!.latestStamp!

        store.deleteBookmarks([bookmark.id])
        let change = reported.last!
        #expect(change.deleted == [.bookmark(bookmark.id)])
        #expect(change.stamp! > addStamp)
    }

    @Test func editingTitleKeepsFolderThatHasNotSyncedYet() {
        let library = TestLibrary()
        let store = library.makeStore()
        // 书签所在的文件夹还没从其他设备同步过来。
        var remote = Bookmark(title: "A", url: "https://a.com", folderID: "folder_missing")
        remote.stamps = Dictionary(uniqueKeysWithValues: BookmarkField.allCases.map { ($0.rawValue, SyncStamp(millis: 1, node: "dB")) })
        store.applyRemote(bookmarks: [remote], folders: [])

        store.updateBookmark(id: remote.id) { $0.title = "B" }
        #expect(store.bookmark(id: remote.id)?.folderID == "folder_missing")
    }
}

@Suite("撤销")
struct UndoTests {
    @Test func undoOnlyRevertsItsOwnFields() {
        let library = TestLibrary()
        let store = library.makeStore()
        let undo = UndoManager()
        undo.groupsByEvent = false
        let bookmark = store.addBookmark(BookmarkDraft(title: "Old", url: "https://a.com"))

        undo.beginUndoGrouping()
        store.updateBookmark(id: bookmark.id, undoManager: undo) { $0.title = "New" }
        undo.endUndoGrouping()

        // 之后从另一台设备同步来了备注。
        var remote = store.bookmark(id: bookmark.id)!
        remote.notes = "来自另一台"
        remote.stamps[BookmarkField.notes.rawValue] = SyncStamp(millis: Int64.max / 2, node: "dB")
        store.applyRemote(bookmarks: [remote], folders: [])

        undo.undo()
        let current = store.bookmark(id: bookmark.id)!
        #expect(current.title == "Old")
        #expect(current.notes == "来自另一台")

        undo.redo()
        #expect(store.bookmark(id: bookmark.id)?.title == "New")
        #expect(store.bookmark(id: bookmark.id)?.notes == "来自另一台")
    }

    @Test func undoDeleteRestoresWithNewerStamps() {
        let library = TestLibrary()
        let store = library.makeStore()
        let undo = UndoManager()
        undo.groupsByEvent = false
        var reported: [LocalChangeSet] = []
        store.onChange = { reported.append($0) }
        let bookmark = store.addBookmark(BookmarkDraft(title: "A", url: "https://a.com"))

        undo.beginUndoGrouping()
        store.deleteBookmarks([bookmark.id], undoManager: undo)
        undo.endUndoGrouping()
        let deleteStamp = reported.last!.stamp!

        undo.undo()
        let restored = store.bookmark(id: bookmark.id)
        #expect(restored?.title == "A")
        #expect(restored!.latestStamp! > deleteStamp)
        #expect(reported.last?.saved.contains(.bookmark(bookmark.id)) == true)
    }

    @Test func undoFolderDeletionWithContentsRestoresEverything() {
        let library = TestLibrary()
        let store = library.makeStore()
        let undo = UndoManager()
        undo.groupsByEvent = false
        let folder = store.addFolder(name: "开发", parentID: nil)
        let child = store.addFolder(name: "前端", parentID: folder.id)
        let bookmark = store.addBookmark(BookmarkDraft(title: "A", url: "https://a.com", folderID: child.id))

        undo.beginUndoGrouping()
        store.deleteFolder(id: folder.id, keepContents: false, undoManager: undo)
        undo.endUndoGrouping()
        #expect(store.folders.isEmpty)
        #expect(store.bookmarks.isEmpty)

        undo.undo()
        #expect(Set(store.folders.map(\.id)) == [folder.id, child.id])
        #expect(store.bookmark(id: bookmark.id)?.folderID == child.id)
    }
}

@Suite("数据文件迁移")
struct MigrationTests {
    @Test func v1FileIsMigratedAndBackedUp() throws {
        let library = TestLibrary()
        let updated = Date(timeIntervalSince1970: 1_700_000_000)
        let v1 = """
        {
          "version": 1,
          "folders": [{"id": "folder_1", "name": "开发", "createdAt": "2023-11-14T22:13:20Z"}],
          "bookmarks": [
            {"id": "bookmark_1", "title": "Swift", "url": "https://swift.org", "notes": "", "folderID": "folder_1",
             "tags": [], "createdAt": "2023-11-14T22:13:20Z", "updatedAt": "2023-11-14T22:13:20Z", "openCount": 7,
             "lastOpenedAt": "2024-01-01T00:00:00Z"},
            {"id": "bookmark_1", "title": "重复", "url": "https://dup.com", "notes": "", "tags": [],
             "createdAt": "2023-11-14T22:13:20Z", "updatedAt": "2023-11-14T22:13:20Z", "openCount": 0}
          ]
        }
        """
        try Data(v1.utf8).write(to: library.fileURL)

        let store = library.makeStore()
        #expect(store.bookmarks.count == 1)
        let bookmark = try #require(store.bookmark(id: "bookmark_1"))
        #expect(bookmark.title == "Swift")
        #expect(bookmark.stamp(for: .title) == .legacy(updated))
        #expect(store.folders.first?.stamp(for: .name) == .legacy(updated))
        #expect(bookmark.openCount == 7)
        #expect(store.localUsage["bookmark_1"]?.count == 7)

        let saved = try BookmarkLibrary.decoder.decode(BookmarkLibrary.self, from: Data(contentsOf: library.fileURL))
        #expect(saved.version == BookmarkLibrary.currentVersion)
        let backups = try FileManager.default.contentsOfDirectory(atPath: library.directory.appendingPathComponent("Backups").path)
        #expect(backups.contains { $0.hasPrefix("before-v2-") })

        // 再次载入：数据不变，不会重复迁移。
        let reloaded = library.makeStore()
        #expect(reloaded.bookmarks == store.bookmarks)
        #expect(reloaded.folders == store.folders)
    }

    /// 用真实的 D 书签导出数据验证：迁移前后内容一致。文件不存在时跳过。
    @Test(.enabled(if: FileManager.default.fileExists(atPath: MigrationTests.realExportPath)))
    func realExportSurvivesMigration() throws {
        let imported = try BookmarkImporter.parse(fileURL: URL(fileURLWithPath: Self.realExportPath))
        let library = TestLibrary()
        // 构造一份 v1 文件：没有时间戳、没有打开记录。
        var v1Bookmarks = imported.bookmarks
        for index in v1Bookmarks.indices { v1Bookmarks[index].stamps = [:] }
        var v1Folders = imported.folders
        for index in v1Folders.indices { v1Folders[index].stamps = [:] }
        var v1 = BookmarkLibrary(folders: v1Folders, bookmarks: v1Bookmarks)
        v1.version = 1
        try BookmarkLibrary.encoder.encode(v1).write(to: library.fileURL)

        let store = library.makeStore()
        #expect(store.bookmarks.count == Set(imported.bookmarks.map(\.id)).count)
        #expect(store.folders.count == Set(imported.folders.map(\.id)).count)
        let original = Dictionary(imported.bookmarks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for bookmark in store.bookmarks {
            let source = try #require(original[bookmark.id])
            #expect(bookmark.title == source.title)
            #expect(bookmark.url == source.url)
            #expect(bookmark.notes == source.notes)
            #expect(bookmark.folderID == source.folderID)
            #expect(bookmark.openCount == source.openCount)
            #expect(bookmark.stamps.count == BookmarkField.original.count)
        }
    }

    nonisolated static let realExportPath = "/private/tmp/claude-501/s/318500817695/scratchpad/old-export.json"
}

@Suite("表单只写改过的字段")
struct DraftTests {
    @Test func applyChangesOnlyWritesEditedFields() {
        var bookmark = Bookmark(title: "远端改过的标题", url: "https://a.com", notes: "")
        let baseline = BookmarkDraft(title: "原标题", url: "https://a.com", notes: "")
        var draft = baseline
        draft.notes = "新备注"
        draft.applyChanges(since: baseline, to: &bookmark)
        #expect(bookmark.title == "远端改过的标题")
        #expect(bookmark.notes == "新备注")
    }

    @Test func emptyTitleAndInvalidURLAreIgnored() {
        var bookmark = Bookmark(title: "标题", url: "https://a.com")
        let baseline = BookmarkDraft(bookmark)
        var draft = baseline
        draft.title = "   "
        draft.url = "not a url ::"
        draft.applyChanges(since: baseline, to: &bookmark)
        #expect(bookmark.title == "标题")
        #expect(bookmark.url == "https://a.com")
    }

    @Test func rebaseKeepsFieldsBeingEdited() {
        let oldBase = BookmarkDraft(title: "A", url: "https://a.com", notes: "")
        var draft = oldBase
        draft.notes = "正在输入"
        let newBase = BookmarkDraft(title: "B", url: "https://a.com", notes: "远端备注")
        draft.rebase(from: oldBase, onto: newBase)
        #expect(draft.title == "B")
        #expect(draft.notes == "正在输入")
    }
}

@Suite("按字段合并")
struct FieldMergeTests {
    private func stamp(_ millis: Int64, _ node: String) -> SyncStamp { SyncStamp(millis: millis, node: node) }

    @Test func newerFieldsWinIndependently() {
        var local = Bookmark(id: "b", title: "本机标题", url: "https://a.com", notes: "本机备注")
        local.stamps = ["title": stamp(20, "a"), "url": stamp(1, "a"), "notes": stamp(5, "a"), "folderID": stamp(1, "a"), "tags": stamp(1, "a")]
        var remote = Bookmark(id: "b", title: "远端标题", url: "https://a.com", notes: "远端备注")
        remote.stamps = ["title": stamp(10, "b"), "url": stamp(1, "a"), "notes": stamp(30, "b"), "folderID": stamp(1, "a"), "tags": stamp(1, "a")]

        let outcome = FieldMerge.merge(local: local, remote: remote)
        #expect(outcome.merged.title == "本机标题")
        #expect(outcome.merged.notes == "远端备注")
        #expect(outcome.localHasNewer)
        #expect(outcome.changed)
    }

    @Test func mergeConvergesInAnyOrder() {
        var generator = SystemRandomNumberGenerator()
        let fields = BookmarkField.allCases
        for _ in 0..<300 {
            // 5 台设备各自对同一个书签做随机修改。
            var versions: [Bookmark] = []
            for device in 0..<5 {
                var version = Bookmark(id: "b", title: "t", url: "https://a.com")
                // 原有字段都有基础时间戳；新增字段（星标）没有，表示从未设置。
                version.stamps = Dictionary(uniqueKeysWithValues: BookmarkField.original.map { ($0.rawValue, stamp(0, "base")) })
                for field in fields where Bool.random(using: &generator) {
                    let value = "d\(device)-\(Int.random(in: 0..<3, using: &generator))"
                    switch field {
                    case .title: version.title = value
                    case .url: version.url = "https://\(value).com"
                    case .notes: version.notes = value
                    case .folderID: version.folderID = value
                    case .tags: version.tags = [value]
                    case .starred: version.starred = Bool.random(using: &generator)
                    }
                    // 时间戳有意制造相同的毫秒，检查平局处理。
                    version.stamps[field.rawValue] = stamp(Int64.random(in: 1...4, using: &generator), "d\(device)")
                }
                // 异常数据：没有时间戳却有非默认值。
                if version.stamps["starred"] == nil, Int.random(in: 0..<8, using: &generator) == 0 { version.starred = true }
                // 更新版本加的、这里不认识的字段：只有时间戳。
                if Bool.random(using: &generator) {
                    version.stamps["future"] = stamp(Int64.random(in: 1...4, using: &generator), "d\(device)")
                }
                versions.append(version)
            }
            var results: [Bookmark] = []
            for _ in 0..<6 {
                var merged: Bookmark?
                for version in versions.shuffled(using: &generator) {
                    merged = FieldMerge.merge(local: merged, remote: version).merged
                }
                // 幂等：再合并一次任意版本不改变结果。
                let again = FieldMerge.merge(local: merged, remote: versions.randomElement(using: &generator)!).merged
                #expect(again.changedFields(comparedTo: merged!).isEmpty)
                results.append(merged!)
            }
            for result in results.dropFirst() {
                #expect(result.changedFields(comparedTo: results[0]).isEmpty)
                #expect(result.stamps == results[0].stamps)
            }
        }
    }

    @Test func applyRemoteReportsLocalNewerAndKeepsUsage() {
        let library = TestLibrary()
        let store = library.makeStore()
        let bookmark = store.addBookmark(BookmarkDraft(title: "本机", url: "https://a.com"))
        store.recordOpen(bookmark.id)

        var remote = store.bookmark(id: bookmark.id)!
        remote.title = "旧的远端"
        remote.stamps["title"] = SyncStamp(millis: 1, node: "dB")
        let needsUpload = store.applyRemote(bookmarks: [remote], folders: [])
        #expect(needsUpload == [.bookmark(bookmark.id)])
        #expect(store.bookmark(id: bookmark.id)?.title == "本机")
        #expect(store.bookmark(id: bookmark.id)?.openCount == 1)
    }
}

@Suite("第一次同步时去重")
struct FirstSyncTests {
    @Test func localDuplicatesAreMergedIntoCloudRecords() {
        let library = TestLibrary()
        let store = library.makeStore()
        // 本机独有：同名文件夹 + 相同网址的书签（带备注和打开记录）。
        let localFolder = store.addFolder(name: "开发", parentID: nil)
        let localBookmark = store.addBookmark(BookmarkDraft(title: "Swift", url: "https://swift.org/", notes: "本机备注", folderID: localFolder.id))
        let onlyLocal = store.addBookmark(BookmarkDraft(title: "Only", url: "https://only.local", folderID: localFolder.id))
        store.recordOpen(localBookmark.id)

        // 云端已有的数据。
        let stamp = SyncStamp(millis: 1, node: "dB")
        let cloudFolder = BookmarkFolder(id: "folder_cloud", name: "开发", stamps: ["name": stamp, "parentID": stamp])
        var cloudBookmark = Bookmark(id: "bookmark_cloud", title: "Swift.org", url: "https://swift.org", folderID: "folder_cloud")
        cloudBookmark.stamps = Dictionary(uniqueKeysWithValues: BookmarkField.allCases.map { ($0.rawValue, stamp) })
        store.applyRemote(bookmarks: [cloudBookmark], folders: [cloudFolder])

        let merged = store.reconcileForFirstSync(serverRefs: [.folder("folder_cloud"), .bookmark("bookmark_cloud")])
        #expect(merged.bookmarks == 1)
        #expect(merged.folders == 1)
        #expect(store.folders.map(\.id) == ["folder_cloud"])
        #expect(store.bookmark(id: localBookmark.id) == nil)
        #expect(store.bookmark(id: "bookmark_cloud")?.notes == "本机备注")
        #expect(store.bookmark(id: "bookmark_cloud")?.openCount == 1)
        #expect(store.bookmark(id: onlyLocal.id)?.folderID == "folder_cloud")
    }
}

@Suite("打开记录")
struct UsageTests {
    @Test func countsFromAllDevicesAreSummed() {
        let library = TestLibrary()
        let store = library.makeStore()
        let bookmark = store.addBookmark(BookmarkDraft(title: "A", url: "https://a.com"))
        store.recordOpen(bookmark.id)
        store.recordOpen(bookmark.id)
        let later = Date().addingTimeInterval(3600)
        store.applyRemoteUsage(deviceID: "dB", entries: [bookmark.id: UsageEntry(count: 5, lastOpenedAt: later)])
        #expect(store.bookmark(id: bookmark.id)?.openCount == 7)
        #expect(store.bookmark(id: bookmark.id)?.lastOpenedAt == later)

        store.removeUsage(deviceID: "dB")
        #expect(store.bookmark(id: bookmark.id)?.openCount == 2)
    }
}

@Suite("新增字段与向前兼容")
struct ForwardCompatibilityTests {
    private func stamp(_ millis: Int64, _ node: String) -> SyncStamp { SyncStamp(millis: millis, node: node) }

    @Test func unknownFieldStampsAreKeptAndMerged() {
        var local = Bookmark(id: "b", title: "t", url: "https://a.com")
        local.stamps = ["title": stamp(5, "a"), "future": stamp(3, "x"), "other": stamp(9, "x")]
        var remote = local
        remote.stamps = ["title": stamp(5, "a"), "future": stamp(7, "y")]

        let outcome = FieldMerge.merge(local: local, remote: remote)
        #expect(outcome.merged.stamps["future"] == stamp(7, "y"))
        #expect(outcome.merged.stamps["other"] == stamp(9, "x"))
        #expect(outcome.changed)
        // 本机没有这些字段的值，不会因为它们去上传。
        #expect(!outcome.localHasNewer)

        var localFolder = BookmarkFolder(id: "f", name: "开发")
        localFolder.stamps = ["name": stamp(1, "a")]
        var remoteFolder = localFolder
        remoteFolder.stamps["future"] = stamp(2, "b")
        #expect(FieldMerge.merge(local: localFolder, remote: remoteFolder).merged.stamps["future"] == stamp(2, "b"))
    }

    @Test func unstampedNewFieldLosesToAnyRealChange() {
        // 旧数据：星标没有时间戳，而且原有字段的「旧数据时间」很晚。另一台 Mac 很早以前加了星标。
        let updated = Date(timeIntervalSince1970: 2_000_000_000)
        var local = Bookmark(id: "b", title: "t", url: "https://a.com", updatedAt: updated)
        local.stamps = Dictionary(uniqueKeysWithValues: BookmarkField.original.map { ($0.rawValue, SyncStamp.legacy(updated)) })
        var remote = local
        remote.starred = true
        remote.stamps["starred"] = stamp(1_000, "dB")

        let outcome = FieldMerge.merge(local: local, remote: remote)
        #expect(outcome.merged.starred)
        #expect(outcome.merged.stamps["starred"] == stamp(1_000, "dB"))
        #expect(!outcome.localHasNewer)
        // 反过来：本机有星标修改、远端没有，本机需要上传。
        let reverse = FieldMerge.merge(local: remote, remote: local)
        #expect(reverse.merged.starred)
        #expect(reverse.localHasNewer)
    }

    @Test func cloudRecordWithoutNewFieldStampsLeavesThemUnset() throws {
        let record = CloudRecordMapping.makeRecord(RemoteRecord(payload: .bookmark(Bookmark(id: "b", title: "t", url: "https://a.com")), token: nil))
        let parsed = try #require(CloudRecordMapping.remoteRecord(from: record))
        guard case .bookmark(let bookmark) = parsed.payload else { return }
        #expect(bookmark.stamps["starred"] == nil)
        #expect(bookmark.stamps["title"] != nil)
        #expect(!bookmark.starred)
    }

    @Test func fileFromOlderVersionDropsCarriedStampsWithoutValues() throws {
        let library = TestLibrary()
        // 不认识星标和文件夹图标的旧版本写的文件（没有 fields 标记），带着从云端合并来的时间戳，但没有值。
        let json = """
        {"version": 2,
         "folders": [{"id": "folder_1", "name": "开发", "createdAt": "2023-11-14T22:13:20Z",
                      "stamps": {"name": "1-0-dA", "parentID": "1-0-dA", "symbol": "5-0-dB"}}],
         "bookmarks": [{"id": "bookmark_1", "title": "Swift", "url": "https://swift.org", "notes": "", "tags": [],
                        "createdAt": "2023-11-14T22:13:20Z", "updatedAt": "2023-11-14T22:13:20Z", "openCount": 0,
                        "stamps": {"title": "1-0-dA", "url": "1-0-dA", "notes": "1-0-dA", "folderID": "1-0-dA",
                                   "tags": "1-0-dA", "starred": "5-0-dB", "future": "6-0-dC"}}]}
        """
        try Data(json.utf8).write(to: library.fileURL)

        let store = library.makeStore()
        let bookmark = try #require(store.bookmark(id: "bookmark_1"))
        #expect(bookmark.stamps["starred"] == nil)
        #expect(bookmark.stamps["title"] == stamp(1, "dA"))
        // 这个版本也不认识的字段继续保留。
        #expect(bookmark.stamps["future"] == stamp(6, "dC"))
        #expect(store.folders.first?.stamps["symbol"] == nil)
        let saved = try BookmarkLibrary.decoder.decode(BookmarkLibrary.self, from: Data(contentsOf: library.fileURL))
        #expect(saved.fields == .current)

        // 标记为当前版本写的之后，新字段的值和时间戳正常保存、再次载入不会被丢掉。
        store.setStarred(["bookmark_1"], true)
        store.setFolderAppearance(id: "folder_1", symbol: "hammer", color: "orange")
        store.saveNow()
        let reloaded = library.makeStore()
        #expect(reloaded.bookmark(id: "bookmark_1")?.starred == true)
        #expect(reloaded.bookmark(id: "bookmark_1")?.stamps["starred"] != nil)
        #expect(reloaded.folders.first?.symbol == "hammer")
        #expect(reloaded.folders.first?.color == "orange")
        #expect(reloaded.folders.first?.stamps["color"] != nil)
    }

    @Test func starringIsStampedReportedAndUndoable() {
        let library = TestLibrary()
        let store = library.makeStore()
        let undo = UndoManager()
        undo.groupsByEvent = false
        let bookmark = store.addBookmark(BookmarkDraft(title: "A", url: "https://a.com"))
        let before = store.bookmark(id: bookmark.id)!
        var reported: [LocalChangeSet] = []
        store.onChange = { reported.append($0) }

        undo.beginUndoGrouping()
        store.setStarred([bookmark.id], true, undoManager: undo)
        undo.endUndoGrouping()
        let starred = store.bookmark(id: bookmark.id)!
        #expect(starred.starred)
        #expect(starred.stamps["starred"]! > before.stamps["starred"]!)
        #expect(starred.stamps["title"] == before.stamps["title"])
        #expect(reported.last?.saved == [.bookmark(bookmark.id)])

        undo.undo()
        #expect(store.bookmark(id: bookmark.id)?.starred == false)
        // 已是目标状态时不产生修改。
        reported = []
        store.setStarred([bookmark.id], false)
        #expect(reported.isEmpty)
    }

    @Test func undoDeleteKeepsUnknownStamps() {
        let library = TestLibrary()
        let store = library.makeStore()
        let undo = UndoManager()
        undo.groupsByEvent = false
        let bookmark = store.addBookmark(BookmarkDraft(title: "A", url: "https://a.com"))
        var remote = store.bookmark(id: bookmark.id)!
        remote.stamps["future"] = stamp(5, "dZ")
        store.applyRemote(bookmarks: [remote], folders: [])

        undo.beginUndoGrouping()
        store.deleteBookmarks([bookmark.id], undoManager: undo)
        undo.endUndoGrouping()
        undo.undo()
        #expect(store.bookmark(id: bookmark.id)?.stamps["future"] == stamp(5, "dZ"))
    }
}

@Suite("文件夹手动顺序")
struct FolderOrderTests {
    private func names(_ store: BookmarkStore, in parent: String? = nil) -> [String] {
        store.childFolders(of: parent).map(\.name)
    }

    /// 旧数据（没有顺序）：按名称排，和以前一样。
    private func legacyStore(_ library: TestLibrary, names: [String]) throws -> BookmarkStore {
        let folders = names.enumerated().map { index, name in
            #"{"id":"folder_\#(index)","name":"\#(name)","createdAt":"2025-01-01T00:00:00Z"}"#
        }.joined(separator: ",")
        let json = #"{"version":2,"folders":[\#(folders)],"bookmarks":[]}"#
        try Data(json.utf8).write(to: library.fileURL)
        return library.makeStore()
    }

    @Test func unorderedFoldersKeepNameOrderAndNewFolderGoesLast() throws {
        let library = TestLibrary()
        let store = try legacyStore(library, names: ["工具", "ChatGPT", "前端", "发卡购买"])
        let before = names(store)
        #expect(before == store.folders.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map(\.name))
        #expect(store.folders.allSatisfy { $0.position == nil })

        store.addFolder(name: "AAA", parentID: nil)
        #expect(names(store) == before + ["AAA"])
        #expect(store.childFolders(of: nil).map(\.position) == [0, 1, 2, 3, 4])
    }

    @Test func moveBeforeAfterAndToEnd() {
        let store = TestLibrary().makeStore()
        let a = store.addFolder(name: "A", parentID: nil)
        let b = store.addFolder(name: "B", parentID: nil)
        let c = store.addFolder(name: "C", parentID: nil)

        #expect(store.moveFolder(id: c.id, to: nil, before: a.id))
        #expect(names(store) == ["C", "A", "B"])
        #expect(store.moveFolder(id: c.id, to: nil))
        #expect(names(store) == ["A", "B", "C"])
        // 位置没变：不算修改。
        #expect(!store.moveFolder(id: c.id, to: nil))
        #expect(!store.moveFolder(id: a.id, to: nil, before: b.id))
        #expect(store.childFolders(of: nil).map(\.position) == [0, 1, 2])
    }

    @Test func moveAcrossLevelsRenumbersBothLevels() {
        let store = TestLibrary().makeStore()
        let a = store.addFolder(name: "A", parentID: nil)
        let b = store.addFolder(name: "B", parentID: nil)
        let c = store.addFolder(name: "C", parentID: nil)
        let x = store.addFolder(name: "X", parentID: a.id)
        let y = store.addFolder(name: "Y", parentID: a.id)

        #expect(store.moveFolder(id: b.id, to: a.id, before: y.id))
        #expect(names(store, in: a.id) == ["X", "B", "Y"])
        #expect(store.childFolders(of: a.id).map(\.position) == [0, 1, 2])
        #expect(names(store) == ["A", "C"])
        #expect(store.childFolders(of: nil).map(\.position) == [0, 1])

        // 子文件夹移回顶层、指定位置。
        #expect(store.moveFolder(id: x.id, to: nil, before: c.id))
        #expect(names(store) == ["A", "X", "C"])
        #expect(names(store, in: a.id) == ["B", "Y"])
    }

    @Test func refusesMovingIntoItselfOrDescendant() {
        let store = TestLibrary().makeStore()
        let a = store.addFolder(name: "A", parentID: nil)
        let child = store.addFolder(name: "B", parentID: a.id)
        let grandchild = store.addFolder(name: "C", parentID: child.id)
        #expect(!store.moveFolder(id: a.id, to: a.id))
        #expect(!store.moveFolder(id: a.id, to: grandchild.id))
        #expect(!store.moveFolder(id: a.id, to: child.id, before: grandchild.id))
        #expect(store.folder(id: a.id)?.parentID == nil)
    }

    @Test func onlyFoldersWhosePositionChangedAreStamped() {
        let store = TestLibrary().makeStore()
        let a = store.addFolder(name: "A", parentID: nil)
        let b = store.addFolder(name: "B", parentID: nil)
        let c = store.addFolder(name: "C", parentID: nil)
        let d = store.addFolder(name: "D", parentID: nil)
        let stampOf = { (id: String) in store.folder(id: id)?.stamp(for: .position) }
        let aStamp = stampOf(a.id), dStamp = stampOf(d.id)

        // 交换中间两个：A 和 D 的编号不变，不记修改。
        #expect(store.moveFolder(id: c.id, to: nil, before: b.id))
        #expect(names(store) == ["A", "C", "B", "D"])
        #expect(stampOf(a.id) == aStamp)
        #expect(stampOf(d.id) == dStamp)
        #expect(stampOf(b.id) != nil && stampOf(c.id) != nil)
    }

    @Test func moveUpAndDownWithinSiblings() {
        let store = TestLibrary().makeStore()
        let a = store.addFolder(name: "A", parentID: nil)
        store.addFolder(name: "B", parentID: nil)
        let c = store.addFolder(name: "C", parentID: nil)

        #expect(!store.moveFolderWithinSiblings(id: a.id, by: -1))
        #expect(!store.moveFolderWithinSiblings(id: c.id, by: 1))
        #expect(store.moveFolderWithinSiblings(id: a.id, by: 1))
        #expect(names(store) == ["B", "A", "C"])
        #expect(store.moveFolderWithinSiblings(id: a.id, by: 1))
        #expect(names(store) == ["B", "C", "A"])
        #expect(store.moveFolderWithinSiblings(id: c.id, by: -1))
        #expect(names(store) == ["C", "B", "A"])
    }

    @Test func sortByNameIsOneUndoStep() {
        let store = TestLibrary().makeStore()
        let undo = UndoManager()
        undo.groupsByEvent = false
        let b = store.addFolder(name: "B", parentID: nil)
        store.addFolder(name: "A", parentID: nil)
        store.addFolder(name: "Z", parentID: b.id)
        store.addFolder(name: "Y", parentID: b.id)
        #expect(names(store) == ["B", "A"])

        undo.beginUndoGrouping()
        store.sortAllFoldersByName(undoManager: undo)
        undo.endUndoGrouping()
        #expect(names(store) == ["A", "B"])
        #expect(names(store, in: b.id) == ["Y", "Z"])

        undo.undo()
        #expect(names(store) == ["B", "A"])
        #expect(names(store, in: b.id) == ["Z", "Y"])
    }

    @Test func deletingFolderKeepsChildrenInItsPlace() {
        let store = TestLibrary().makeStore()
        store.addFolder(name: "A", parentID: nil)
        let b = store.addFolder(name: "B", parentID: nil)
        store.addFolder(name: "C", parentID: nil)
        store.addFolder(name: "B2", parentID: b.id)
        store.addFolder(name: "B1", parentID: b.id)

        store.deleteFolder(id: b.id, keepContents: true)
        #expect(names(store) == ["A", "B2", "B1", "C"])
        #expect(store.childFolders(of: nil).map(\.position) == [0, 1, 2, 3])
    }

    @Test func undoMoveRestoresOrderAndParent() {
        let store = TestLibrary().makeStore()
        let undo = UndoManager()
        undo.groupsByEvent = false
        let a = store.addFolder(name: "A", parentID: nil)
        let b = store.addFolder(name: "B", parentID: nil)
        let c = store.addFolder(name: "C", parentID: nil)

        undo.beginUndoGrouping()
        store.moveFolder(id: a.id, to: b.id, undoManager: undo)
        undo.endUndoGrouping()
        #expect(names(store) == ["B", "C"])

        undo.undo()
        #expect(names(store) == ["A", "B", "C"])
        #expect(store.folder(id: a.id)?.parentID == nil)
        #expect(store.childFolders(of: nil).map(\.id) == [a.id, b.id, c.id])
    }

    @Test func duplicatePositionsSortStablyByName() {
        let x = BookmarkFolder(id: "x", name: "乙", position: 1)
        let y = BookmarkFolder(id: "y", name: "甲", position: 1)
        let z = BookmarkFolder(id: "z", name: "丙", position: 0)
        let unordered = BookmarkFolder(id: "w", name: "A", position: nil)
        let sorted = [x, unordered, y, z].sorted(by: BookmarkFolder.displayOrder).map(\.id)
        #expect(sorted == ["z", "y", "x", "w"])
        #expect([y, x, z, unordered].sorted(by: BookmarkFolder.displayOrder).map(\.id) == sorted)
    }

    @Test func positionIsSavedAndReloaded() {
        let library = TestLibrary()
        let store = library.makeStore()
        let a = store.addFolder(name: "A", parentID: nil)
        let b = store.addFolder(name: "B", parentID: nil)
        store.moveFolder(id: b.id, to: nil, before: a.id)
        store.saveNow()
        let reloaded = library.makeStore()
        #expect(reloaded.childFolders(of: nil).map(\.name) == ["B", "A"])
        #expect(reloaded.folder(id: b.id)?.stamp(for: .position) != nil)
    }
}

@Suite("拖拽载体")
struct DragItemTests {
    /// 侧边栏悬停时只能看到拖动内容的类型：拖文件夹必须带上文件夹标记类型，拖书签不能带。
    @Test func folderDragCarriesFolderMarkerType() {
        let folder = NSItemProvider()
        folder.register(SyDragItem.folder("folder_1"))
        #expect(folder.registeredContentTypes.contains(.syFolderDrag))
        #expect(folder.registeredContentTypes.contains(.syDragItem))

        let bookmark = NSItemProvider()
        bookmark.register(SyDragItem.bookmark(Bookmark(id: "b", title: "A", url: "https://a.com")))
        #expect(!bookmark.registeredContentTypes.contains(.syFolderDrag))
        #expect(bookmark.registeredContentTypes.contains(.syDragItem))
    }
}

@Suite("侧边栏拖放：放进文件夹")
@MainActor
struct FolderNestDropTests {
    private func setup() -> (BookmarkStore, BookmarksUIState, a: String, b: String, child: String) {
        let store = TestLibrary().makeStore()
        let a = store.addFolder(name: "A", parentID: nil)
        let b = store.addFolder(name: "B", parentID: nil)
        let child = store.addFolder(name: "A1", parentID: a.id)
        let ui = BookmarksUIState()
        return (store, ui, a.id, b.id, child.id)
    }

    /// 行中间立即接受（不能先拒绝再接受：真实拖动时系统被拒绝后不会再拿同一行来问）。
    @Test func folderNestsImmediately() {
        let (store, ui, a, b, _) = setup()
        ui.draggingFolderID = b
        #expect(FolderDropTargeting.update(target: a, folderDrag: true, store: store, ui: ui).operation == .move)
        #expect(ui.folderDropTargetID == a)
        FolderDropTargeting.clear(ui: ui)
        #expect(ui.folderDropTargetID == nil)
    }

    @Test func bookmarksNestImmediatelyAndInvalidTargetsAreRefused() {
        let (store, ui, a, _, child) = setup()
        #expect(FolderDropTargeting.update(target: a, folderDrag: false, store: store, ui: ui).operation == .move)
        #expect(ui.folderDropTargetID == a)
        FolderDropTargeting.clear(ui: ui)

        ui.draggingFolderID = a
        #expect(FolderDropTargeting.update(target: a, folderDrag: true, store: store, ui: ui).operation == .cancel)
        #expect(FolderDropTargeting.update(target: child, folderDrag: true, store: store, ui: ui).operation == .forbidden)
        // 「A1」本来就在「A」里：放进「A」不算移动。
        ui.draggingFolderID = child
        #expect(FolderDropTargeting.update(target: a, folderDrag: true, store: store, ui: ui).operation == .cancel)
        #expect(ui.folderDropTargetID == nil)
        FolderDropTargeting.clear(ui: ui)
    }
}
