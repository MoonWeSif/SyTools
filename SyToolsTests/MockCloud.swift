import Foundation
@testable import SyTools

/// 内存版的 CloudKit 私有数据库（一个 zone），模拟同步需要的行为：
/// - 每条记录有版本号，保存时版本不符返回 serverRecordChanged，记录已不存在返回 unknownItem；
/// - 拉取按变更序号返回「自上次以来的最新状态」（同一条多次修改只返回一次，和 CloudKit 一样会压缩）；
/// - 可以模拟 zone 被删除（用户在系统设置里删除数据、加密数据重置）。
final class MockCloudServer {
    struct Stored {
        var payload: SyncPayload
        var version: Int
    }

    private(set) var records: [RecordRef: Stored] = [:]
    private var lastChange: [RecordRef: Int] = [:]
    private(set) var sequence = 0
    private(set) var zoneExists = false
    private(set) var zoneGeneration = 0
    private(set) var lastZoneDeletionReason: ZoneDeletionReason = .deleted
    /// 和真实 CloudKit 一样：从没同步过的新设备第一次拉取时，也会收到区域曾被删除的历史记录。
    var freshDevicesSeeZoneDeletion = false

    struct Changes {
        var modified: [RemoteRecord]
        var deleted: [RecordRef]
        var token: Int
        var zoneDeleted: ZoneDeletionReason?
    }

    func changes(since token: Int, zoneGeneration clientGeneration: Int) -> Changes {
        if clientGeneration != zoneGeneration {
            return Changes(modified: [], deleted: [], token: 0, zoneDeleted: lastZoneDeletionReason)
        }
        var modified: [RemoteRecord] = []
        var deleted: [RecordRef] = []
        for (ref, seq) in lastChange.sorted(by: { $0.value < $1.value }) where seq > token {
            if let stored = records[ref] {
                modified.append(RemoteRecord(payload: stored.payload, token: Self.token(stored.version)))
            } else {
                deleted.append(ref)
            }
        }
        return Changes(modified: modified, deleted: deleted, token: sequence, zoneDeleted: nil)
    }

    enum SaveResult {
        case saved(RemoteRecord)
        case failed(SaveFailure)
    }

    func save(_ record: RemoteRecord) -> SaveResult {
        guard zoneExists else { return .failed(.zoneNotFound) }
        let ref = record.ref
        let clientVersion = record.token.flatMap(Self.version(from:))
        if let existing = records[ref] {
            guard clientVersion == existing.version else {
                return .failed(.serverRecordChanged(RemoteRecord(payload: existing.payload, token: Self.token(existing.version))))
            }
            records[ref] = Stored(payload: record.payload, version: existing.version + 1)
        } else {
            if clientVersion != nil { return .failed(.unknownItem) }
            records[ref] = Stored(payload: record.payload, version: 1)
        }
        sequence += 1
        lastChange[ref] = sequence
        let stored = records[ref]!
        return .saved(RemoteRecord(payload: stored.payload, token: Self.token(stored.version)))
    }

    /// 模拟另一台设备（可能是更新的版本）直接写入一条记录。
    func simulateWrite(_ payload: SyncPayload) {
        let ref = payload.ref
        records[ref] = Stored(payload: payload, version: (records[ref]?.version ?? 0) + 1)
        sequence += 1
        lastChange[ref] = sequence
    }

    func delete(_ ref: RecordRef) -> DeleteFailure? {
        guard zoneExists else { return .zoneNotFound }
        guard records.removeValue(forKey: ref) != nil else { return .notFound }
        sequence += 1
        lastChange[ref] = sequence
        return nil
    }

    func saveZone() {
        zoneExists = true
    }

    func deleteZone(reason: ZoneDeletionReason) {
        records = [:]
        lastChange = [:]
        zoneExists = false
        zoneGeneration += 1
        lastZoneDeletionReason = reason
    }

    var bookmarks: [Bookmark] {
        records.values.compactMap { if case .bookmark(let b) = $0.payload { b } else { nil } }
    }

    static func token(_ version: Int) -> Data { Data("v\(version)".utf8) }

    static func version(from token: Data) -> Int? {
        guard let string = String(data: token, encoding: .utf8), string.hasPrefix("v") else { return nil }
        return Int(string.dropFirst())
    }
}

enum MockTransportError: Error {
    case offline
}

