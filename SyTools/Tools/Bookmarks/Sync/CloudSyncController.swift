import Foundation
import Observation
import Security

/// 同步的传输层。真实环境是 `CKSyncEngine`（`CloudKitTransport`），测试里是模拟服务器。
protocol SyncTransport: AnyObject {
    var delegate: SyncTransportDelegate? { get set }
    func start(stateData: Data?)
    func stop()
    func addPending(saves: [RecordRef], deletes: [RecordRef])
    func removePending(saves: [RecordRef], deletes: [RecordRef])
    func addPendingZoneSave()
    func addPendingZoneDelete()
    func fetchChanges() async throws
    func sendChanges() async throws
    func accountStatus() async -> CloudAccountStatus
}

/// 传输层把云端发生的事情报告给同步控制器。
protocol SyncTransportDelegate: AnyObject {
    func transportDidUpdateState(_ data: Data)
    func transportAccountChanged(_ change: AccountChange)
    func transportWillFetch()
    func transportFetched(modified: [RemoteRecord], deleted: [RecordRef])
    func transportZoneDeleted(_ reason: ZoneDeletionReason)
    func transportDidFetch(succeeded: Bool)
    func transportWillSend()
    /// 上传前构造记录。返回 nil 表示这条已经不需要上传。
    func transportRecord(for ref: RecordRef) -> RemoteRecord?
    func transportSent(saved: [RemoteRecord], failedSaves: [FailedSave], deleted: [RecordRef], failedDeletes: [FailedDelete])
    func transportDidSend()
    func transportZoneSaved()
    func transportZoneSaveFailed(_ message: String)
    func transportZoneDeleteCompleted(error: String?)
}

/// 这个版本的 App 能不能用 iCloud（签名里有没有 CloudKit 权限）。
nonisolated struct CloudAvailability: Sendable, Equatable {
    var isAvailable: Bool
    var containerIdentifier: String?
    var reason: String?

    static let available = CloudAvailability(isAvailable: true, containerIdentifier: nil, reason: nil)

    static func current() -> CloudAvailability {
        guard let task = SecTaskCreateFromSelf(nil) else {
            return CloudAvailability(isAvailable: false, containerIdentifier: nil, reason: "无法读取 App 的签名信息。")
        }
        let services = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil) as? [String] ?? []
        let containers = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil) as? [String] ?? []
        guard services.contains("CloudKit"), let container = containers.first else {
            return CloudAvailability(
                isAvailable: false,
                containerIdentifier: nil,
                reason: "这个版本没有 iCloud 权限：需要用 Apple 开发者账号签名后才能同步。"
            )
        }
        return CloudAvailability(isAvailable: true, containerIdentifier: container, reason: nil)
    }
}

/// 书签的 iCloud 同步。
///
/// - 本机每次修改都记进「待上传列表」（journal），即使同步暂时不可用也不会丢；上传成功后才移除。
/// - 冲突按字段时间戳合并（见 `FieldMerge`）。
/// - 其他设备的删除先记下来，拉取结束后统一处理；一次删除太多时暂停，等用户决定。
/// - 这个类只处理逻辑，和云端的通信交给 `SyncTransport`。
@Observable
final class CloudSyncController: SyncTransportDelegate {
    enum Status: Equatable {
        case off
        case unavailable(String)
        case noAccount(String)
        case syncing
        /// 有修改还没上传（通常是离线，或刚修改、引擎还没发送）。
        case waiting(Int)
        case upToDate
        case error(String)
        case needsDecision
    }

    /// 一次拉取中，其他设备删除的书签超过这个数量就先暂停。
    static let massDeletionThreshold = 20

    private(set) var status: Status = .off
    private(set) var isEnabled: Bool
    private(set) var lastSyncDate: Date?
    private(set) var decision: SyncDecision?
    private(set) var devices: [DeviceSummary] = []
    private(set) var pendingCount = 0
    /// 一次性的提示（例如第一次同步的合并结果）。
    private(set) var notice: String?

