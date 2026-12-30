#if DEBUG
import AppKit
import CloudKit
import Foundation

/// 同步实测（CloudKit 开发环境）：每次启动执行一步，等同步完成，把书签和文件夹导出成 JSON 后退出。
///
/// 用不同的数据目录（`SYTOOLS_DATA_DIR`）和设备编号（`SYTOOLS_DEVICE_ID`）启动几次，模拟几台 Mac。
/// 结果写到 `SYTOOLS_SYNC_OUT` 指的目录：`<步骤>-<设备>.json` 和 `sync-check.log`。
/// 测试书签的网址都是 `https://sync-test.example/<编号>`，不碰真实数据。
@MainActor
enum DebugSyncCheck {
    private static let outputDirectory = URL(
        fileURLWithPath: ProcessInfo.processInfo.environment["SYTOOLS_SYNC_OUT"] ?? NSTemporaryDirectory(), isDirectory: true
    )

    static func run(step: String) async {
        try? FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let store = AppServices.shared.bookmarks
        let sync = AppServices.shared.sync
        let undo = UndoManager()
        undo.groupsByEvent = false
        log("── \(step) on \(store.device.id): available=\(sync.isAvailable) enabled=\(sync.isEnabled) status=\(sync.status) bookmarks=\(store.bookmarks.count)")

        let offline = ProcessInfo.processInfo.arguments.contains("--sync-offline")
        if !offline { await settle("startup") }

        func bookmark(_ n: Int) -> Bookmark? { store.bookmarks.first { $0.url == url(n) } }
        func folder(_ name: String) -> BookmarkFolder? { store.folders.first { $0.name == name } }

        switch step {
        case "seed":
            // 一份测试书签库：4 个文件夹（含一层子文件夹）、30 个书签。
            guard store.bookmarks.isEmpty else { log("seed: library not empty, skipped"); break }
            let work = store.addFolder(name: "工作", parentID: nil)
            let study = store.addFolder(name: "学习", parentID: nil)
            let swift = store.addFolder(name: "Swift", parentID: study.id)
            let tools = store.addFolder(name: "工具", parentID: nil)
            store.setFolderAppearance(id: tools.id, symbol: "hammer", color: "orange")
            let folders = [work.id, study.id, swift.id, tools.id, nil]
            for n in 1...30 {
                store.addBookmark(BookmarkDraft(title: "测试书签 \(n)", url: url(n), notes: n % 3 == 0 ? "备注 \(n)" : "",
                                                folderID: folders[n % folders.count]))
            }
            store.setStarred(Set([1, 2, 7].compactMap { bookmark($0)?.id }), true)

        case "edits":
            // 各种修改：改名、移动、星标、删除、新建、颜色、文件夹顺序、备注。
            if let tools = folder("工具") {
                store.renameFolder(id: tools.id, to: "常用工具")
                if let work = folder("工作") { store.moveFolder(id: tools.id, to: nil, before: work.id) }
            }
            if let b = bookmark(1), let target = folder("常用工具") { store.moveBookmarks([b.id], to: target.id) }
            if let b = bookmark(4) { store.setStarred([b.id], true) }
            if let b = bookmark(3) { store.deleteBookmarks([b.id]) }
            store.addBookmark(BookmarkDraft(title: "测试书签 31", url: url(31), folderID: folder("学习")?.id))
            if let work = folder("工作") { store.setFolderAppearance(id: work.id, symbol: "briefcase", color: "blue") }
            if let b = bookmark(8) { store.updateBookmark(id: b.id) { $0.notes = "B 改的备注" } }

        case "titleOffline":
            // 离线改标题（配合 --sync-offline：只记进待上传，不发）。
            if let b = bookmark(5) { store.updateBookmark(id: b.id) { $0.title = "A 离线改的标题" } }

        case "touch":
            // 每次都改出不同的内容：书签 2 的备注写成当前时间。
            if let b = bookmark(1) { store.updateBookmark(id: b.id) { $0.notes = "touched \(Date())" } }
            log("touch: bookmark 1 notes → \(bookmark(1)?.notes ?? "missing")")

        case "notesOnline":
            if let b = bookmark(5) { store.updateBookmark(id: b.id) { $0.notes = "B 在线写的备注" } }

        case "massDelete":
            let ids = Set((10...30).compactMap { bookmark($0)?.id } + [bookmark(2)?.id, bookmark(6)?.id, bookmark(7)?.id, bookmark(9)?.id].compactMap { $0 })
            log("massDelete: deleting \(ids.count)")
            store.deleteBookmarks(ids)

        case "keepMassDeletion":
            // 拉取后应该先询问，不直接删。选「保留」：重新上传，其他设备也恢复。
            log("keepMassDeletion: decision=\(String(describing: sync.decision)) bookmarks=\(store.bookmarks.count)")
            if case .massDeletion = sync.decision {
                sync.resolveMassDeletion(applyDeletions: false)
                await settle("after keep")
            }

        case "seedLocalC":
            // 第二台 Mac 第一次开启同步前，本机已经有书签（配合 --sync-offline）：一个和云端网址相同，两个独有。
            let own = store.addFolder(name: "C 的文件夹", parentID: nil)
            store.addBookmark(BookmarkDraft(title: "C 里同网址的书签", url: url(11), notes: "C 的备注", folderID: own.id))
            store.addBookmark(BookmarkDraft(title: "C 独有 101", url: url(101), folderID: own.id))
            store.addBookmark(BookmarkDraft(title: "C 独有 102", url: url(102)))

        case "undoDelete":
            guard let b = bookmark(12) else { log("undoDelete: bookmark 12 missing"); break }
            undo.beginUndoGrouping()
            store.deleteBookmarks([b.id], undoManager: undo)
            undo.endUndoGrouping()
            await settle("after delete")
            await syncNow()
            log("undoDelete: deleted, cloud updated; undoing")
            undo.undo()

        case "probe":
            await probeCloudKit()

        case "wipeZones":
            // 清掉开发环境里之前测试留下的区域（只用于实测，从干净的状态开始）。
            let database = CKContainer(identifier: CloudAvailability.current().containerIdentifier ?? "iCloud.com.syferie.SyTools").privateCloudDatabase
            for name in ["Library", "ProbeZone"] {
                do {
                    try await database.deleteRecordZone(withID: CKRecordZone.ID(zoneName: name))
                    log("wipeZones ✅ deleted \(name)")
                } catch {
                    log("wipeZones ❌ \(name): \((error as NSError).code) \((error as NSError).localizedDescription)")
                }
            }
            let zones = (try? await database.allRecordZones().map(\.zoneID.zoneName)) ?? []
            log("wipeZones remaining: \(zones)")

        case "tokenTest":
            // 不经过同步引擎：记下变更位置 → 改一条记录 → 问「之后有什么变化」。看服务器会不会报告本机自己的修改。
            let database = CKContainer(identifier: CloudAvailability.current().containerIdentifier ?? "iCloud.com.syferie.SyTools").privateCloudDatabase
            let zoneID = CKRecordZone.ID(zoneName: "Library")
            do {
                let db1 = try await database.databaseChanges(since: nil)
                let z1 = try await database.recordZoneChanges(inZoneWith: zoneID, since: nil)
                log("tokenTest start: zones=\(db1.modifications.map(\.zoneID.zoneName)) records=\(z1.modificationResultsByID.count)")
                guard let (id, result) = z1.modificationResultsByID.first(where: { (try? $0.value.get().record.recordType) == "Folder" }),
                      let record = try? result.get().record else { log("tokenTest: no folder"); break }
                record["color"] = ["red", "green", "purple"].randomElement()!
                _ = try await database.save(record)
                log("tokenTest saved \(id.recordName) color=\(record["color"] ?? "")")
                for delay in [2, 10, 30] {
                    try? await Task.sleep(for: .seconds(delay == 2 ? 2 : delay == 10 ? 8 : 20))
                    let db2 = try await database.databaseChanges(since: db1.changeToken)
                    let z2 = try await database.recordZoneChanges(inZoneWith: zoneID, since: z1.changeToken)
                    log("tokenTest after \(delay)s: database changes=\(db2.modifications.map(\.zoneID.zoneName)) zone changes=\(z2.modificationResultsByID.count)")
                }
            } catch {
                log("tokenTest ❌ \((error as NSError).code) \((error as NSError).localizedDescription)")
            }

        case "liveFetch":
            // 引擎在运行时，用原始接口改一条文件夹的颜色，再让引擎拉取：看引擎能不能收到本机这个进程做的修改。
            let database = CKContainer(identifier: CloudAvailability.current().containerIdentifier ?? "iCloud.com.syferie.SyTools").privateCloudDatabase
            guard let target = store.folders.first(where: { $0.name == "C 的文件夹" }) ?? store.folders.first else { break }
            let color = ["green", "purple", "teal"].randomElement()!
            do {
                let record = try await database.record(for: CKRecord.ID(recordName: "Folder.\(target.id)", zoneID: CKRecordZone.ID(zoneName: "Library")))
                record["color"] = color
                _ = try await database.save(record)
                log("liveFetch: raw-saved \(target.name) color=\(color); local color=\(target.color ?? "nil")")
            } catch {
                log("liveFetch ❌ \((error as NSError).code) \((error as NSError).localizedDescription)")
            }
            for attempt in 1...3 {
                try? await Task.sleep(for: .seconds(5))
                await syncNow()
                log("liveFetch attempt \(attempt): local color=\(store.folder(id: target.id)?.color ?? "nil")")
            }

        case "idle":
            // 启动后保持运行一段时间（默认 180 秒），每 15 秒记录一次「C 的文件夹」的颜色，看别处的修改多久能到。
            let seconds = Int(ProcessInfo.processInfo.environment["SYTOOLS_IDLE_SECONDS"] ?? "180") ?? 180
            let start = Date()
            while Date().timeIntervalSince(start) < Double(seconds) {
                let color = store.folders.first { $0.name == "C 的文件夹" }?.color ?? "（没有这个文件夹）"
                log("idle \(Int(Date().timeIntervalSince(start)))s: C 的文件夹 color=\(color) bookmarks=\(store.bookmarks.count)")
                try? await Task.sleep(for: .seconds(15))
            }

        case "probeRead":
            // 只读探测（用于生产环境对照，不写任何东西）。
            let container = CKContainer(identifier: CloudAvailability.current().containerIdentifier ?? "iCloud.com.syferie.SyTools")
            do {
                let zones = try await container.privateCloudDatabase.allRecordZones()
                log("probeRead ✅ private allRecordZones: \(zones.map(\.zoneID.zoneName))")
            } catch {
                log("probeRead ❌ private allRecordZones: \((error as NSError).code) \(((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError)?.code ?? 0) HTTP \((error as NSError).userInfo["CKHTTPStatus"] ?? "-")")
            }
            do {
                let changes = try await container.privateCloudDatabase.databaseChanges(since: nil)
                log("probeRead ✅ private databaseChanges: \(changes.modifications.count) zones")
            } catch {
                log("probeRead ❌ private databaseChanges: \((error as NSError).code) HTTP \((error as NSError).userInfo["CKHTTPStatus"] ?? "-")")
            }

        case "cleanup":
            await sync.deleteAllCloudData()
            await settle("after cleanup")

        default:
            break // 只同步、导出
        }

        if !offline {
            await syncNow()
        }
        dump(step: step)
        log("── \(step) done: status=\(sync.status) pending=\(sync.pendingCount) decision=\(String(describing: sync.decision)) notice=\(sync.notice ?? "-") bookmarks=\(store.bookmarks.count) folders=\(store.folders.count)")
        store.saveNow()
        NSLog("SyTools sync-step finished")
        NSApp.terminate(nil)
    }

