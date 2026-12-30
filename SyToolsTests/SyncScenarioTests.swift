import Foundation
import Testing
@testable import SyTools

@Suite("多设备同步（模拟 CloudKit）")
struct SyncScenarioTests {
    /// 两台已经同步好的 Mac，各有同一个书签。
    private func syncedPair(title: String = "Swift", url: String = "https://swift.org") async -> (MockCloudServer, SimDevice, SimDevice, String) {
        let server = MockCloudServer()
        let a = SimDevice("dA", server: server)
        let b = SimDevice("dB", server: server)
        let bookmark = a.store.addBookmark(BookmarkDraft(title: title, url: url))
        await a.start()
        await a.sync()
        await b.start()
        await b.sync()
        return (server, a, b, bookmark.id)
    }

    private func converge(_ devices: [SimDevice]) async {
        for _ in 0..<4 {
            for device in devices {
                await device.sync()
                if case .massDeletion = device.controller.decision {
                    device.controller.resolveMassDeletion(applyDeletions: true)
                }
            }
        }
    }

    private func pause() async {
        // 保证后一个修改的时间戳更晚（毫秒精度）。
        try? await Task.sleep(for: .milliseconds(3))
    }

    @Test func secondMacReceivesEverythingAndEditsFlowBack() async {
        let server = MockCloudServer()
        let a = SimDevice("dA", server: server)
        let b = SimDevice("dB", server: server)
        let folder = a.store.addFolder(name: "开发", parentID: nil)
        let bookmark = a.store.addBookmark(BookmarkDraft(title: "Swift", url: "https://swift.org", folderID: folder.id))
        await a.start()
        await a.sync()
        #expect(server.bookmarks.count == 1)
        #expect(a.controller.pendingCount == 0)

        await b.start()
        await b.sync()
        #expect(b.snapshot == a.snapshot)
        #expect(b.controller.pendingCount == 0)
        #expect(b.controller.status == .upToDate)

        b.store.updateBookmark(id: bookmark.id) { $0.title = "Swift 官网" }
        await b.sync()
        await a.sync()
        #expect(a.store.bookmark(id: bookmark.id)?.title == "Swift 官网")
        #expect(LibrarySnapshot(server: server) == a.snapshot)
    }

    @Test func concurrentEditsToDifferentFieldsAreBothKept() async {
        let (server, a, b, id) = await syncedPair()
        a.online = false
        b.online = false
        a.store.updateBookmark(id: id) { $0.title = "A 改的标题" }
        b.store.updateBookmark(id: id) { $0.notes = "B 写的备注" }
        a.online = true
        b.online = true
        await converge([a, b])
        #expect(a.store.bookmark(id: id)?.title == "A 改的标题")
        #expect(a.store.bookmark(id: id)?.notes == "B 写的备注")
        #expect(a.snapshot == b.snapshot)
        #expect(LibrarySnapshot(server: server) == a.snapshot)
    }

    @Test func laterEditOfSameFieldWinsRegardlessOfSyncOrder() async {
        let (_, a, b, id) = await syncedPair()
        a.online = false
        b.online = false
        a.store.updateBookmark(id: id) { $0.title = "较早" }
        await pause()
        b.store.updateBookmark(id: id) { $0.title = "较晚" }
        b.online = true
        await b.sync()
        a.online = true
        await converge([a, b])
        #expect(a.store.bookmark(id: id)?.title == "较晚")
        #expect(a.snapshot == b.snapshot)
    }

    @Test func editWinsOverConcurrentRemoteDelete() async {
        let (server, a, b, id) = await syncedPair()
        b.online = false
        a.store.deleteBookmarks([id])
        await a.sync()
        #expect(server.bookmarks.isEmpty)
        // B 还没收到删除就改了这个书签。
        b.store.updateBookmark(id: id) { $0.title = "B 还在用" }
        b.online = true
        await converge([b, a])
        #expect(a.store.bookmark(id: id)?.title == "B 还在用")
        #expect(a.snapshot == b.snapshot)
        #expect(LibrarySnapshot(server: server) == a.snapshot)
    }