    var isAvailable: Bool { availability.isAvailable }
    var currentDeviceID: String { store.device.id }

    @ObservationIgnored private let store: BookmarkStore
    @ObservationIgnored private let stateURL: URL
    @ObservationIgnored private let availability: CloudAvailability
    @ObservationIgnored private let makeTransport: () -> SyncTransport
    @ObservationIgnored private var transport: SyncTransport?
    @ObservationIgnored private var state: SyncPersistentState
    /// 正在上传的记录 → 构造时的 journal 版本号。
    @ObservationIgnored private var inflight: [RecordRef: Int] = [:]
    @ObservationIgnored private var accountStatus: CloudAccountStatus = .available
    @ObservationIgnored private var isFetching = false
    @ObservationIgnored private var isSending = false
    @ObservationIgnored private var lastError: String?
    @ObservationIgnored private var lastFetchStart: Date?
    @ObservationIgnored private var deviceSaveTask: Task<Void, Never>?
    @ObservationIgnored private var deviceSaveDeadline: Date?
    /// 运行期间定时拉取一次，防止推送丢失或被系统节流（引擎用手动模式，不会自己定时拉取）。
    @ObservationIgnored private var periodicFetchTask: Task<Void, Never>?
    static let periodicFetchInterval: Duration = .seconds(600)
    /// 打开次数变化后多久上传一次设备记录。
    @ObservationIgnored var usageSaveDelay: Duration = .seconds(300)

    init(
        store: BookmarkStore,
        stateURL: URL,
        availability: CloudAvailability,
        makeTransport: @escaping () -> SyncTransport
    ) {
        self.store = store
        self.stateURL = stateURL
        self.availability = availability
        self.makeTransport = makeTransport
        let state = SyncPersistentState.load(from: stateURL)
        self.state = state
        self.isEnabled = state.isEnabled
        refreshPublishedState()
    }

    // MARK: - 对外接口

    /// App 启动时调用。
    func start() {
        defer { updateStatus() }
        guard availability.isAvailable, state.isEnabled, state.decision != .cloudDataDeleted else { return }
        bootTransport()
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != state.isEnabled else { return }
        state.isEnabled = enabled
        isEnabled = enabled
        persist()
        if enabled {
            lastError = nil
            start()
        } else {
            stopTransport()
            deviceSaveTask?.cancel()
            deviceSaveTask = nil
            deviceSaveDeadline = nil
        }
        updateStatus()
    }

    /// 「立即同步」：先拉取，再上传全部待上传的修改。
    func syncNow() async {
        guard availability.isAvailable, state.isEnabled else { return }
        lastError = nil
        guard let transport else {
            start()
            return
        }
        if state.initialFetchDone { pushJournalToTransport() }
        await fetch()
        guard state.initialFetchDone, self.transport === transport else { return }
        do {
            try await transport.sendChanges()
        } catch {
            lastError = Self.describe(error)
        }
        updateStatus()
    }

    /// 唤醒、窗口切到前台时调用：距离上次拉取超过 `minimumInterval` 才拉取。
    func fetchIfStale(minimumInterval: TimeInterval = 60) {
        guard transport != nil else { return }
        if let lastFetchStart, Date().timeIntervalSince(lastFetchStart) < minimumInterval { return }
        Task { await fetch() }
    }

    /// 本机修改后由 `BookmarkStore.onChange` 调用。
    func localChanges(_ changes: LocalChangeSet) {
        guard !changes.isEmpty else { return }
        for ref in changes.saved { journalAdd(.save, ref) }
        for ref in changes.deleted { journalAdd(.delete, ref, stamp: changes.stamp) }
        persist()
        if let transport, state.initialFetchDone {
            transport.addPending(saves: Array(changes.saved), deletes: Array(changes.deleted))
        }
        refreshPublishedState()
    }

    /// 本机打开次数变化后调用。设备记录不急着上传，攒一段时间再传。
    func usageDidChange() {
        scheduleDeviceSave(after: usageSaveDelay)
    }

