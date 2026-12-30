import Foundation

// MARK: - 与传输方式无关的记录

/// 每台设备一条，记录设备名、最后在线时间和这台设备上的打开记录。只由该设备自己写入。
nonisolated struct DeviceRecord: Codable, Sendable, Equatable, Identifiable {
    var id: String
    var name: String
    var lastSeen: Date
    var usage: [String: UsageEntry]
}

/// 设置页设备列表里显示的信息。
nonisolated struct DeviceSummary: Codable, Sendable, Equatable, Identifiable {
    var id: String
    var name: String
    var lastSeen: Date
}

nonisolated enum SyncPayload: Sendable {
    case bookmark(Bookmark)
    case folder(BookmarkFolder)
    case device(DeviceRecord)

    var ref: RecordRef {
        switch self {
        case .bookmark(let bookmark): .bookmark(bookmark.id)
        case .folder(let folder): .folder(folder.id)
        case .device(let device): .device(device.id)
        }
    }
}

/// 云端的一条记录。`token` 是服务器的版本信息（CloudKit 的系统字段），对同步逻辑是不透明的。
nonisolated struct RemoteRecord: Sendable {
    var payload: SyncPayload
    var token: Data?

    var ref: RecordRef { payload.ref }
}

nonisolated enum SaveFailure: Sendable {
    /// 云端版本比本机知道的新。附带云端当前的记录（取不到时为 nil）。
    case serverRecordChanged(RemoteRecord?)
    /// 云端已经没有这条记录（被其他设备删除）。
    case unknownItem
    case zoneNotFound
    /// 网络等临时问题，引擎会自己重试。
    case retryLater(String)
    case quotaExceeded
    /// 批量请求里别的记录失败、或批次超限：原样再传一次。
    case resend
    case other(String)
}

nonisolated struct FailedSave: Sendable {
    var ref: RecordRef
    var failure: SaveFailure
}

nonisolated enum DeleteFailure: Sendable {
    case notFound
    case zoneNotFound
    case retryLater(String)
    case other(String)
}

nonisolated struct FailedDelete: Sendable {
    var ref: RecordRef
    var failure: DeleteFailure
}

nonisolated enum AccountChange: Sendable, Equatable {
    case signIn(userID: String)
    case signOut
    case switchAccounts(userID: String)
}

nonisolated enum ZoneDeletionReason: Sendable, Equatable {
    /// 被某台设备通过 App 删除。
    case deleted
    /// 用户在「系统设置 › iCloud › 管理存储」里删除了 App 数据。
    case purged
    /// iCloud 加密数据被重置（例如重置了钥匙串）。
    case encryptedDataReset
}

nonisolated enum CloudAccountStatus: Sendable, Equatable {
    case available
    case noAccount
    case restricted
    case temporarilyUnavailable
    case unknown(String)
}

/// 需要用户决定的事情。
nonisolated enum SyncDecision: Codable, Sendable, Equatable {
    /// 其他设备一次删除了很多书签。
    case massDeletion(count: Int)
    /// 云端的 SyTools 数据被删除了。
    case cloudDataDeleted
}

// MARK: - 本地保存的同步状态

nonisolated struct JournalEntry: Codable, Sendable, Equatable {
    enum Operation: String, Codable, Sendable {
        case save
        case delete
    }

    var ref: RecordRef
    var operation: Operation
    /// 每次登记都会递增，用来判断上传期间有没有新的修改。
    var generation: Int
    /// 删除发生时的时间戳，用于和其他设备同时的编辑比较先后。
    var stamp: SyncStamp?
}

