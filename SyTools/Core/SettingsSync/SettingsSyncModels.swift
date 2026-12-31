import Foundation

// 设置同步（设置 › 同步 ›「同步设置」）：普通设置走 iCloud 键值存储，API Key 走 iCloud 钥匙串。
// 每项设置一条记录，带修改时间戳，两台 Mac 都改过时以后改的为准。本机的设置和 Key 一直是完整的一份，
// 云端只是传递用：关掉同步、断网、退回旧版都不影响使用。

extension SyncStamp {
    /// 从来没设置过：比任何一次修改都早，也不会上传。
    nonisolated static let never = SyncStamp(millis: 0, counter: 0, node: "never")

    /// 打开同步时已经有的设置，不知道是什么时候改的：比打开之后的任何修改都早；
    /// 几台 Mac 之间，先打开同步的排在后面（算「更新」），所以后来的 Mac 以云端为准。
    nonisolated static func initial(node: String, now: Date) -> SyncStamp {
        let elapsed = Int64(now.timeIntervalSince1970 * 1000) - 1_700_000_000_000
        return SyncStamp(millis: max(1, 900_000_000_000 - elapsed), counter: 0, node: node)
    }

    /// 是不是 `initial`（真正的修改时间都在 2001 年之后）。
    nonisolated var isInitial: Bool { millis < 1_000_000_000_000 }
}

/// 一项设置在云端的样子。里面不放 API Key。
nonisolated struct SettingRecord: Codable, Equatable, Sendable {
    var stamp: SyncStamp
    /// 云端数据是第几批。「从 iCloud 删除」会加一，旧批次的记录一律不认。
    var epoch = 0
    /// 设置的值（JSON 文字）；nil 表示默认值。
    var value: String?
    var isDeleted = false

    private enum CodingKeys: String, CodingKey {
        case stamp = "t", epoch = "e", value = "v", isDeleted = "d"
    }

    init(stamp: SyncStamp, value: String?, isDeleted: Bool = false) {
        self.stamp = stamp
        self.value = value
        self.isDeleted = isDeleted
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        stamp = try container.decode(SyncStamp.self, forKey: .stamp)
        epoch = try container.decodeIfPresent(Int.self, forKey: .epoch) ?? 0
        value = try container.decodeIfPresent(String.self, forKey: .value)
        isDeleted = try container.decodeIfPresent(Bool.self, forKey: .isDeleted) ?? false
    }

    func encoded(epoch: Int) -> Data? {
        var copy = self
        copy.epoch = epoch
        return try? JSONEncoder.sync.encode(copy)
    }
}

/// 存在本机的同步进度。里面不放 API Key。
nonisolated struct SettingsSyncState: Codable, Equatable, Sendable {
    var isEnabled = false
    var includesKeys = true
    var includesHotKeys = false
    var enabledAt: Date?
    /// 打开同步时的 iCloud 账户。换了账户就停下来，不把 Key 传到新账户。
    var accountID: String?
    var epoch = 0
    /// 见过其他 Mac 或以前留下的云端数据。
    var hasSeenCloud = false
    /// 每项设置最近一次修改或收到的版本。
    var known: [String: SettingRecord] = [:]
    /// 云端的值这个版本读不懂，本机保留着自己的。
    var foreign: Set<String> = []
    /// 本机这份 Key 是什么时候改的。
    var keyStamps: [String: SyncStamp] = [:]
    /// 用户明确清空过的 Key（和「读不出来」区分开，免得把空的传上去）。
    var clearedKeys: Set<String> = []
    /// 服务已删除，还要从 iCloud 钥匙串里删掉的 Key。
    var keyDeletions: Set<String> = []
    /// 打开同步时本机已有的大模型服务：和云端重复的要合并。
    var mergeCandidates: Set<String> = []
    var clock: SyncStamp?
    var lastChange: Date?

    init() {}

    private enum CodingKeys: String, CodingKey {
        case isEnabled, includesKeys, includesHotKeys, enabledAt, accountID, epoch, hasSeenCloud, known, foreign
        case keyStamps, clearedKeys, keyDeletions, mergeCandidates, clock, lastChange
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        includesKeys = try c.decodeIfPresent(Bool.self, forKey: .includesKeys) ?? true
        includesHotKeys = try c.decodeIfPresent(Bool.self, forKey: .includesHotKeys) ?? false
        enabledAt = try c.decodeIfPresent(Date.self, forKey: .enabledAt)
        accountID = try c.decodeIfPresent(String.self, forKey: .accountID)
        epoch = try c.decodeIfPresent(Int.self, forKey: .epoch) ?? 0
        hasSeenCloud = try c.decodeIfPresent(Bool.self, forKey: .hasSeenCloud) ?? false
        known = try c.decodeIfPresent([String: SettingRecord].self, forKey: .known) ?? [:]
        foreign = try c.decodeIfPresent(Set<String>.self, forKey: .foreign) ?? []
        keyStamps = try c.decodeIfPresent([String: SyncStamp].self, forKey: .keyStamps) ?? [:]
        clearedKeys = try c.decodeIfPresent(Set<String>.self, forKey: .clearedKeys) ?? []
        keyDeletions = try c.decodeIfPresent(Set<String>.self, forKey: .keyDeletions) ?? []
        mergeCandidates = try c.decodeIfPresent(Set<String>.self, forKey: .mergeCandidates) ?? []
        clock = try c.decodeIfPresent(SyncStamp.self, forKey: .clock)
        lastChange = try c.decodeIfPresent(Date.self, forKey: .lastChange)
    }

    /// 重新和云端合并一遍（刚打开同步，或云端换了一批数据）。
    mutating func resetProgress() {
        known = [:]
        foreign = []
        keyStamps = [:]
        clearedKeys = []
        keyDeletions = []
        mergeCandidates = []
    }

    /// 读不出来就当没打开过：不会误传、误删任何东西。
    static func load(from url: URL?) -> SettingsSyncState {
        guard let url, let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder.sync.decode(SettingsSyncState.self, from: data)
        else { return SettingsSyncState() }
        return state
    }

    func save(to url: URL?) {
        guard let url else { return }
        do {
            try JSONEncoder.sync.encode(self).write(to: url, options: .atomic)
        } catch {
            NSLog("SyTools: 保存设置同步的进度失败: \(error)")
        }
    }
}

/// 「有没有 Key」的记录（不含 Key 本身）：另一台 Mac 据此知道 Key 是不是还在路上。
nonisolated enum KeyRecord {
    static let prefix = "key."
    static func id(_ key: String) -> String { prefix + key }
}