    @Test func deleteAfterSeeingTheEditWins() async {
        let (server, a, b, id) = await syncedPair()
        b.store.updateBookmark(id: id) { $0.notes = "改过" }
        await b.sync()
        await a.sync()
        a.store.deleteBookmarks([id])
        await converge([a, b])
        #expect(a.store.bookmarks.isEmpty)
        #expect(b.store.bookmarks.isEmpty)
        #expect(server.bookmarks.isEmpty)
    }

    @Test func pendingLocalDeleteYieldsToNewerRemoteEdit() async {
        let (_, a, b, id) = await syncedPair()
        a.online = false
        a.store.deleteBookmarks([id])
        await pause()
        b.store.updateBookmark(id: id) { $0.title = "删除之后的编辑" }
        await b.sync()
        a.online = true
        await converge([a, b])
        #expect(a.store.bookmark(id: id)?.title == "删除之后的编辑")
        #expect(a.snapshot == b.snapshot)
    }

    @Test func pendingLocalDeleteBeatsOlderRemoteEdit() async {
        let (server, a, b, id) = await syncedPair()
        a.online = false
        b.online = false
        b.store.updateBookmark(id: id) { $0.title = "删除之前的编辑" }
        await pause()
        a.store.deleteBookmarks([id])
        b.online = true
        await b.sync()
        a.online = true
        await converge([a, b])
        #expect(a.store.bookmarks.isEmpty)
        #expect(b.store.bookmarks.isEmpty)
        #expect(server.bookmarks.isEmpty)
    }

    @Test func massDeletionIsHeldUntilTheUserDecides() async {
        let server = MockCloudServer()
        let a = SimDevice("dA", server: server)
        let b = SimDevice("dB", server: server)
        let ids = (0..<30).map { a.store.addBookmark(BookmarkDraft(title: "B\($0)", url: "https://site\($0).com")).id }
        await a.start()
        await a.sync()
        await b.start()
        await b.sync()
        #expect(b.store.bookmarks.count == 30)

        a.store.deleteBookmarks(Set(ids))
        await a.sync()
        await b.sync()
        #expect(b.controller.decision == .massDeletion(count: 30))
        #expect(b.controller.status == .needsDecision)
        #expect(b.store.bookmarks.count == 30)

        // 选择保留：重新上传，A 也恢复。
        b.controller.resolveMassDeletion(applyDeletions: false)
        await converge([b, a])
        #expect(a.store.bookmarks.count == 30)
        #expect(a.snapshot == b.snapshot)

        // 再删一次，这次选择同步删除。
        a.store.deleteBookmarks(Set(ids))
        await a.sync()
        await b.sync()
        b.controller.resolveMassDeletion(applyDeletions: true)
        await converge([a, b])
        #expect(b.store.bookmarks.isEmpty)
        #expect(server.bookmarks.isEmpty)
    }

    @Test func folderDeletedWhileAnotherMacAddsIntoIt() async {
        let server = MockCloudServer()
        let a = SimDevice("dA", server: server)
        let b = SimDevice("dB", server: server)
        let folder = a.store.addFolder(name: "收件箱", parentID: nil)
        let existing = a.store.addBookmark(BookmarkDraft(title: "已有", url: "https://old.com", folderID: folder.id))
        await a.start()
        await a.sync()
        await b.start()
        await b.sync()

        b.online = false
        a.store.deleteFolder(id: folder.id, keepContents: true)
        await a.sync()
        let added = b.store.addBookmark(BookmarkDraft(title: "新加的", url: "https://new.com", folderID: folder.id))
        b.online = true
        await converge([a, b])

        #expect(a.snapshot == b.snapshot)
        #expect(a.store.folders.isEmpty)
        #expect(a.store.bookmark(id: existing.id)?.folderID == nil)
        // 新书签保留下来，所在文件夹已不存在，显示在「未分类」。
        #expect(a.store.bookmark(id: added.id) != nil)
        #expect(a.store.unfiledBookmarks.contains { $0.id == added.id })
    }