    private static func url(_ n: Int) -> String { "https://sync-test.example/\(n)" }

    /// 不经过同步引擎，直接逐项调用 CloudKit，分清是容器 / 账户的问题还是同步代码的用法问题。
    private static func probeCloudKit() async {
        let identifier = CloudAvailability.current().containerIdentifier ?? "iCloud.com.syferie.SyTools"
        let container = CKContainer(identifier: identifier)
        let database = container.privateCloudDatabase
        func describe(_ error: Error) -> String {
            var lines: [String] = []
            var current: NSError? = error as NSError
            while let e = current {
                let info = e.userInfo.filter { $0.key != NSUnderlyingErrorKey }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
                lines.append("\(e.domain) \(e.code): \(info)")
                current = e.userInfo[NSUnderlyingErrorKey] as? NSError
            }
            return lines.joined(separator: "\n      ← ")
        }
        func probe(_ name: String, _ body: () async throws -> String) async {
            do { log("probe ✅ \(name): \(try await body())") } catch { log("probe ❌ \(name):\n      \(describe(error))") }
        }
        log("probe container=\(identifier)")
        await probe("accountStatus") { "\(try await container.accountStatus().rawValue)" }
        await probe("userRecordID") { try await container.userRecordID().recordName }
        await probe("allRecordZones") { try await database.allRecordZones().map(\.zoneID.zoneName).joined(separator: ",") }
        await probe("save zone ProbeZone") {
            let zone = try await database.save(CKRecordZone(zoneName: "ProbeZone"))
            return zone.zoneID.zoneName
        }
        await probe("save plain record (default zone)") {
            let record = CKRecord(recordType: "Probe")
            record["text"] = "hello"
            return try await database.save(record).recordID.recordName
        }
        await probe("save encrypted record (default zone)") {
            let record = CKRecord(recordType: "ProbeSecret")
            record.encryptedValues["secret"] = "hello"
            return try await database.save(record).recordID.recordName
        }
        // 同步实际走的路径：自定义区域里的记录（普通字段 + 加密字段）。
        await probe("save plain record (ProbeZone)") {
            let record = CKRecord(recordType: "ProbeZoned", recordID: CKRecord.ID(recordName: UUID().uuidString, zoneID: CKRecordZone.ID(zoneName: "ProbeZone")))
            record["text"] = "hello"
            return try await database.save(record).recordID.recordName
        }
        await probe("save encrypted record (ProbeZone)") {
            let record = CKRecord(recordType: "ProbeZonedSecret", recordID: CKRecord.ID(recordName: UUID().uuidString, zoneID: CKRecordZone.ID(zoneName: "ProbeZone")))
            record.encryptedValues["secret"] = "hello"
            return try await database.save(record).recordID.recordName
        }
        // 对照：类型已经存在（公共数据库建的 ProbePublic）时，私有数据库能不能存。
        await probe("save EXISTING type record (ProbeZone)") {
            let record = CKRecord(recordType: "ProbePublic", recordID: CKRecord.ID(recordName: UUID().uuidString, zoneID: CKRecordZone.ID(zoneName: "ProbeZone")))
            record["text"] = "hello"
            return try await database.save(record).recordID.recordName
        }
        await probe("save EXISTING type record (default zone)") {
            let record = CKRecord(recordType: "ProbePublic")
            record["text"] = "hello"
            return try await database.save(record).recordID.recordName
        }
        await probe("databaseChanges") {
            let changes = try await database.databaseChanges(since: nil)
            return "modified zones \(changes.modifications.count)"
        }
        // 对照：同一个容器的公共数据库。
        let publicDB = container.publicCloudDatabase
        await probe("PUBLIC save record") {
            let record = CKRecord(recordType: "ProbePublic")
            record["text"] = "hello"
            return try await publicDB.save(record).recordID.recordName
        }
        await probe("PUBLIC fetch user record") {
            let id = try await container.userRecordID()
            return try await publicDB.record(for: id).recordType
        }
    }