    /// 退出前调用：把还没上传的打开记录登记进待上传列表（下次启动时发送）。
    func prepareForTermination() {
        if deviceSaveTask != nil {
            deviceSaveTask?.cancel()
            deviceSaveTask = nil
            deviceSaveDeadline = nil
            queueDeviceSave()
        }
        persist()
    }

    func resolveMassDeletion(applyDeletions: Bool) {
        guard case .massDeletion = state.decision else { return }
        let held = state.heldDeletions
        state.heldDeletions = []
        if applyDeletions {
            let applicable = held.filter { state.journal[$0.key]?.operation != .save }
            store.makeBackup(label: "before-sync-delete")
            store.applyRemoteDeletions(applicable)
        } else {
            // 保留：重新上传这些书签，其他设备也会恢复它们。
            for ref in held where store.contains(ref) {
                state.tokens.removeValue(forKey: ref.key)
                markForUpload(ref)
            }
        }
        state.decision = nil
        persist()
        updateStatus()
    }

    func resolveCloudDataDeleted(reupload: Bool) {
        guard state.decision == .cloudDataDeleted else { return }
        state.decision = nil
        state.tokens = [:]
        state.zoneSaved = false
        state.incomingDeletions = []
        state.heldDeletions = []
        if reupload {
            state.initialFetchDone = true
            state.journal = [:]
            for ref in store.allRecordRefs { journalAdd(.save, ref) }
            journalAdd(.save, .device(store.device.id))
            persist()
            if transport == nil {
                bootTransport()
            } else {
                transport?.addPendingZoneSave()
                pushJournalToTransport()
            }
            Task { [weak self] in try? await self?.transport?.sendChanges() }
        } else {
            state.initialFetchDone = false
            persist()
            setEnabled(false)
        }
        updateStatus()
    }

    /// 高级：把本机全部数据重新上传一遍（云端缺数据时用）。
    func reuploadAll() {
        guard state.initialFetchDone else { return }
        for ref in store.allRecordRefs { markForUpload(ref) }
        markForUpload(.device(store.device.id))
        persist()
        Task { [weak self] in try? await self?.transport?.sendChanges() }
    }

    /// 高级：删除 iCloud 中的所有 SyTools 数据，然后关闭同步。本地数据不受影响。
    func deleteAllCloudData() async {
        guard let transport else { return }
        state.expectingZoneDeletion = true
        persist()
        transport.addPendingZoneDelete()
        do {
            try await transport.sendChanges()
        } catch {
            state.expectingZoneDeletion = false
            lastError = Self.describe(error)
            persist()
            updateStatus()
        }
    }

    /// 从设备列表移除一台设备（它的打开记录也会一并移除）。
    func removeDevice(id: String) {
        guard id != store.device.id else { return }
        state.devices.removeValue(forKey: id)
        store.removeUsage(deviceID: id)
        journalAdd(.delete, .device(id))
        if let transport, state.initialFetchDone {
            transport.addPending(saves: [], deletes: [.device(id)])
        }
        persist()
        refreshPublishedState()
    }

    func dismissNotice() {
        notice = nil
    }

    // MARK: - 传输层回调

    func transportDidUpdateState(_ data: Data) {
        state.engineState = data
        persist()
    }

    func transportAccountChanged(_ change: AccountChange) {
        switch change {
        case .signIn(let userID):
            if let current = state.accountID, current != userID {
                resetForAccount(userID)
                return
            }
            if state.accountID == nil {
                state.accountID = userID
                persist()
            }
            if !state.initialFetchDone {
                Task { [weak self] in await self?.fetch() }
            }
        case .signOut:
            resetForAccount(nil)
            return
        case .switchAccounts(let userID):
            resetForAccount(userID)
            return
        }
        Task { [weak self] in await self?.refreshAccountStatus() }
    }

    func transportWillFetch() {
        isFetching = true
        lastFetchStart = Date()
        updateStatus()
    }