nonisolated struct SyncPersistentState: Codable, Sendable {
    var isEnabled = true
    /// `CKSyncEngine` 的进度（变更令牌、待发送列表），由引擎提供。
    var engineState: Data?
    /// 当前同步所属的 iCloud 账户（用户记录 ID）。
    var accountID: String?
    /// 这个账户下是否已完成第一次完整拉取和合并。
    var initialFetchDone = false
    var zoneSaved = false
    /// 正在删除云端数据（由本机发起）。
    var expectingZoneDeletion = false
    /// 待上传 / 待删除的记录。键是 `RecordRef.description`。
    var journal: [String: JournalEntry] = [:]
    var generation = 0
    /// 每条记录在云端的版本信息。
    var tokens: [String: Data] = [:]
    /// 已拉取、还没处理的删除（拉取结束后统一检查数量再执行）。
    var incomingDeletions: [RecordRef] = []
    /// 因为数量太多而暂停、等待用户决定的删除。
    var heldDeletions: [RecordRef] = []
    var decision: SyncDecision?
    var devices: [String: DeviceSummary] = [:]
    var lastSyncDate: Date?
    var lastDeviceSave: Date?
    /// 上次同步时这个版本认识的字段（`KnownFields.signature`）。变了说明 App 升级后认识了新字段。
    var fieldSignature: String?
    /// 正在重新完整拉取：完成后检查本机有、云端已经没有的记录。
    var verifyAfterRefetch = false

    init() {}

    private enum CodingKeys: String, CodingKey {
        case isEnabled, engineState, accountID, initialFetchDone, zoneSaved, expectingZoneDeletion, journal, generation
        case tokens, incomingDeletions, heldDeletions, decision, devices, lastSyncDate, lastDeviceSave
        case fieldSignature, verifyAfterRefetch
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        engineState = try c.decodeIfPresent(Data.self, forKey: .engineState)
        accountID = try c.decodeIfPresent(String.self, forKey: .accountID)
        initialFetchDone = try c.decodeIfPresent(Bool.self, forKey: .initialFetchDone) ?? false
        zoneSaved = try c.decodeIfPresent(Bool.self, forKey: .zoneSaved) ?? false
        expectingZoneDeletion = try c.decodeIfPresent(Bool.self, forKey: .expectingZoneDeletion) ?? false
        journal = try c.decodeIfPresent([String: JournalEntry].self, forKey: .journal) ?? [:]
        generation = try c.decodeIfPresent(Int.self, forKey: .generation) ?? 0
        tokens = try c.decodeIfPresent([String: Data].self, forKey: .tokens) ?? [:]
        incomingDeletions = try c.decodeIfPresent([RecordRef].self, forKey: .incomingDeletions) ?? []
        heldDeletions = try c.decodeIfPresent([RecordRef].self, forKey: .heldDeletions) ?? []
        decision = try? c.decodeIfPresent(SyncDecision.self, forKey: .decision)
        devices = try c.decodeIfPresent([String: DeviceSummary].self, forKey: .devices) ?? [:]
        lastSyncDate = try c.decodeIfPresent(Date.self, forKey: .lastSyncDate)
        lastDeviceSave = try c.decodeIfPresent(Date.self, forKey: .lastDeviceSave)
        fieldSignature = try? c.decodeIfPresent(String.self, forKey: .fieldSignature)
        verifyAfterRefetch = (try? c.decodeIfPresent(Bool.self, forKey: .verifyAfterRefetch)) ?? false
    }

    static func load(from url: URL) -> SyncPersistentState {
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder.sync.decode(SyncPersistentState.self, from: data)
        else { return SyncPersistentState() }
        return state
    }

    func save(to url: URL) {
        do {
            let data = try JSONEncoder.sync.encode(self)
            try data.write(to: url, options: .atomic)
        } catch {
            NSLog("SyTools: 保存同步状态失败: \(error)")
        }
    }
}