    /// 「立即同步」（先拉取再上传），然后等它停下来。
    private static func syncNow() async {
        await AppServices.shared.sync.syncNow()
        await settle("sync now")
    }

    /// 等同步停下来：已是最新且没有待上传，或者在等你决定 / 出错 / 不可用，并保持 2 秒。
    @discardableResult
    private static func settle(_ label: String, timeout: Double = 120) async -> Bool {
        let sync = AppServices.shared.sync
        let start = Date()
        var idleSince: Date?
        while Date().timeIntervalSince(start) < timeout {
            try? await Task.sleep(for: .milliseconds(500))
            let idle: Bool
            switch sync.status {
            case .upToDate: idle = sync.pendingCount == 0
            case .needsDecision, .error, .noAccount, .unavailable, .off: idle = true
            default: idle = false
            }
            if !idle {
                idleSince = nil
            } else if let since = idleSince {
                if Date().timeIntervalSince(since) >= 2 {
                    log("   settled (\(label)) after \(Int(Date().timeIntervalSince(start)))s: \(sync.status)")
                    return true
                }
            } else {
                idleSince = Date()
            }
        }
        log("   TIMEOUT (\(label)) after \(Int(timeout))s: status=\(sync.status) pending=\(sync.pendingCount)")
        return false
    }

