import CloudKit
import Foundation

/// 用 `CKSyncEngine` 实现的传输层：私有数据库里的一个自定义 zone。
/// 只负责 CloudKit 的细节（记录格式、错误码、引擎事件），同步逻辑在 `CloudSyncController`。
final class CloudKitTransport: SyncTransport, CKSyncEngineDelegate {
    weak var delegate: SyncTransportDelegate?

    private let container: CKContainer
    private var engine: CKSyncEngine?
    /// 引擎用手动模式（见 `start`）：上传和重试由这里调度。
    private var sendTask: Task<Void, Never>?
    private var retryDelay: Duration = CloudKitTransport.firstRetryDelay
    private static let sendDebounce: Duration = .seconds(2)
    private static let firstRetryDelay: Duration = .seconds(30)
    private static let maxRetryDelay: Duration = .seconds(600)
    private var fetchHadError = false
    private var reportedUserDeletedZone = false

    init(containerIdentifier: String) {
        container = CKContainer(identifier: containerIdentifier)
    }

    // MARK: - SyncTransport

    func start(stateData: Data?) {
        let serialization = stateData.flatMap { try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
        var configuration = CKSyncEngine.Configuration(
            database: container.privateCloudDatabase,
            stateSerialization: serialization,
            delegate: self
        )
        // 用手动模式。自动模式下，macOS 上的主动拉取会被系统节流：引擎没收到推送时，
        // 「拉取」不联网直接返回，应用关着时别处做的修改，启动后拿不到（2026-12-09 实测）。
        // 手动模式下拉取是即时的；上传和重试由 `scheduleSend` 调度，收到推送时由控制器拉取。
        configuration.automaticallySync = false
        engine = CKSyncEngine(configuration)
        reportedUserDeletedZone = false
    }

    func stop() {
        sendTask?.cancel()
        sendTask = nil
        engine = nil
    }

    func addPending(saves: [RecordRef], deletes: [RecordRef]) {
        let changes = saves.map { CKSyncEngine.PendingRecordZoneChange.saveRecord(CloudRecordMapping.recordID(for: $0)) }
            + deletes.map { CKSyncEngine.PendingRecordZoneChange.deleteRecord(CloudRecordMapping.recordID(for: $0)) }
        guard !changes.isEmpty else { return }
        engine?.state.add(pendingRecordZoneChanges: changes)
        scheduleSend()
    }

    func removePending(saves: [RecordRef], deletes: [RecordRef]) {
        let changes = saves.map { CKSyncEngine.PendingRecordZoneChange.saveRecord(CloudRecordMapping.recordID(for: $0)) }
            + deletes.map { CKSyncEngine.PendingRecordZoneChange.deleteRecord(CloudRecordMapping.recordID(for: $0)) }
        guard !changes.isEmpty else { return }
        engine?.state.remove(pendingRecordZoneChanges: changes)
    }

    func addPendingZoneSave() {
        engine?.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: CloudRecordMapping.zoneID))])
        scheduleSend()
    }

    func addPendingZoneDelete() {
        engine?.state.add(pendingDatabaseChanges: [.deleteZone(CloudRecordMapping.zoneID)])
        scheduleSend()
    }

    /// 有待上传的修改时，等一小会儿再上传（连续修改合成一次）。
    private func scheduleSend(after delay: Duration = CloudKitTransport.sendDebounce) {
        sendTask?.cancel()
        sendTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.sendPendingNow()
        }
    }

    /// 上传；还有没传上去的（网络问题、服务器让稍后再试）就逐步拉长间隔重试，最长 10 分钟一次。
    private func sendPendingNow() async {
        guard let engine else { return }
        try? await sendChanges()
        guard engine === self.engine else { return }
        if engine.state.pendingRecordZoneChanges.isEmpty, engine.state.pendingDatabaseChanges.isEmpty {
            retryDelay = Self.firstRetryDelay
        } else {
            let delay = retryDelay
            retryDelay = min(retryDelay * 2, Self.maxRetryDelay)
            scheduleSend(after: delay)
        }
    }

    // 拉取 / 上传一律放进独立任务（`Task.detached`）里调用引擎。
    // 调用方常常是从引擎回调里开出来的任务（例如第一次同步完成后接着上传），普通的 `Task` 会继承回调的上下文，
    // CloudKit 会把它当成「在回调里等待一个还会回调的引擎调用」，直接终止程序（2026-12-09 真实联调时发现）。
    func fetchChanges() async throws {
        guard let engine else { return }
        try await Task.detached { try await engine.fetchChanges() }.value
    }

    func sendChanges() async throws {
        guard let engine else { return }
        try await Task.detached { try await engine.sendChanges() }.value
    }

    func accountStatus() async -> CloudAccountStatus {
        do {
            switch try await container.accountStatus() {
            case .available: return .available
            case .noAccount: return .noAccount
            case .restricted: return .restricted
            case .temporarilyUnavailable: return .temporarilyUnavailable
            case .couldNotDetermine: return .unknown("无法确定 iCloud 账户状态。")
            @unknown default: return .unknown("未知的 iCloud 账户状态。")
            }
        } catch {
            #if DEBUG
            NSLog("SyTools sync error (account status): \(error as NSError)")
            #endif
            return .unknown(Self.message(for: error))
        }
    }

    // MARK: - CKSyncEngineDelegate

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        // 停止或替换后的旧引擎可能还会发来事件，忽略。
        guard syncEngine === engine, let delegate else { return }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--sync-step") {
            switch event {
            case .fetchedDatabaseChanges(let c): NSLog("SyTools engine: fetchedDatabaseChanges modified=\(c.modifications.map(\.zoneID.zoneName)) deleted=\(c.deletions.map(\.zoneID.zoneName))")
            case .fetchedRecordZoneChanges(let c): NSLog("SyTools engine: fetchedRecordZoneChanges modified=\(c.modifications.count) deleted=\(c.deletions.count)")
            case .sentRecordZoneChanges(let c): NSLog("SyTools engine: sentRecordZoneChanges saved=\(c.savedRecords.count) failed=\(c.failedRecordSaves.count) deleted=\(c.deletedRecordIDs.count)")
            case .sentDatabaseChanges(let c): NSLog("SyTools engine: sentDatabaseChanges saved=\(c.savedZones.map(\.zoneID.zoneName)) failed=\(c.failedZoneSaves.count)")
            case .willFetchChanges: NSLog("SyTools engine: willFetchChanges")
            case .didFetchChanges: NSLog("SyTools engine: didFetchChanges")
            case .willFetchRecordZoneChanges(let c): NSLog("SyTools engine: willFetchRecordZoneChanges \(c.zoneID.zoneName)")
            case .didFetchRecordZoneChanges(let c): NSLog("SyTools engine: didFetchRecordZoneChanges \(c.zoneID.zoneName) error=\(String(describing: c.error))")
            case .accountChange(let c): NSLog("SyTools engine: accountChange \(c.changeType)")
            case .stateUpdate: NSLog("SyTools engine: stateUpdate")
            default: NSLog("SyTools engine: \(event)")
            }
        }
        #endif
        switch event {
        case .stateUpdate(let update):
            if let data = try? JSONEncoder().encode(update.stateSerialization) {
                delegate.transportDidUpdateState(data)
            }

        case .accountChange(let change):
            switch change.changeType {
            case .signIn(let user):
                delegate.transportAccountChanged(.signIn(userID: user.recordName))
            case .signOut:
                delegate.transportAccountChanged(.signOut)
            case .switchAccounts(_, let current):
                delegate.transportAccountChanged(.switchAccounts(userID: current.recordName))
            @unknown default:
                break
            }

        case .fetchedDatabaseChanges(let changes):
            for deletion in changes.deletions where deletion.zoneID == CloudRecordMapping.zoneID {
                switch deletion.reason {
                case .deleted: delegate.transportZoneDeleted(.deleted)
                case .purged: delegate.transportZoneDeleted(.purged)
                case .encryptedDataReset: delegate.transportZoneDeleted(.encryptedDataReset)
                @unknown default: delegate.transportZoneDeleted(.deleted)
                }
            }

        case .fetchedRecordZoneChanges(let changes):
            let modified = changes.modifications.compactMap { CloudRecordMapping.remoteRecord(from: $0.record) }
            let deleted = changes.deletions.compactMap { CloudRecordMapping.ref(for: $0.recordID) }
            delegate.transportFetched(modified: modified, deleted: deleted)

        case .sentDatabaseChanges(let sent):
            if sent.savedZones.contains(where: { $0.zoneID == CloudRecordMapping.zoneID }) {
                delegate.transportZoneSaved()
            }
            for failure in sent.failedZoneSaves where failure.zone.zoneID == CloudRecordMapping.zoneID {
                delegate.transportZoneSaveFailed(Self.message(for: failure.error))
            }
            if sent.deletedZoneIDs.contains(CloudRecordMapping.zoneID) {
                delegate.transportZoneDeleteCompleted(error: nil)
            }
            if let error = sent.failedZoneDeletes[CloudRecordMapping.zoneID] {
                delegate.transportZoneDeleteCompleted(error: Self.message(for: error))
            }

        case .sentRecordZoneChanges(let sent):
            let saved = sent.savedRecords.compactMap { CloudRecordMapping.remoteRecord(from: $0) }
            var failedSaves: [FailedSave] = []
            for failure in sent.failedRecordSaves {
                guard let ref = CloudRecordMapping.ref(for: failure.record.recordID) else { continue }
                failedSaves.append(FailedSave(ref: ref, failure: saveFailure(for: failure.error)))
            }
            let deleted = sent.deletedRecordIDs.compactMap { CloudRecordMapping.ref(for: $0) }
            var failedDeletes: [FailedDelete] = []
            for (recordID, error) in sent.failedRecordDeletes {
                guard let ref = CloudRecordMapping.ref(for: recordID) else { continue }
                failedDeletes.append(FailedDelete(ref: ref, failure: deleteFailure(for: error)))
            }
            delegate.transportSent(saved: saved, failedSaves: failedSaves, deleted: deleted, failedDeletes: failedDeletes)

        case .willFetchChanges:
            fetchHadError = false
            delegate.transportWillFetch()
        case .didFetchRecordZoneChanges(let finished):
            if let error = finished.error, finished.zoneID == CloudRecordMapping.zoneID {
                fetchHadError = true
                if error.code == .userDeletedZone { reportUserDeletedZone() }
            }
        case .didFetchChanges:
            delegate.transportDidFetch(succeeded: !fetchHadError)
        case .willSendChanges:
            delegate.transportWillSend()
        case .didSendChanges:
            delegate.transportDidSend()
        case .willFetchRecordZoneChanges:
            break
        @unknown default:
            break
        }
    }

    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard syncEngine === engine else { return nil }
        let scope = context.options.scope
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { scope.contains($0) }
        guard !pending.isEmpty else { return nil }
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pending) { [weak self] recordID in
            await self?.record(for: recordID, engine: syncEngine)
        }
    }

    // MARK: - 内部

    private func record(for recordID: CKRecord.ID, engine: CKSyncEngine) -> CKRecord? {
        guard let ref = CloudRecordMapping.ref(for: recordID),
              let remote = delegate?.transportRecord(for: ref)
        else {
            // 本机已经没有这条记录：从待发送列表移除，避免引擎反复询问。
            engine.state.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
            return nil
        }
        return CloudRecordMapping.makeRecord(remote)
    }

    private func reportUserDeletedZone() {
        guard !reportedUserDeletedZone else { return }
        reportedUserDeletedZone = true
        delegate?.transportZoneDeleted(.purged)
    }

    private func saveFailure(for error: CKError) -> SaveFailure {
        switch error.code {
        case .serverRecordChanged:
            return .serverRecordChanged(error.serverRecord.flatMap(CloudRecordMapping.remoteRecord(from:)))
        case .unknownItem:
            return .unknownItem
        case .zoneNotFound:
            return .zoneNotFound
        case .userDeletedZone:
            reportUserDeletedZone()
            return .retryLater(Self.message(for: error))
        case .quotaExceeded:
            return .quotaExceeded
        case .batchRequestFailed, .limitExceeded:
            return .resend
        case .networkFailure, .networkUnavailable, .serviceUnavailable, .requestRateLimited, .zoneBusy,
             .notAuthenticated, .accountTemporarilyUnavailable:
            return .retryLater(Self.message(for: error))
        default:
            return .other(Self.message(for: error))
        }
    }

    private func deleteFailure(for error: CKError) -> DeleteFailure {
        switch error.code {
        case .unknownItem:
            return .notFound
        case .zoneNotFound, .userDeletedZone:
            return .zoneNotFound
        case .networkFailure, .networkUnavailable, .serviceUnavailable, .requestRateLimited, .zoneBusy,
             .notAuthenticated, .accountTemporarilyUnavailable, .batchRequestFailed, .limitExceeded:
            return .retryLater(Self.message(for: error))
        default:
            return .other(Self.message(for: error))
        }
    }

    static func message(for error: Error) -> String {
        #if DEBUG
        NSLog("SyTools sync error (transport): \(error as NSError)")
        #endif
        guard let error = error as? CKError else { return error.localizedDescription }
        switch error.code {
        case .notAuthenticated: return "未登录 iCloud。"
        case .networkUnavailable, .networkFailure: return "网络不可用，恢复后会自动同步。"
        case .quotaExceeded: return "iCloud 储存空间已满。"
        case .serviceUnavailable, .zoneBusy: return "iCloud 暂时不可用，稍后会自动重试。"
        case .requestRateLimited: return "同步太频繁，稍后会自动重试。"
        case .permissionFailure, .missingEntitlement: return "App 没有使用 iCloud 的权限。"
        case .accountTemporarilyUnavailable: return "iCloud 账户暂时不可用，请在「系统设置」中检查。"
        case .badContainer: return "iCloud 容器配置有误。"
        case .incompatibleVersion: return "需要更新 SyTools 才能继续同步。"
        default: return error.localizedDescription
        }
    }
}

