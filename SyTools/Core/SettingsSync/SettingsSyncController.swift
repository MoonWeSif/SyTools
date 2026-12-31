import Foundation
import Observation

/// 设置同步。默认关闭，每台 Mac 自己打开。
///
/// - 本机的设置和 Key 一直是完整的一份，读写都不经过云端；这里只在两边之间搬运。
/// - 每项设置带修改时间，以后改的为准；大模型服务的合并规则在 `LLMServiceSync`。
/// - API Key 只进 iCloud 钥匙串，不进键值存储，也不写进进度文件和日志。
@Observable
final class SettingsSyncController {
    enum Status: Equatable {
        case off
        case unavailable(String)
        /// 正在确认账户、等第一次下载。
        case connecting
        case noAccount
        /// 没联网，查不到是哪个账户，先不动云端。
        case offline
        case on
        case error(String)
    }

    private(set) var status: Status = .off
    private(set) var isEnabled = false
    private(set) var includesKeys = true
    private(set) var includesHotKeys = false
    private(set) var lastChange: Date?
    /// 还没从 iCloud 钥匙串传到的 Key。
    private(set) var waitingKeys: Set<String> = []
    /// 一次性的提示（换了账户、另一台删了云端数据……）。
    private(set) var notice: String?

    var isAvailable: Bool { availability.isAvailable }

    /// 改动后等一会儿再处理，连续改动合成一次。
    @ObservationIgnored var localDelay: Duration = .seconds(1)
    /// 刚打开时，云端看起来是空的就等一会儿：可能只是还没下载。
    @ObservationIgnored var firstDownloadTimeout: Duration = .seconds(8)
    @ObservationIgnored var retryDelay: Duration = .seconds(30)
    @ObservationIgnored var now: () -> Date = Date.init

    @ObservationIgnored private let availability: SettingsSyncAvailability
    @ObservationIgnored private let stateURL: URL?
    @ObservationIgnored private let node: String
    @ObservationIgnored private let settings: () -> [SyncedSetting]
    @ObservationIgnored private let participants: [SettingsSyncParticipant]
    @ObservationIgnored private let makeCloud: () -> SettingsCloud
    @ObservationIgnored private let keys: SyncedKeyStore
    @ObservationIgnored private(set) var state: SettingsSyncState

    @ObservationIgnored private var cloud: SettingsCloud?
    @ObservationIgnored private var isReady = false
    @ObservationIgnored private var isReconciling = false
    @ObservationIgnored private var keyError: String?
    @ObservationIgnored private var quotaExceeded = false
    @ObservationIgnored private var account: SettingsCloudAccount?
    @ObservationIgnored private var defaultsObserver: NSObjectProtocol?
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var localTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var firstDownload: CheckedContinuation<Void, Never>?

    init(
        availability: SettingsSyncAvailability, stateURL: URL?, node: String,
        settings: @escaping () -> [SyncedSetting], participants: [SettingsSyncParticipant],
        keys: SyncedKeyStore, makeCloud: @escaping () -> SettingsCloud
    ) {
        self.availability = availability
        self.stateURL = stateURL
        self.node = node
        self.settings = settings
        self.participants = participants
        self.keys = keys
        self.makeCloud = makeCloud
        state = SettingsSyncState.load(from: stateURL)
        publish()
    }

    // MARK: - 对外接口