/// 模拟 `CKSyncEngine`：维护待发送列表和变更令牌，按批发送，并把结果回调给同步控制器。
final class MockTransport: SyncTransport {
    weak var delegate: SyncTransportDelegate?
    let server: MockCloudServer
    let isOnline: () -> Bool
    /// 构造好记录、提交到服务器之前调用（用于模拟上传期间本机又有修改）。
    var beforeSave: ((RecordRef) -> Void)?
    var batchSize = 3

    private struct EngineState: Codable {
        var token = 0
        var zoneGeneration = 0
        var pending: [Pending] = []
        var pendingZoneSave = false
        var pendingZoneDelete = false
    }

    private struct Pending: Codable, Equatable {
        var ref: RecordRef
        var isDelete: Bool
    }

    private var state = EngineState()
    private(set) var isStopped = false

    init(server: MockCloudServer, isOnline: @escaping () -> Bool) {
        self.server = server
        self.isOnline = isOnline
    }

    var pendingCount: Int { state.pending.count }

    func start(stateData: Data?) {
        if let stateData, let decoded = try? JSONDecoder().decode(EngineState.self, from: stateData) {
            state = decoded
        } else {
            state = EngineState(zoneGeneration: server.freshDevicesSeeZoneDeletion ? 0 : server.zoneGeneration)
        }
    }

    func stop() {
        isStopped = true
    }

    func addPending(saves: [RecordRef], deletes: [RecordRef]) {
        for ref in saves { setPending(Pending(ref: ref, isDelete: false)) }
        for ref in deletes { setPending(Pending(ref: ref, isDelete: true)) }
        emitState()
    }

    func removePending(saves: [RecordRef], deletes: [RecordRef]) {
        state.pending.removeAll { item in
            (saves.contains(item.ref) && !item.isDelete) || (deletes.contains(item.ref) && item.isDelete)
        }
        emitState()
    }

    func addPendingZoneSave() {
        state.pendingZoneSave = true
        emitState()
    }

    func addPendingZoneDelete() {
        state.pendingZoneDelete = true
        emitState()
    }

    func fetchChanges() async throws {
        guard !isStopped else { return }
        guard isOnline() else { throw MockTransportError.offline }
        delegate?.transportWillFetch()
        let changes = server.changes(since: state.token, zoneGeneration: state.zoneGeneration)
        if let reason = changes.zoneDeleted {
            state.zoneGeneration = server.zoneGeneration
            state.token = 0
            emitState()
            delegate?.transportZoneDeleted(reason)
            delegate?.transportDidFetch(succeeded: true)
            return
        }
        if !changes.modified.isEmpty || !changes.deleted.isEmpty {
            delegate?.transportFetched(modified: changes.modified, deleted: changes.deleted)
        }
        state.token = changes.token
        emitState()
        delegate?.transportDidFetch(succeeded: true)
    }

    func sendChanges() async throws {
        guard !isStopped else { return }
        guard isOnline() else { throw MockTransportError.offline }
        delegate?.transportWillSend()
        defer { delegate?.transportDidSend() }
        var rounds = 0
        while !isStopped, state.pendingZoneDelete || state.pendingZoneSave || !state.pending.isEmpty {
            rounds += 1
            precondition(rounds < 500, "同步陷入循环")
            if state.pendingZoneDelete {
                state.pendingZoneDelete = false
                server.deleteZone(reason: .deleted)
                state.zoneGeneration = server.zoneGeneration
                state.token = 0
                emitState()
                delegate?.transportZoneDeleteCompleted(error: nil)
                continue
            }
            if state.pendingZoneSave {
                state.pendingZoneSave = false
                server.saveZone()
                emitState()
                delegate?.transportZoneSaved()
                continue
            }
            let batch = Array(state.pending.prefix(batchSize))
            state.pending.removeFirst(batch.count)
            var saved: [RemoteRecord] = []
            var failedSaves: [FailedSave] = []
            var deleted: [RecordRef] = []
            var failedDeletes: [FailedDelete] = []
            for item in batch {
                if item.isDelete {
                    if let failure = server.delete(item.ref) {
                        failedDeletes.append(FailedDelete(ref: item.ref, failure: failure))
                    } else {
                        deleted.append(item.ref)
                    }
                } else {
                    guard let record = delegate?.transportRecord(for: item.ref) else { continue }
                    beforeSave?(item.ref)
                    switch server.save(record) {
                    case .saved(let result): saved.append(result)
                    case .failed(let failure): failedSaves.append(FailedSave(ref: item.ref, failure: failure))
                    }
                }
            }
            emitState()
            delegate?.transportSent(saved: saved, failedSaves: failedSaves, deleted: deleted, failedDeletes: failedDeletes)
        }
    }