    @Test func firstSyncOnSecondMacMergesDuplicates() async {
        let server = MockCloudServer()
        let a = SimDevice("dA", server: server)
        let folderA = a.store.addFolder(name: "开发", parentID: nil)
        a.store.addBookmark(BookmarkDraft(title: "Swift", url: "https://swift.org", folderID: folderA.id))
        await a.start()
        await a.sync()

        // B 在开启同步之前就有自己的数据（例如分别导入过同一份书签）。
        let b = SimDevice("dB", server: server)
        let folderB = b.store.addFolder(name: "开发", parentID: nil)
        b.store.addBookmark(BookmarkDraft(title: "Swift.org", url: "https://swift.org/", notes: "B 的备注", folderID: folderB.id))
        b.store.addBookmark(BookmarkDraft(title: "Only B", url: "https://only-b.com", folderID: folderB.id))
        await b.start()
        await converge([b, a])

        #expect(a.snapshot == b.snapshot)
        #expect(a.store.folders.count == 1)
        #expect(a.store.bookmarks.count == 2)
        #expect(a.store.bookmarks.allSatisfy { $0.folderID == folderA.id })
        #expect(a.store.bookmarks.contains { $0.notes == "B 的备注" })
        #expect(b.controller.notice != nil)
    }

    @Test func offlineEditsSurviveRelaunch() async {
        let (_, a, b, id) = await syncedPair()
        a.online = false
        a.store.updateBookmark(id: id) { $0.notes = "离线时写的" }
        await a.relaunch()
        #expect(a.controller.pendingCount > 0)
        a.online = true
        await converge([a, b])
        #expect(b.store.bookmark(id: id)?.notes == "离线时写的")
        #expect(a.controller.pendingCount == 0)
    }

    @Test func editMadeDuringUploadIsSentAgain() async {
        let (server, a, _, id) = await syncedPair()
        var injected = false
        a.transport?.beforeSave = { ref in
            guard !injected, ref == .bookmark(id) else { return }
            injected = true
            a.store.updateBookmark(id: id) { $0.notes = "上传期间的修改" }
        }
        a.store.updateBookmark(id: id) { $0.title = "新标题" }
        await a.sync()
        let onServer = server.bookmarks.first { $0.id == id }
        #expect(onServer?.title == "新标题")
        #expect(onServer?.notes == "上传期间的修改")
        #expect(a.controller.pendingCount == 0)
    }

    @Test func cloudDataDeletedAsksThenReuploads() async {
        let (server, a, b, _) = await syncedPair()
        server.deleteZone(reason: .purged)
        await a.sync()
        #expect(a.controller.decision == .cloudDataDeleted)
        #expect(a.store.bookmarks.count == 1)

        a.controller.resolveCloudDataDeleted(reupload: true)
        await a.sync()
        #expect(server.bookmarks.count == 1)

        await b.sync()
        #expect(b.controller.decision == .cloudDataDeleted)
        b.controller.resolveCloudDataDeleted(reupload: true)
        await converge([b, a])
        #expect(a.snapshot == b.snapshot)
        #expect(LibrarySnapshot(server: server) == a.snapshot)
        #expect(a.controller.decision == nil && b.controller.decision == nil)
    }

    /// 2026-12-09 真实联调发现：云端区域曾被删除过（例如在另一台 Mac 上「删除云端数据」），
    /// 一台从没同步过的新设备第一次拉取时会收到这条历史记录，不能把它当成「云端数据被删除」而暂停同步。
    @Test func freshDeviceIgnoresHistoricalZoneDeletion() async {
        let server = MockCloudServer()
        server.freshDevicesSeeZoneDeletion = true
        let a = SimDevice("dA", server: server)
        a.store.addBookmark(BookmarkDraft(title: "A", url: "https://a.com"))
        await a.sync()
        server.deleteZone(reason: .deleted)

        let c = SimDevice("dC", server: server)
        c.store.addBookmark(BookmarkDraft(title: "C", url: "https://c.com"))
        await c.sync()
        await c.sync()
        #expect(c.controller.decision == nil)
        #expect(server.bookmarks.map(\.url) == ["https://c.com"])
    }