    /// App 启动时调用。
    func start() {
        guard availability.isAvailable, state.isEnabled, cloud == nil else { return publish() }
        let cloud = makeCloud()
        self.cloud = cloud
        cloud.onEvent = { [weak self] in self?.handle($0) }
        cloud.start()
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.localSettingsChanged() }
        }
        connect()
        publish()
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != state.isEnabled, availability.isAvailable else { return }
        notice = nil
        keyError = nil
        quotaExceeded = false
        if enabled {
            state.resetProgress()
            state.isEnabled = true
            state.enabledAt = now()
            state.accountID = nil
            state.epoch = 0
            state.hasSeenCloud = false
            state.mergeCandidates = Set(participants.flatMap(\.existingIDs))
            persist()
            start()
        } else {
            disable(notice: nil)
        }
    }

    /// 关掉只是这台 Mac 不再收发 Key，本机和 iCloud 钥匙串里的都不动。
    func setIncludesKeys(_ included: Bool) {
        guard included != state.includesKeys else { return }
        state.includesKeys = included
        state.keyStamps = [:]
        state.clearedKeys = []
        state.known = state.known.filter { !$0.key.hasPrefix(KeyRecord.prefix) }
        keyError = nil
        persist()
        reconcile()
    }

    func setIncludesHotKeys(_ included: Bool) {
        guard included != state.includesHotKeys else { return }
        state.includesHotKeys = included
        for setting in settings() where setting.isHotKey {
            state.known[setting.id] = nil
            state.foreign.remove(setting.id)
        }
        persist()
        reconcile()
    }

    /// 本机改了一个 Key。
    func keyChanged(_ id: String, isEmpty: Bool) {
        guard state.isEnabled, state.includesKeys, !isReconciling else { return }
        let pass = makePass(remote: [:])
        pass.state.keyStamps[id] = pass.tick()
        if isEmpty { pass.state.clearedKeys.insert(id) } else { pass.state.clearedKeys.remove(id) }
        state = pass.state
        persist()
        localSettingsChanged()
    }

    /// 唤醒、应用切到前台时调用：iCloud 钥匙串有变化时系统不通知，只能自己去看。
    func refresh() {
        guard cloud != nil else { return }
        if isReady { reconcile() } else { connect() }
    }

    /// 退出前把最后的改动记下来。
    func prepareForTermination() {
        guard cloud != nil else { return }
        captureLocalChanges()
        reconcile()
    }

    func dismissNotice() { notice = nil }

    /// 这一条是不是已经和其他 Mac 共用。
    func isSynced(_ recordID: String) -> Bool {
        guard isEnabled, let known = state.known[recordID] else { return false }
        return !known.isDeleted && known.stamp != .never
    }

    /// 清掉 iCloud 里的设置和 Key。所有 Mac 的本机设置和 Key 都留着，其他 Mac 收到后也会关掉同步。
    func deleteCloudData() {
        guard let cloud, isReady else { return }
        let stored = cloud.read()
        let epoch = max(state.epoch, Self.latestEpoch(in: Self.decode(stored))) + 1
        do {
            for id in try keys.ids() { try keys.delete(id) }
        } catch {
            keyError = "没有删掉，请再试一次。\(error.localizedDescription)"
            return publish()
        }
        let pass = makePass(remote: [:])
        cloud.write(SettingRecord(stamp: pass.tick(), value: nil).encoded(epoch: epoch), for: Self.epochKey)
        for key in stored.keys where key != Self.epochKey { cloud.write(nil, for: key) }
        cloud.flush()
        disable(notice: "已从 iCloud 删除，设置同步已关闭。这台 Mac 上的设置和 Key 都还在。")
    }

    // MARK: - 连接

    /// 只用来记「第几批」，删除云端数据时加一。
    static let epochKey = "epoch"

    private func connect() {
        connectTask?.cancel()
        isReady = false
        connectTask = Task { [weak self] in await self?.prepare() }
    }

    /// 确认还是原来的 iCloud 账户，等到云端数据，然后合并。
    func prepare() async {
        guard let cloud else { return }
        let account = await cloud.account()
        guard cloud === self.cloud, !Task.isCancelled else { return }
        self.account = account
        switch account {
        case .none, .unknown:
            publish()
            if account == .unknown { scheduleRetry() }
            return
        case let .available(id):
            if let current = state.accountID, current != id {
                return disable(notice: "这台 Mac 换了 Apple 账户，设置同步已关闭，Key 没有传到新账户。需要的话可以重新打开。")
            }
            state.accountID = id
            persist()
        }
        if !state.hasSeenCloud, cloud.read().isEmpty, firstDownloadTimeout > .zero { await waitForFirstDownload() }
        guard cloud === self.cloud, !Task.isCancelled else { return }
        isReady = true
        reconcile()
    }

    private func waitForFirstDownload() async {
        let timeout = Task { [weak self, firstDownloadTimeout] in
            try? await Task.sleep(for: firstDownloadTimeout)
            self?.finishWaiting()
        }
        await withCheckedContinuation { continuation in
            finishWaiting()
            firstDownload = continuation
        }
        timeout.cancel()
    }

    private func finishWaiting() {
        firstDownload?.resume()
        firstDownload = nil
    }

    private func handle(_ event: SettingsCloudEvent) {
        switch event {
        case .changed:
            quotaExceeded = false
            finishWaiting()
            if isReady { reconcile() }
        case .accountChanged:
            finishWaiting()
            connect()
        case .quotaExceeded:
            quotaExceeded = true
            publish()
        }
    }

    private func disable(notice: String?) {
        cloud?.stop()
        cloud?.onEvent = nil
        cloud = nil
        isReady = false
        account = nil
        finishWaiting()
        for task in [connectTask, localTask, retryTask] { task?.cancel() }
        (connectTask, localTask, retryTask) = (nil, nil, nil)
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        defaultsObserver = nil
        state.resetProgress()
        state.isEnabled = false
        waitingKeys = []
        self.notice = notice
        persist()
        publish()
    }

    // MARK: - 合并

    private func localSettingsChanged() {
        guard cloud != nil, !isReconciling else { return }
        localTask?.cancel()
        localTask = Task { [weak self, localDelay] in
            try? await Task.sleep(for: localDelay)
            guard !Task.isCancelled, let self else { return }
            // 偏好设置里什么变化都会走到这里（窗口位置、打开次数……），没有要同步的就不往下做。
            if self.captureLocalChanges() { self.reconcile() }
        }
    }

    private func makePass(remote: [String: SettingRecord]) -> SettingsSyncPass {
        SettingsSyncPass(state: state, remote: remote, keys: keys, node: node, now: now())
    }

    private var activeSettings: [SyncedSetting] {
        settings().filter { state.includesHotKeys || !$0.isHotKey }
    }

    /// 把本机的修改连同时间记下来（没联网、账户还没确认时也记）。返回有没有新修改。
    @discardableResult
    func captureLocalChanges() -> Bool {
        guard state.isEnabled else { return false }
        let hadUnsentKeys = state.keyStamps != sentKeyStamps
        let before = state.known
        let pass = makePass(remote: [:])
        pass.capture(activeSettings)
        for participant in participants { participant.capture(pass) }
        state = pass.state
        guard state.known != before || hadUnsentKeys else { return false }
        persist()
        return true
    }

    /// 上次合并完时各个 Key 的时间，用来看有没有新改的 Key。
    @ObservationIgnored private var sentKeyStamps: [String: SyncStamp] = [:]

    /// 和云端合并。合并时本机可能多出要上传的（例如保留下来的另一个 Key），接着再来一遍。
    func reconcile() {
        guard state.isEnabled, isReady, cloud != nil, !isReconciling else { return }
        guard !participants.contains(where: \.isBusy) else { return scheduleRetry(after: .seconds(5)) }
        captureLocalChanges()
        for _ in 0..<3 {
            mergeOnce()
            guard cloud != nil, captureLocalChanges() else { break }
        }
    }

    private func mergeOnce() {
        guard let cloud else { return }
        let stored = cloud.read()
        let records = Self.decode(stored)
        let epoch = Self.latestEpoch(in: records)
        if epoch > state.epoch {
            let isRecent = state.enabledAt.map { now().timeIntervalSince($0) < 600 } ?? false
            guard !state.hasSeenCloud, isRecent else { return cloudDataWasDeleted(epoch: epoch) }
            // 刚打开同步，云端以前删除过数据：接着用新的一批。
            state.resetProgress()
            state.epoch = epoch
            state.mergeCandidates = Set(participants.flatMap(\.existingIDs))
        }

        isReconciling = true
        defer { isReconciling = false }
        let current = records.filter { $0.value.epoch == state.epoch && $0.key != Self.epochKey }
        let before = state.known
        let pass = makePass(remote: current)
        pass.merge(activeSettings)
        for participant in participants { participant.merge(pass) }
        if !pass.isFirstMergeWindow { pass.state.mergeCandidates = [] }
        state = pass.state

        var wrote = false
        for (id, record) in state.known where record.stamp != .never {
            if let remote = current[id], remote.stamp >= record.stamp { continue }
            cloud.write(record.encoded(epoch: state.epoch), for: id)
            wrote = true
        }
        for id in pass.removals where current[id] != nil {
            cloud.write(nil, for: id)
            wrote = true
        }
        for (id, record) in records where record.epoch < state.epoch && state.known[id] == nil {
            cloud.write(nil, for: id)
            wrote = true
        }
        if wrote { cloud.flush() }

        if epoch > 0 || records.values.contains(where: { $0.stamp.node != node }) { state.hasSeenCloud = true }
        if wrote || state.known != before { state.lastChange = now() }
        sentKeyStamps = state.keyStamps
        waitingKeys = pass.waitingKeys
        keyError = pass.keyError
        if let text = pass.notice { notice = text }
        persist()
        publish()
        if pass.needsRetry || pass.keyError != nil || !pass.waitingKeys.isEmpty { scheduleRetry() }
    }

    /// 另一台 Mac 删掉了云端的数据：这台停下来，本机的都留着。
    private func cloudDataWasDeleted(epoch: Int) {
        // 对方删的时候这台可能刚好又传了一遍，把旧的清干净。
        for id in (try? keys.ids()) ?? [] {
            if let key = try? keys.read(id), key.epoch < epoch { try? keys.delete(id) }
        }
        if let cloud {
            for (id, record) in Self.decode(cloud.read()) where record.epoch < epoch { cloud.write(nil, for: id) }
            cloud.flush()
        }
        disable(notice: "另一台 Mac 删除了 iCloud 里的设置，这台的设置同步也关闭了。这台 Mac 上的设置和 Key 都还在。")
    }

    private func scheduleRetry(after delay: Duration? = nil) {
        retryTask?.cancel()
        retryTask = Task { [weak self, retryDelay] in
            try? await Task.sleep(for: delay ?? retryDelay)
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }

    private static func decode(_ stored: [String: Data]) -> [String: SettingRecord] {
        stored.compactMapValues { try? JSONDecoder.sync.decode(SettingRecord.self, from: $0) }
    }

    private static func latestEpoch(in records: [String: SettingRecord]) -> Int {
        records.values.map(\.epoch).max() ?? 0
    }

    private func persist() { state.save(to: stateURL) }

    private func publish() {
        isEnabled = state.isEnabled
        includesKeys = state.includesKeys
        includesHotKeys = state.includesHotKeys
        lastChange = state.lastChange
        status = if !availability.isAvailable { .unavailable(SettingsSyncAvailability.unavailableReason) }
            else if !state.isEnabled { .off }
            else if let keyError { .error(keyError) }
            else if quotaExceeded { .error("iCloud 里放设置的空间满了，新的修改传不上去。") }
            else if isReady { .on }
            else if account == SettingsCloudAccount.none { .noAccount }
            else if account == .unknown { .offline }
            else { .connecting }
    }
}