    func accountStatus() async -> CloudAccountStatus { .available }

    func simulateAccountChange(_ change: AccountChange) {
        delegate?.transportAccountChanged(change)
    }

    private func setPending(_ item: Pending) {
        // 和 CKSyncEngine 一样：同一条记录只保留最后一次登记（保存和删除互相覆盖）。
        state.pending.removeAll { $0.ref == item.ref }
        state.pending.append(item)
    }

    private func emitState() {
        guard let data = try? JSONEncoder().encode(state) else { return }
        delegate?.transportDidUpdateState(data)
    }
}

/// 一台模拟的 Mac：自己的数据目录、书签库、同步控制器，连到共享的模拟服务器。
final class SimDevice {
    let name: String
    let library: TestLibrary
    private(set) var store: BookmarkStore
    private(set) var controller: CloudSyncController!
    var server: MockCloudServer
    var online = true
    private(set) var transports: [MockTransport] = []
    var undo = UndoManager()

    init(_ name: String, server: MockCloudServer) {
        self.name = name
        self.server = server
        library = TestLibrary(device: name)
        undo.groupsByEvent = false
        store = library.makeStore()
        controller = makeController()
    }

    private func makeController() -> CloudSyncController {
        let controller = CloudSyncController(
            store: store,
            stateURL: library.directory.appendingPathComponent("sync.json"),
            availability: .available
        ) { [unowned self] in
            let transport = MockTransport(server: self.server, isOnline: { [unowned self] in self.online })
            self.transports.append(transport)
            return transport
        }
        controller.usageSaveDelay = .milliseconds(1)
        store.onChange = { [weak controller] in controller?.localChanges($0) }
        store.onUsageChange = { [weak controller] in controller?.usageDidChange() }
        return controller
    }

    var transport: MockTransport? { transports.last(where: { !$0.isStopped }) }

    func start() async {
        controller.start()
        await settle()
    }

    /// 「立即同步」，然后等后台任务跑完。
    func sync() async {
        await controller.syncNow()
        await settle()
        await controller.syncNow()
        await settle()
    }

    /// 模拟重启：重新从磁盘载入书签库和同步状态。`editFiles` 在重新载入前修改磁盘上的文件
    /// （例如模拟换成别的版本）。
    func relaunch(editFiles: (() throws -> Void)? = nil) async {
        controller.prepareForTermination()
        store.saveNow()
        transport?.stop()
        try? editFiles?()
        store = library.makeStore()
        controller = makeController()
        await start()
    }

    /// 让控制器里排队的 Task 跑完。
    func settle() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(5))
        for _ in 0..<20 { await Task.yield() }
    }

    /// 便于比较的内容快照（不含时间戳和打开次数）。
    var snapshot: LibrarySnapshot { LibrarySnapshot(store) }
}

struct LibrarySnapshot: Equatable, CustomStringConvertible {
    struct Item: Equatable {
        var title: String
        var url: String
        var notes: String
        var folderID: String?
        var tags: [String]
        var starred = false
    }

    var bookmarks: [String: Item]
    var folders: [String: [String?]]

    init(_ store: BookmarkStore) {
        bookmarks = Dictionary(uniqueKeysWithValues: store.bookmarks.map {
            ($0.id, Item(title: $0.title, url: $0.url, notes: $0.notes, folderID: $0.folderID, tags: $0.tags, starred: $0.starred))
        })
        folders = Dictionary(uniqueKeysWithValues: store.folders.map { ($0.id, [$0.name, $0.parentID, $0.symbol, $0.color, $0.position.map(String.init)]) })
    }

    init(server: MockCloudServer) {
        var bookmarks: [String: Item] = [:]
        var folders: [String: [String?]] = [:]
        for stored in server.records.values {
            switch stored.payload {
            case .bookmark(let b): bookmarks[b.id] = Item(title: b.title, url: b.url, notes: b.notes, folderID: b.folderID, tags: b.tags, starred: b.starred)
            case .folder(let f): folders[f.id] = [f.name, f.parentID, f.symbol, f.color, f.position.map(String.init)]
            case .device: break
            }
        }
        self.bookmarks = bookmarks
        self.folders = folders
    }

    var description: String {
        let b = bookmarks.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value.title) | \($0.value.notes) | \($0.value.folderID ?? "-")" }
        let f = folders.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
        return (f + b).joined(separator: "\n")
    }
}
