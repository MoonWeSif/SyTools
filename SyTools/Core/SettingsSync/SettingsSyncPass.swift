import Foundation

/// 有自己合并规则的一类数据（大模型服务列表和 Key）。普通设置用 `SyncedSetting` 就够了。
protocol SettingsSyncParticipant: AnyObject {
    /// 用户正在改，等改完再合并。
    var isBusy: Bool { get }
    /// 打开同步时本机已有的条目。
    var existingIDs: [String] { get }
    /// 把本机的修改记进 `known`。只动本机的记录，没联网也能做。
    func capture(_ pass: SettingsSyncPass)
    /// 和云端合并。
    func merge(_ pass: SettingsSyncPass)
}

/// 合并一次用到的全部东西：云端现在的记录、本机的进度、Key 的存取。
final class SettingsSyncPass {
    var state: SettingsSyncState
    let remote: [String: SettingRecord]
    /// iCloud 钥匙串（用户选了同步 Key 才去读写，删除服务时总要用到）。
    let keys: SyncedKeyStore
    let node: String
    let now: Date
    /// 有的设置正在用，这次没套用，过一会儿再来。
    var needsRetry = false
    /// 还在等 iCloud 钥匙串送来的 Key。
    var waitingKeys: Set<String> = []
    var keyError: String?
    /// 云端不再需要的记录。
    var removals: Set<String> = []
    var notice: String?

    init(state: SettingsSyncState, remote: [String: SettingRecord], keys: SyncedKeyStore, node: String, now: Date) {
        self.state = state
        self.remote = remote
        self.keys = keys
        self.node = node
        self.now = now
        for record in remote.values { observe(record.stamp) }
    }

    /// 打开同步后不久：还可能收到以前留在云端的数据，这时按「第一次合并」处理重复的服务。
    var isFirstMergeWindow: Bool {
        guard let enabledAt = state.enabledAt else { return false }
        return now.timeIntervalSince(enabledAt) < 24 * 3600
    }

    var initialStamp: SyncStamp { .initial(node: node, now: now) }

    func tick() -> SyncStamp {
        var clock = HybridClock(last: state.clock)
        let stamp = clock.tick(node: node, now: now)
        state.clock = stamp
        return stamp
    }

    /// 记下本机的一次修改。
    func recordChange(_ id: String, value: String?) {
        state.known[id] = SettingRecord(stamp: tick(), value: value)
        state.foreign.remove(id)
    }

    func recordDeletion(_ id: String) {
        state.known[id] = SettingRecord(stamp: tick(), value: nil, isDeleted: true)
        state.foreign.remove(id)
    }

    private func observe(_ stamp: SyncStamp) {
        guard !stamp.isInitial else { return }
        var clock = HybridClock(last: state.clock)
        clock.observe(stamp)
        state.clock = clock.last
    }

    // MARK: - 普通设置

    func capture(_ settings: [SyncedSetting]) {
        for setting in settings {
            guard let known = state.known[setting.id] else { continue }
            let local = setting.read()
            if setting.normalize(known.value) != local { recordChange(setting.id, value: local) }
        }
    }

    func merge(_ settings: [SyncedSetting]) {
        for setting in settings {
            let known = state.known[setting.id]
            if let remote = remote[setting.id], !remote.isDeleted,
               known == nil || known!.stamp < remote.stamp || (state.foreign.contains(setting.id) && known!.stamp == remote.stamp) {
                guard !setting.isBusy() else {
                    needsRetry = true
                    continue
                }
                if setting.apply(remote.value) { state.foreign.remove(setting.id) } else { state.foreign.insert(setting.id) }
                // 记套用之后本机实际的值：两台版本不同时，多出来或缺少的选项不算修改。
                state.known[setting.id] = SettingRecord(stamp: remote.stamp, value: setting.read())
            } else if known == nil {
                let local = setting.read()
                state.known[setting.id] = SettingRecord(stamp: local == nil ? .never : initialStamp, value: local)
            }
        }
    }
}