    func transportFetched(modified: [RemoteRecord], deleted: [RecordRef]) {
        var bookmarks: [Bookmark] = []
        var folders: [BookmarkFolder] = []
        for record in modified {
            let ref = record.ref
            if let token = record.token { state.tokens[ref.key] = token }
            // 同一次拉取里先删除后又出现：以出现为准。
            state.incomingDeletions.removeAll { $0 == ref }
            state.heldDeletions.removeAll { $0 == ref }
            switch record.payload {
            case .bookmark(let bookmark):
                if !shouldSkipBecauseDeletedLocally(ref, remoteLatest: bookmark.latestStamp) {
                    bookmarks.append(bookmark)
                }
            case .folder(let folder):
                if !shouldSkipBecauseDeletedLocally(ref, remoteLatest: folder.latestStamp) {
                    folders.append(folder)
                }
            case .device(let device):
                applyRemoteDevice(device)
            }
        }
        let needsUpload = store.applyRemote(bookmarks: bookmarks, folders: folders)
        for ref in needsUpload { markForUpload(ref) }

        for ref in deleted {
            state.tokens.removeValue(forKey: ref.key)
            switch ref.kind {
            case .device:
                state.devices.removeValue(forKey: ref.id)
                if ref.id == store.device.id {
                    // 本机被其他设备从列表里移除了；本机还在用，重新登记。
                    markForUpload(ref)
                } else {
                    store.removeUsage(deviceID: ref.id)
                }
            case .bookmark, .folder:
                switch state.journal[ref.key]?.operation {
                case .save:
                    // 本机有还没上传的修改：保留这条，之后会在云端重新创建。
                    continue
                case .delete:
                    // 本机也删了：不用再发送删除。
                    state.journal.removeValue(forKey: ref.key)
                    transport?.removePending(saves: [], deletes: [ref])
                case nil:
                    if !state.incomingDeletions.contains(ref) { state.incomingDeletions.append(ref) }
                }
            }
        }
        persist()
        refreshPublishedState()
    }

    func transportZoneDeleted(_ reason: ZoneDeletionReason) {
        state.tokens = [:]
        state.verifyAfterRefetch = false
        state.zoneSaved = false
        state.incomingDeletions = []
        state.heldDeletions = []
        switch reason {
        case .encryptedDataReset:
            // 苹果建议的做法：重新上传本机全部数据。
            transport?.addPendingZoneSave()
            for ref in store.allRecordRefs { markForUpload(ref) }
            markForUpload(.device(store.device.id))
        case .deleted, .purged:
            if state.expectingZoneDeletion { break }
            // 还没完成首次同步：这是区域以前被删除的历史记录（新设备第一次拉取也会收到），
            // 本机没有和云端对应的数据需要保护，重新建区域、照常完成首次同步即可。
            if !state.initialFetchDone {
                transport?.addPendingZoneSave()
                break
            }
            state.decision = .cloudDataDeleted
            state.initialFetchDone = false
            persist()
            // 等用户决定之前暂停同步。在回调之外停止，避免引擎还在处理这次事件。
            Task { [weak self] in self?.stopTransport() }
        }
        persist()
        updateStatus()
    }

    func transportDidFetch(succeeded: Bool) {
        isFetching = false
        if succeeded {
            verifyRecordsAfterRefetch()
            processIncomingDeletions()
            if !state.initialFetchDone, state.decision != .cloudDataDeleted, state.accountID != nil || accountStatus == .available {
                completeFirstSync()
            }
            state.lastSyncDate = Date()
        }
        persist()
        updateStatus()
    }

    func transportWillSend() {
        isSending = true
        updateStatus()
    }

    func transportRecord(for ref: RecordRef) -> RemoteRecord? {
        let payload: SyncPayload
        switch ref.kind {
        case .bookmark:
            guard let bookmark = store.bookmark(id: ref.id) else { return dropSave(ref) }
            payload = .bookmark(bookmark)
        case .folder:
            guard let folder = store.folder(id: ref.id) else { return dropSave(ref) }
            payload = .folder(folder)
        case .device:
            guard ref.id == store.device.id else { return dropSave(ref) }
            payload = .device(DeviceRecord(id: store.device.id, name: store.device.name, lastSeen: Date(), usage: store.localUsage))
            state.lastDeviceSave = Date()
        }
        inflight[ref] = state.journal[ref.key]?.generation
        return RemoteRecord(payload: payload, token: state.tokens[ref.key])
    }