    @Test func turningOffAfterCloudDeletionKeepsLocalData() async {
        let (server, a, _, _) = await syncedPair()
        server.deleteZone(reason: .purged)
        await a.sync()
        a.controller.resolveCloudDataDeleted(reupload: false)
        #expect(a.controller.isEnabled == false)
        #expect(a.controller.status == .off)
        #expect(a.store.bookmarks.count == 1)
        #expect(server.bookmarks.isEmpty)
    }

    @Test func encryptedDataResetReuploadsAutomatically() async {
        let (server, a, _, _) = await syncedPair()
        server.deleteZone(reason: .encryptedDataReset)
        await a.sync()
        await a.sync()
        #expect(a.controller.decision == nil)
        #expect(server.bookmarks.count == 1)
    }

    @Test func usageFromAllMacsIsSummed() async {
        let (_, a, b, id) = await syncedPair()
        for _ in 0..<3 { a.store.recordOpen(id) }
        await a.settle()
        await a.sync()
        await b.sync()
        #expect(b.store.bookmark(id: id)?.openCount == 3)

        for _ in 0..<2 { b.store.recordOpen(id) }
        await b.settle()
        await b.sync()
        await a.sync()
        #expect(a.store.bookmark(id: id)?.openCount == 5)
        #expect(b.store.bookmark(id: id)?.openCount == 5)
        #expect(a.controller.devices.map(\.id).sorted() == ["dA", "dB"])
    }

    @Test func removingADeviceDropsItsUsage() async {
        let (_, a, b, id) = await syncedPair()
        b.store.recordOpen(id)
        await b.settle()
        await b.sync()
        await a.sync()
        #expect(a.store.bookmark(id: id)?.openCount == 1)
        a.controller.removeDevice(id: "dB")
        #expect(a.store.bookmark(id: id)?.openCount == 0)
        await a.sync()
        #expect(a.controller.devices.map(\.id) == ["dA"])
    }

    @Test func accountSwitchKeepsLocalDataAndRejoins() async {
        let (_, a, _, id) = await syncedPair()
        let newAccount = MockCloudServer()
        a.server = newAccount
        a.transport?.simulateAccountChange(.switchAccounts(userID: "u2"))
        await a.settle()
        await a.sync()
        #expect(a.store.bookmark(id: id) != nil)
        #expect(newAccount.bookmarks.map(\.id) == [id])
    }

    @Test func disabledSyncStillRecordsChangesForLater() async {
        let (server, a, b, id) = await syncedPair()
        a.controller.setEnabled(false)
        a.store.deleteBookmarks([id])
        let added = a.store.addBookmark(BookmarkDraft(title: "关闭期间添加", url: "https://later.com"))
        await a.settle()
        #expect(server.bookmarks.map(\.id) == [id])

        a.controller.setEnabled(true)
        await a.settle()
        await converge([a, b])
        #expect(server.bookmarks.map(\.id) == [added.id])
        #expect(b.snapshot == a.snapshot)
    }

    @Test func starsAndFolderIconsSync() async {
        let (_, a, b, id) = await syncedPair()
        let folder = a.store.addFolder(name: "开发", parentID: nil)
        a.store.setStarred([id], true)
        a.store.setFolderAppearance(id: folder.id, symbol: "hammer", color: "orange")
        await a.sync()
        await b.sync()
        #expect(b.store.bookmark(id: id)?.starred == true)
        #expect(b.store.folder(id: folder.id)?.symbol == "hammer")
        #expect(b.store.folder(id: folder.id)?.color == "orange")

        // 同时修改：取消星标（A）和改标题（B）互不影响。
        await pause()
        a.store.setStarred([id], false)
        b.store.updateBookmark(id: id) { $0.title = "Swift 官网" }
        await a.sync()
        await b.sync()
        await a.sync()
        #expect(a.snapshot == b.snapshot)
        #expect(b.store.bookmark(id: id)?.starred == false)
        #expect(a.store.bookmark(id: id)?.title == "Swift 官网")
    }