/// 书签、文件夹、设备 ↔ CKRecord。内容字段使用 CloudKit 的加密字段（端到端加密）。
nonisolated enum CloudRecordMapping {
    static let zoneID = CKRecordZone.ID(zoneName: "Library", ownerName: CKCurrentUserDefaultName)

    private enum Key {
        static let title = "title"
        static let url = "url"
        static let notes = "notes"
        static let tags = "tags"
        static let folderID = "folderID"
        static let starred = "starred"
        static let name = "name"
        static let parentID = "parentID"
        static let symbol = "symbol"
        static let color = "color"
        static let position = "position"
        static let createdAt = "createdAt"
        static let updatedAt = "updatedAt"
        static let stamps = "stamps"
        static let lastSeen = "lastSeen"
        static let usage = "usage"
    }

    /// 记录名带上类型前缀（「Bookmark.<id>」），只凭记录 ID 就能知道是哪种记录。
    static func recordID(for ref: RecordRef) -> CKRecord.ID {
        CKRecord.ID(recordName: "\(ref.kind.rawValue).\(ref.id)", zoneID: zoneID)
    }

    static func ref(for recordID: CKRecord.ID) -> RecordRef? {
        guard recordID.zoneID == zoneID else { return nil }
        let name = recordID.recordName
        guard let dot = name.firstIndex(of: "."), let kind = RecordRef.Kind(rawValue: String(name[..<dot])) else { return nil }
        let id = String(name[name.index(after: dot)...])
        return id.isEmpty ? nil : RecordRef(kind: kind, id: id)
    }

    static func makeRecord(_ remote: RemoteRecord) -> CKRecord {
        let recordID = recordID(for: remote.ref)
        let type = remote.ref.kind.rawValue
        let record: CKRecord
        if let token = remote.token, let base = unarchiveSystemFields(token), base.recordID == recordID, base.recordType == type {
            record = base
        } else {
            record = CKRecord(recordType: type, recordID: recordID)
        }
        let secret = record.encryptedValues
        switch remote.payload {
        case .bookmark(let bookmark):
            secret[Key.title] = bookmark.title
            secret[Key.url] = bookmark.url
            secret[Key.notes] = bookmark.notes
            secret[Key.tags] = bookmark.tags.isEmpty ? nil : bookmark.tags
            record[Key.folderID] = bookmark.folderID
            record[Key.starred] = bookmark.starred
            record[Key.createdAt] = bookmark.createdAt
            record[Key.updatedAt] = bookmark.updatedAt
            record[Key.stamps] = encodeStamps(bookmark.stamps)
        case .folder(let folder):
            secret[Key.name] = folder.name
            record[Key.parentID] = folder.parentID
            record[Key.symbol] = folder.symbol
            record[Key.color] = folder.color
            record[Key.position] = folder.position.map { NSNumber(value: $0) }
            record[Key.createdAt] = folder.createdAt
            record[Key.stamps] = encodeStamps(folder.stamps)
        case .device(let device):
            secret[Key.name] = device.name
            record[Key.lastSeen] = device.lastSeen
            secret[Key.usage] = try? JSONEncoder.sync.encode(device.usage)
        }
        return record
    }

    static func remoteRecord(from record: CKRecord) -> RemoteRecord? {
        guard let ref = ref(for: record.recordID), ref.kind.rawValue == record.recordType else { return nil }
        let secret = record.encryptedValues
        let token = archiveSystemFields(record)
        switch ref.kind {
        case .bookmark:
            let createdAt = record[Key.createdAt] as? Date ?? Date()
            let updatedAt = record[Key.updatedAt] as? Date ?? createdAt
            // 原有字段缺少时间戳时用记录时间补；之后新增的字段缺少时间戳表示从未设置过。
            var stamps = decodeStamps(record[Key.stamps] as? String)
            for field in BookmarkField.original where stamps[field.rawValue] == nil {
                stamps[field.rawValue] = .legacy(updatedAt)
            }
            let bookmark = Bookmark(
                id: ref.id,
                title: secret[Key.title] as? String ?? "",
                url: secret[Key.url] as? String ?? "",
                notes: secret[Key.notes] as? String ?? "",
                folderID: record[Key.folderID] as? String,
                tags: secret[Key.tags] as? [String] ?? [],
                starred: record[Key.starred] as? Bool ?? false,
                createdAt: createdAt,
                updatedAt: updatedAt,
                stamps: stamps
            )
            return RemoteRecord(payload: .bookmark(bookmark), token: token)
        case .folder:
            let createdAt = record[Key.createdAt] as? Date ?? Date()
            var stamps = decodeStamps(record[Key.stamps] as? String)
            for field in FolderField.original where stamps[field.rawValue] == nil {
                stamps[field.rawValue] = .legacy(createdAt)
            }
            let folder = BookmarkFolder(
                id: ref.id,
                name: secret[Key.name] as? String ?? "未命名文件夹",
                parentID: record[Key.parentID] as? String,
                symbol: record[Key.symbol] as? String,
                color: record[Key.color] as? String,
                position: (record[Key.position] as? NSNumber)?.intValue,
                createdAt: createdAt,
                stamps: stamps
            )
            return RemoteRecord(payload: .folder(folder), token: token)
        case .device:
            let usage = (secret[Key.usage] as? Data).flatMap { try? JSONDecoder.sync.decode([String: UsageEntry].self, from: $0) } ?? [:]
            let device = DeviceRecord(
                id: ref.id,
                name: secret[Key.name] as? String ?? "Mac",
                lastSeen: record[Key.lastSeen] as? Date ?? .distantPast,
                usage: usage
            )
            return RemoteRecord(payload: .device(device), token: token)
        }
    }

    static func archiveSystemFields(_ record: CKRecord) -> Data {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return coder.encodedData
    }

    static func unarchiveSystemFields(_ data: Data) -> CKRecord? {
        guard let coder = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        coder.requiresSecureCoding = true
        defer { coder.finishDecoding() }
        return CKRecord(coder: coder)
    }

    private static func encodeStamps(_ stamps: [String: SyncStamp]) -> String? {
        let strings = stamps.mapValues(\.description)
        guard let data = try? JSONSerialization.data(withJSONObject: strings, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func decodeStamps(_ string: String?) -> [String: SyncStamp] {
        guard let data = string?.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String]
        else { return [:] }
        return object.compactMapValues(SyncStamp.init(string:))
    }
}