    func transportSent(saved: [RemoteRecord], failedSaves: [FailedSave], deleted: [RecordRef], failedDeletes: [FailedDelete]) {
        for record in saved {
            if let token = record.token { state.tokens[record.ref.key] = token }
            if case .device(let device) = record.payload {
                state.devices[device.id] = DeviceSummary(id: device.id, name: device.name, lastSeen: device.lastSeen)
            }
            completeJournal(record.ref, operation: .save)
        }
        for ref in deleted {
            state.tokens.removeValue(forKey: ref.key)
            completeJournal(ref, operation: .delete)
        }

        var resend: [RecordRef] = []
        for failure in failedSaves {
            let ref = failure.ref
            switch failure.failure {
            case .serverRecordChanged(let server):
                inflight.removeValue(forKey: ref)
                guard let server else {
                    state.tokens.removeValue(forKey: ref.key)
                    resend.append(ref)
                    continue
                }
                if let token = server.token { state.tokens[ref.key] = token }
                if mergeConflictingServerRecord(server) {
                    resend.append(ref)
                } else {
                    completeJournal(ref, operation: .save)
                }
            case .unknownItem:
                // 云端已被其他设备删除，但本机有修改：重新创建。
                inflight.removeValue(forKey: ref)
                state.tokens.removeValue(forKey: ref.key)
                if ref.kind == .device || store.contains(ref) {
                    resend.append(ref)
                } else {
                    completeJournal(ref, operation: .save)
                }
            case .zoneNotFound:
                inflight.removeValue(forKey: ref)
                state.zoneSaved = false
                transport?.addPendingZoneSave()
                resend.append(ref)
            case .retryLater:
                // 记录仍在引擎的待上传列表里，传输层会按退避间隔重试（CloudKitTransport.sendPendingNow）。
                break
            case .resend:
                inflight.removeValue(forKey: ref)
                resend.append(ref)
            case .quotaExceeded:
                inflight.removeValue(forKey: ref)
                lastError = "iCloud 储存空间已满，修改暂时无法上传。"
            case .other(let message):
                inflight.removeValue(forKey: ref)
                lastError = message
            }
        }
        if !resend.isEmpty { transport?.addPending(saves: resend, deletes: []) }

        for failure in failedDeletes {
            switch failure.failure {
            case .notFound, .zoneNotFound:
                state.tokens.removeValue(forKey: failure.ref.key)
                completeJournal(failure.ref, operation: .delete)
            case .retryLater:
                break
            case .other(let message):
                lastError = message
            }
        }

        if !saved.isEmpty || !deleted.isEmpty { state.lastSyncDate = Date() }
        persist()
        refreshPublishedState()
        updateStatus()
    }

    func transportDidSend() {
        isSending = false
        updateStatus()
    }

    func transportZoneSaved() {
        state.zoneSaved = true
        persist()
    }

    func transportZoneSaveFailed(_ message: String) {
        lastError = message
        updateStatus()
    }

    func transportZoneDeleteCompleted(error: String?) {
        guard state.expectingZoneDeletion else { return }
        state.expectingZoneDeletion = false
        if let error {
            lastError = error
            persist()
            updateStatus()
            return
        }
        // 云端已清空：同步进度全部作废，关闭同步。本地数据不动。
        state.tokens = [:]
        state.verifyAfterRefetch = false
        state.journal = [:]
        state.initialFetchDone = false
        state.zoneSaved = false
        state.devices = [:]
        state.incomingDeletions = []
        state.heldDeletions = []
        state.decision = nil
        state.engineState = nil
        notice = "已删除 iCloud 中的 SyTools 数据。"
        persist()
        Task { [weak self] in self?.setEnabled(false) }
    }

    // MARK: - 内部