    /// 更新版本写进云端的字段，这个版本不认识：其他 Mac 编辑并上传后，它的时间戳仍在。
    @Test func unknownFieldStampsSurviveAnotherMacsEdit() async {
        let (server, a, b, id) = await syncedPair()
        var record = server.bookmarks.first { $0.id == id }!
        let future = SyncStamp(millis: Int64(Date().timeIntervalSince1970 * 1000), counter: 0, node: "dNew")
        record.stamps["future"] = future
        server.simulateWrite(.bookmark(record))

        await b.sync()
        await pause()
        b.store.updateBookmark(id: id) { $0.title = "改过" }
        await b.sync()
        let stored = server.bookmarks.first { $0.id == id }!
        #expect(stored.title == "改过")
        #expect(stored.stamps["future"] == future)
        await a.sync()
        #expect(a.store.bookmark(id: id)?.stamps["future"] == future)
    }

    /// 旧版本不保存它不认识的字段的值。升级后重新完整拉取一次：取回这些值，
    /// 也补上离线期间漏掉的删除（完整拉取不会报告删除）。
    @Test func upgradeRefetchRestoresValuesAndMissedDeletions() async throws {
        let (server, a, b, id) = await syncedPair()
        let other = a.store.addBookmark(BookmarkDraft(title: "Other", url: "https://other.org"))
        await a.sync()
        await b.sync()
        await pause()
        a.store.setStarred([id], true)
        await a.sync()
        await b.sync()
        #expect(b.store.bookmark(id: id)?.starred == true)

        // B 关闭期间，A 删除了一个书签。
        a.store.deleteBookmarks([other.id])
        await a.sync()

        // B 以「旧版本」的状态重新启动：文件里没有星标的值，同步状态里没有字段标记。
        let libraryURL = b.library.fileURL
        let stateURL = b.library.directory.appendingPathComponent("sync.json")
        await b.relaunch {
            var root = try JSONSerialization.jsonObject(with: Data(contentsOf: libraryURL)) as! [String: Any]
            root.removeValue(forKey: "fields")
            root["bookmarks"] = (root["bookmarks"] as! [[String: Any]]).map { bookmark in
                var copy = bookmark
                copy.removeValue(forKey: "starred")
                return copy
            }
            try JSONSerialization.data(withJSONObject: root).write(to: libraryURL)
            var state = try JSONSerialization.jsonObject(with: Data(contentsOf: stateURL)) as! [String: Any]
            state.removeValue(forKey: "fieldSignature")
            try JSONSerialization.data(withJSONObject: state).write(to: stateURL)
        }
        await b.sync()

        #expect(b.store.bookmark(id: id)?.starred == true)
        #expect(b.store.bookmark(id: other.id) == nil)
        #expect(b.snapshot == a.snapshot)
        #expect(LibrarySnapshot(server: server) == a.snapshot)
        #expect(b.controller.pendingCount == 0)

        // 再次重启不会再完整拉取（看不到额外的变化）。
        await b.relaunch()
        await b.sync()
        #expect(b.snapshot == a.snapshot)
    }