    private struct Snapshot: Encodable {
        struct Item: Encodable { var id, title, url, notes: String; var folder: String; var starred: Bool }
        struct Folder: Encodable { var id, name: String; var parent: String; var symbol, color: String; var position: Int? }
        var device: String
        var status: String
        var pending: Int
        var decision: String
        var bookmarks: [Item]
        var folders: [Folder]
    }

    private static func dump(step: String) {
        let store = AppServices.shared.bookmarks
        let sync = AppServices.shared.sync
        func folderName(_ id: String?) -> String { store.folder(id: id)?.name ?? "" }
        let snapshot = Snapshot(
            device: store.device.id,
            status: String(describing: sync.status),
            pending: sync.pendingCount,
            decision: String(describing: sync.decision),
            bookmarks: store.bookmarks.sorted { $0.url < $1.url }.map {
                .init(id: $0.id, title: $0.title, url: $0.url, notes: $0.notes, folder: folderName($0.folderID), starred: $0.starred)
            },
            folders: store.flattenedFolders().map { entry in
                let f = entry.folder
                return .init(id: f.id, name: f.name, parent: folderName(store.effectiveParentID(of: f)),
                             symbol: f.symbol ?? "", color: f.color ?? "", position: f.position)
            }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let file = outputDirectory.appendingPathComponent("\(step)-\(store.device.id).json")
        try? encoder.encode(snapshot).write(to: file)
    }

    private static func log(_ line: String) {
        NSLog("SyTools sync-check: \(line)")
        let file = outputDirectory.appendingPathComponent("sync-check.log")
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: file) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: file)
        }
    }
}
#endif