    private func bootTransport() {
        guard transport == nil else { return }
        prepareRefetchIfFieldsChanged()
        let transport = makeTransport()
        transport.delegate = self
        self.transport = transport
        transport.start(stateData: state.engineState)
        if !state.zoneSaved { transport.addPendingZoneSave() }
        if state.initialFetchDone {
            pushJournalToTransport()
            let dayAgo = Date().addingTimeInterval(-86_400)
            if (state.lastDeviceSave ?? .distantPast) < dayAgo { queueDeviceSave() }
        }
        Task { [weak self] in
            await self?.refreshAccountStatus()
            await self?.fetch()
        }
        periodicFetchTask?.cancel()
        periodicFetchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.periodicFetchInterval)
                guard !Task.isCancelled else { return }
                self?.fetchIfStale(minimumInterval: 300)
            }
        }
        updateStatus()
    }

    /// App 升级后认识了新字段：旧版本没有保存这些字段的值（只保留了时间戳，读取时已丢掉），
    /// 而增量拉取只返回有变化的记录，所以重新完整拉取一次，取回云端的值。
    /// 完整拉取不会报告期间发生的删除，所以拉取完成后另行检查（见 `verifyRecordsAfterRefetch`）。
    private func prepareRefetchIfFieldsChanged() {
        let signature = KnownFields.current.signature
        guard state.fieldSignature != signature else { return }
        if state.engineState != nil, !state.expectingZoneDeletion {
            state.engineState = nil
            // 书签和文件夹的版本信息作废：完整拉取会重新记下云端现有的每一条。
            state.tokens = state.tokens.filter { RecordRef(key: $0.key)?.kind == .device }
            if state.initialFetchDone { state.verifyAfterRefetch = true }
        }
        state.fieldSignature = signature
        persist()
    }

    /// 完整拉取结束后：本机有、云端没有、本机也没有待上传修改的记录，说明已在其他设备上删除。
    /// 按云端删除处理（同样经过大量删除的确认）。
    private func verifyRecordsAfterRefetch() {
        guard state.verifyAfterRefetch else { return }
        state.verifyAfterRefetch = false
        guard state.initialFetchDone else { return }
        for ref in store.allRecordRefs where state.tokens[ref.key] == nil && state.journal[ref.key] == nil {
            if !state.incomingDeletions.contains(ref), !state.heldDeletions.contains(ref) {
                state.incomingDeletions.append(ref)
            }
        }
    }

    private func stopTransport() {
        periodicFetchTask?.cancel()
        periodicFetchTask = nil
        transport?.delegate = nil
        transport?.stop()
        transport = nil
        isFetching = false
        isSending = false
        inflight = [:]
        updateStatus()
    }

    private func resetForAccount(_ userID: String?) {
        state.accountID = userID
        state.tokens = [:]
        state.verifyAfterRefetch = false
        state.initialFetchDone = false
        state.zoneSaved = false
        state.incomingDeletions = []
        state.heldDeletions = []
        state.devices = [:]
        state.engineState = nil
        if state.decision != nil { state.decision = nil }
        // 其他设备的打开记录属于之前的账户。
        for deviceID in store.usage.keys where deviceID != store.device.id {
            store.removeUsage(deviceID: deviceID)
        }
        persist()
        // 引擎的进度属于之前的账户，换一个新的引擎。在回调之外进行。
        Task { [weak self] in
            guard let self else { return }
            self.stopTransport()
            if self.state.isEnabled, self.availability.isAvailable { self.bootTransport() }
        }
    }

    private func refreshAccountStatus() async {
        guard let transport else { return }
        accountStatus = await transport.accountStatus()
        updateStatus()
    }

    private func fetch() async {
        guard let transport, state.decision != .cloudDataDeleted else { return }
        lastFetchStart = Date()
        do {
            try await transport.fetchChanges()
        } catch {
            if !(error is CancellationError) { lastError = Self.describe(error) }
        }
        isFetching = false
        updateStatus()
    }

    /// 本机删除过这条记录：远端在删除之后又被编辑过就保留远端（取消删除），否则跳过。
    private func shouldSkipBecauseDeletedLocally(_ ref: RecordRef, remoteLatest: SyncStamp?) -> Bool {
        guard let entry = state.journal[ref.key], entry.operation == .delete else { return false }
        if let deleteStamp = entry.stamp, let remoteLatest, remoteLatest > deleteStamp {
            state.journal.removeValue(forKey: ref.key)
            transport?.removePending(saves: [], deletes: [ref])
            return false
        }
        return true
    }

    private func applyRemoteDevice(_ device: DeviceRecord) {
        state.devices[device.id] = DeviceSummary(id: device.id, name: device.name, lastSeen: device.lastSeen)
        if device.id == store.device.id {
            if store.mergeOwnRemoteUsage(device.usage), state.journal[RecordRef.device(device.id).key] == nil {
                scheduleDeviceSave(after: usageSaveDelay)
            }
        } else {
            store.applyRemoteUsage(deviceID: device.id, entries: device.usage)
        }
    }

    /// 上传冲突：合并云端版本。返回本机是否还有更新的字段需要再上传。
    private func mergeConflictingServerRecord(_ server: RemoteRecord) -> Bool {
        switch server.payload {
        case .bookmark(let bookmark):
            return store.applyRemote(bookmarks: [bookmark], folders: []).contains(server.ref)
        case .folder(let folder):
            return store.applyRemote(bookmarks: [], folders: [folder]).contains(server.ref)
        case .device(let device):
            // 本机的设备记录只由本机写；云端版本里多出来的打开记录合并进来后再写回。
            _ = store.mergeOwnRemoteUsage(device.usage)
            return true
        }
    }

    private func processIncomingDeletions() {
        var seen = Set<RecordRef>()
        let refs = state.incomingDeletions.filter { seen.insert($0).inserted }
        state.incomingDeletions = []
        let applicable = refs.filter { state.journal[$0.key]?.operation != .save && store.contains($0) }
        guard !applicable.isEmpty else { return }
        let bookmarkCount = applicable.count(where: { $0.kind == .bookmark })
        if bookmarkCount > Self.massDeletionThreshold {
            for ref in applicable where !state.heldDeletions.contains(ref) { state.heldDeletions.append(ref) }
            state.decision = .massDeletion(count: state.heldDeletions.count(where: { $0.kind == .bookmark }))
        } else {
            if bookmarkCount > 0 { store.makeBackup(label: "before-sync-delete") }
            store.applyRemoteDeletions(applicable)
        }
    }

    /// 这个账户下第一次完整拉取完成：合并本机独有的数据，然后开始上传。
    private func completeFirstSync() {
        let serverRefs = Set(state.tokens.keys.compactMap(RecordRef.init(key:)))
        let hadLocalData = !store.bookmarks.isEmpty
        let merged = store.reconcileForFirstSync(serverRefs: serverRefs)
        var uploads = 0
        for ref in store.allRecordRefs where state.tokens[ref.key] == nil {
            journalAdd(.save, ref)
            if ref.kind == .bookmark { uploads += 1 }
        }
        journalAdd(.save, .device(store.device.id))
        state.initialFetchDone = true
        persist()
        pushJournalToTransport()

        let cloudBookmarks = serverRefs.count(where: { $0.kind == .bookmark })
        if hadLocalData, cloudBookmarks > 0 {
            var parts = ["已合并本机和 iCloud 的书签"]
            if uploads > 0 { parts.append("上传 \(uploads) 个") }
            if merged.bookmarks > 0 { parts.append("合并重复 \(merged.bookmarks) 个") }
            notice = parts.joined(separator: "，") + "。"
        }
        Task { [weak self] in try? await self?.transport?.sendChanges() }
    }

    private func pushJournalToTransport() {
        guard let transport else { return }
        let entries = state.journal.values.sorted { $0.generation < $1.generation }
        let saves = entries.filter { $0.operation == .save }.map(\.ref)
        let deletes = entries.filter { $0.operation == .delete }.map(\.ref)
        guard !saves.isEmpty || !deletes.isEmpty else { return }
        transport.addPending(saves: saves, deletes: deletes)
    }

    private func journalAdd(_ operation: JournalEntry.Operation, _ ref: RecordRef, stamp: SyncStamp? = nil) {
        state.generation += 1
        state.journal[ref.key] = JournalEntry(ref: ref, operation: operation, generation: state.generation, stamp: stamp)
    }

    private func markForUpload(_ ref: RecordRef) {
        journalAdd(.save, ref)
        if let transport, state.initialFetchDone {
            transport.addPending(saves: [ref], deletes: [])
        }
    }

    /// 上传成功：如果上传期间这条又被修改过（版本号变了），留在列表里再传一次。
    private func completeJournal(_ ref: RecordRef, operation: JournalEntry.Operation) {
        let sentGeneration = inflight.removeValue(forKey: ref)
        guard let entry = state.journal[ref.key], entry.operation == operation else { return }
        if operation == .delete || sentGeneration == nil || entry.generation == sentGeneration {
            state.journal.removeValue(forKey: ref.key)
        } else {
            transport?.addPending(saves: [ref], deletes: [])
        }
    }

    private func dropSave(_ ref: RecordRef) -> RemoteRecord? {
        if state.journal[ref.key]?.operation == .save {
            state.journal.removeValue(forKey: ref.key)
        }
        return nil
    }

    /// 安排上传本机的设备记录。已有更早的安排就沿用；新的更早就替换掉。
    private func scheduleDeviceSave(after delay: Duration) {
        let seconds = Double(delay.components.seconds) + Double(delay.components.attoseconds) / 1e18
        let deadline = Date().addingTimeInterval(seconds)
        if deviceSaveTask != nil, let existing = deviceSaveDeadline, existing <= deadline { return }
        deviceSaveTask?.cancel()
        deviceSaveDeadline = deadline
        deviceSaveTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.deviceSaveTask = nil
            self.deviceSaveDeadline = nil
            self.queueDeviceSave()
        }
    }

    private func queueDeviceSave() {
        markForUpload(.device(store.device.id))
        persist()
    }

    private func persist() {
        state.save(to: stateURL)
        updateStatus()
    }

    private func refreshPublishedState() {
        if lastSyncDate != state.lastSyncDate { lastSyncDate = state.lastSyncDate }
        if decision != state.decision { decision = state.decision }
        if pendingCount != state.journal.count { pendingCount = state.journal.count }
        var list = Array(state.devices.values)
        if !list.contains(where: { $0.id == store.device.id }) {
            list.append(DeviceSummary(id: store.device.id, name: store.device.name, lastSeen: state.lastDeviceSave ?? Date()))
        }
        list.sort { lhs, rhs in
            if lhs.id == store.device.id { return true }
            if rhs.id == store.device.id { return false }
            return lhs.lastSeen > rhs.lastSeen
        }
        if devices != list { devices = list }
    }

    private func updateStatus() {
        refreshPublishedState()
        let new: Status
        if !availability.isAvailable {
            new = .unavailable(availability.reason ?? "iCloud 不可用。")
        } else if !state.isEnabled {
            new = .off
        } else if state.decision != nil {
            new = .needsDecision
        } else if accountStatus == .noAccount {
            new = .noAccount("未登录 iCloud。")
        } else if accountStatus == .restricted {
            new = .noAccount("iCloud 受到限制（家长控制或设备管理）。")
        } else if isFetching || isSending {
            new = .syncing
        } else if let lastError {
            new = .error(lastError)
        } else if state.initialFetchDone, !state.journal.isEmpty {
            new = .waiting(state.journal.count)
        } else if accountStatus == .temporarilyUnavailable {
            new = .noAccount("iCloud 暂时不可用，请在「系统设置」中检查 Apple 账户。")
        } else {
            new = .upToDate
        }
        if status != new { status = new }
    }

    static func describe(_ error: Error) -> String {
        #if DEBUG
        NSLog("SyTools sync error: \(error as NSError)")
        #endif
        return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