    /// 三台设备随机地添加、编辑、删除、移动、撤销、断网、同步，最后全部同步后必须完全一致。
    @Test(arguments: 0..<20)
    func randomizedMultiDeviceConvergence(seed: Int) async {
        let server = MockCloudServer()
        let devices = ["dA", "dB", "dC"].map { SimDevice($0, server: server) }
        for device in devices { await device.start() }

        func act(_ device: SimDevice, _ body: (UndoManager) -> Void) {
            device.undo.beginUndoGrouping()
            body(device.undo)
            device.undo.endUndoGrouping()
        }

        for step in 0..<160 {
            let device = devices.randomElement()!
            let store = device.store
            switch Int.random(in: 0..<100) {
            case 0..<22:
                let folder = store.folders.randomElement()?.id
                act(device) { store.addBookmark(BookmarkDraft(title: "B\(step)", url: "https://s\(seed)-\(step).com", folderID: Bool.random() ? folder : nil), undoManager: $0) }
            case 22..<40:
                guard let target = store.bookmarks.randomElement() else { continue }
                act(device) { undo in
                    store.updateBookmark(id: target.id, undoManager: undo) { bookmark in
                        switch Int.random(in: 0..<4) {
                        case 0: bookmark.title = "T\(step)"
                        case 1: bookmark.notes = "N\(step)"
                        case 2: bookmark.starred.toggle()
                        default: bookmark.folderID = store.folders.randomElement()?.id
                        }
                    }
                }
            case 40..<48:
                guard let target = store.bookmarks.randomElement() else { continue }
                act(device) { store.deleteBookmarks([target.id], undoManager: $0) }
            case 48..<55:
                act(device) { store.addFolder(name: "F\(step)", parentID: Bool.random() ? store.folders.randomElement()?.id : nil, undoManager: $0) }
            case 55..<59:
                guard let folder = store.folders.randomElement() else { continue }
                if Bool.random() {
                    act(device) { store.renameFolder(id: folder.id, to: "R\(step)", undoManager: $0) }
                } else {
                    act(device) { undo in
                        store.setFolderAppearance(id: folder.id, symbol: ["hammer", "book", nil].randomElement()!,
                                                  color: ["red", "blue", nil].randomElement()!, undoManager: undo)
                    }
                }
            case 59..<62:
                guard let folder = store.folders.randomElement() else { continue }
                act(device) { store.deleteFolder(id: folder.id, keepContents: Bool.random(), undoManager: $0) }
            case 62..<65:
                guard let folder = store.folders.randomElement() else { continue }
                switch Int.random(in: 0..<3) {
                case 0:
                    act(device) { store.moveFolder(id: folder.id, to: store.folders.randomElement()?.id, undoManager: $0) }
                case 1:
                    // 放到某个文件夹前面（跨层级排序）。
                    guard let anchor = store.folders.randomElement() else { continue }
                    act(device) { store.moveFolder(id: folder.id, to: anchor.parentID, before: anchor.id, undoManager: $0) }
                default:
                    act(device) { store.moveFolderWithinSiblings(id: folder.id, by: Bool.random() ? 1 : -1, undoManager: $0) }
                }
            case 65..<70:
                if device.undo.canUndo { device.undo.undo() }
            case 70..<76:
                device.online.toggle()
            case 76..<80:
                if let target = store.bookmarks.randomElement() { store.recordOpen(target.id) }
            default:
                await device.sync()
                if case .massDeletion = device.controller.decision {
                    device.controller.resolveMassDeletion(applyDeletions: Bool.random())
                }
            }
        }

        for device in devices { device.online = true }
        await converge(devices)

        let reference = devices[0].snapshot
        for device in devices {
            #expect(device.snapshot == reference, "\(device.name) 与 dA 不一致")
            #expect(device.controller.pendingCount == 0, "\(device.name) 还有未上传的修改")
            #expect(device.controller.decision == nil)
        }
        #expect(LibrarySnapshot(server: server) == reference, "云端与设备不一致")
        let totals = devices.map { Dictionary(uniqueKeysWithValues: $0.store.bookmarks.map { ($0.id, $0.openCount) }) }
        let consistent = totals.allSatisfy { $0 == totals[0] }
        #expect(consistent, "打开次数不一致")
        if !consistent {
            for (index, device) in devices.enumerated() {
                let differing = totals[index].filter { totals[0][$0.key] != $0.value }
                guard !differing.isEmpty else { continue }
                for (id, count) in differing {
                    let ledger = device.store.usage.mapValues { $0[id]?.count ?? 0 }
                    let reference = devices[0].store.usage.mapValues { $0[id]?.count ?? 0 }
                    print("[usage] seed \(seed) \(device.name) \(id): \(count) vs dA \(totals[0][id] ?? -1); ledger \(ledger) vs dA ledger \(reference)")
                }
            }
        }
    }
}