extension JSONEncoder {
    nonisolated static var sync: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

extension JSONDecoder {
    nonisolated static var sync: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

// MARK: - 按字段合并

/// 合并同一条记录的两个版本：每个字段取时间戳较新的一方。
/// 合并满足交换律、结合律和幂等性，所以合并顺序、重复合并都不影响最终结果。
///
/// 不认识的字段（更新的版本加的）只合并时间戳、取较新的一个，值留在云端记录里不动：
/// 上传时只写认识的字段，CloudKit 不会改动其他字段。这样旧版本上传时不会把新字段的时间戳丢掉，
/// 其他设备上还没上传的新字段修改也不会因此被覆盖。
nonisolated enum FieldMerge {
    struct Outcome<Value> {
        var merged: Value
        /// 本机有比远端更新的字段（需要上传）。
        var localHasNewer: Bool
        /// 合并结果和本机原来的不同。
        var changed: Bool
    }

    static func merge(local: Bookmark?, remote: Bookmark) -> Outcome<Bookmark> {
        guard let local else {
            return Outcome(merged: remote, localHasNewer: false, changed: true)
        }
        var merged = local
        var localHasNewer = false
        for field in BookmarkField.allCases {
            switch decide(local: local.stamp(for: field), remote: remote.stamp(for: field),
                          sameValue: local.hasSameValue(for: field, as: remote),
                          remoteWinsTie: tieValue(remote, field) > tieValue(local, field)) {
            case .takeRemote:
                merged.copyValue(of: field, from: remote)
                merged.stamps[field.rawValue] = remote.stamp(for: field)
            case .keepLocal(let newer):
                if newer { localHasNewer = true }
            }
        }
        mergeUnknownStamps(into: &merged.stamps, remote: remote.stamps, known: knownBookmarkKeys)
        merged.createdAt = min(local.createdAt, remote.createdAt)
        merged.updatedAt = max(local.updatedAt, remote.updatedAt)
        let changed = merged.changedFields(comparedTo: local).isEmpty == false || merged.stamps != local.stamps
            || merged.createdAt != local.createdAt || merged.updatedAt != local.updatedAt
        return Outcome(merged: merged, localHasNewer: localHasNewer, changed: changed)
    }

    static func merge(local: BookmarkFolder?, remote: BookmarkFolder) -> Outcome<BookmarkFolder> {
        guard let local else {
            return Outcome(merged: remote, localHasNewer: false, changed: true)
        }
        var merged = local
        var localHasNewer = false
        for field in FolderField.allCases {
            switch decide(local: local.stamp(for: field), remote: remote.stamp(for: field),
                          sameValue: local.hasSameValue(for: field, as: remote),
                          remoteWinsTie: tieValue(remote, field) > tieValue(local, field)) {
            case .takeRemote:
                merged.copyValue(of: field, from: remote)
                merged.stamps[field.rawValue] = remote.stamp(for: field)
            case .keepLocal(let newer):
                if newer { localHasNewer = true }
            }
        }
        mergeUnknownStamps(into: &merged.stamps, remote: remote.stamps, known: knownFolderKeys)
        merged.createdAt = min(local.createdAt, remote.createdAt)
        let changed = !merged.changedFields(comparedTo: local).isEmpty || merged.stamps != local.stamps
            || merged.createdAt != local.createdAt
        return Outcome(merged: merged, localHasNewer: localHasNewer, changed: changed)
    }

    private enum Decision {
        case takeRemote
        /// 保留本机的值；参数表示本机是否严格更新（需要上传）。
        case keepLocal(newer: Bool)
    }

    private static let knownBookmarkKeys = Set(BookmarkField.allCases.map(\.rawValue))
    private static let knownFolderKeys = Set(FolderField.allCases.map(\.rawValue))

    /// 不认识的字段：时间戳取较新的一个。本机不会因此需要上传（本机没有这些字段的值）。
    private static func mergeUnknownStamps(into stamps: inout [String: SyncStamp], remote: [String: SyncStamp], known: Set<String>) {
        for (key, remoteStamp) in remote where !known.contains(key) {
            if let local = stamps[key], local >= remoteStamp { continue }
            stamps[key] = remoteStamp
        }
    }

    private static func decide(local: SyncStamp?, remote: SyncStamp?, sameValue: Bool, remoteWinsTie: Bool) -> Decision {
        switch (local, remote) {
        case (nil, nil):
            // 两边都没设置过（新增的字段）。值本应都是默认值；万一不同，按值的固定顺序选，保证各设备一致。
            if sameValue { return .keepLocal(newer: false) }
            return remoteWinsTie ? .takeRemote : .keepLocal(newer: true)
        case (nil, .some):
            return .takeRemote
        case (.some, nil):
            return .keepLocal(newer: true)
        case let (l?, r?):
            if r > l { return .takeRemote }
            if l > r { return .keepLocal(newer: true) }
            // 时间戳完全相同但值不同（只可能来自异常数据）：按值的固定顺序选，保证所有设备结果一致。
            if sameValue { return .keepLocal(newer: false) }
            return remoteWinsTie ? .takeRemote : .keepLocal(newer: true)
        }
    }

    private static func tieValue(_ bookmark: Bookmark, _ field: BookmarkField) -> String {
        switch field {
        case .title: bookmark.title
        case .url: bookmark.url
        case .notes: bookmark.notes
        case .folderID: bookmark.folderID ?? ""
        case .tags: bookmark.tags.joined(separator: "\u{1}")
        case .starred: bookmark.starred ? "1" : "0"
        }
    }

    private static func tieValue(_ folder: BookmarkFolder, _ field: FolderField) -> String {
        switch field {
        case .name: folder.name
        case .parentID: folder.parentID ?? ""
        case .symbol: folder.symbol ?? ""
        case .color: folder.color ?? ""
        case .position: folder.position.map(String.init) ?? ""
        }
    }
}

extension RecordRef {
    /// 从 `description`（「Kind/id」）解析。
    nonisolated init?(key: String) {
        guard let slash = key.firstIndex(of: "/"),
              let kind = Kind(rawValue: String(key[..<slash]))
        else { return nil }
        let id = String(key[key.index(after: slash)...])
        guard !id.isEmpty else { return nil }
        self.init(kind: kind, id: id)
    }

    nonisolated var key: String { description }
}
