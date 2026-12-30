import Foundation
import IOKit

/// 一个字段的修改时间戳（混合逻辑时钟）：毫秒时间 + 计数器 + 设备 ID。
/// 比较时先比时间，再比计数器，最后比设备 ID，保证所有设备得出同样的先后。
nonisolated struct SyncStamp: Comparable, Hashable, Sendable, Codable, CustomStringConvertible {
    var millis: Int64
    var counter: Int
    var node: String

    init(millis: Int64, counter: Int = 0, node: String) {
        self.millis = millis
        self.counter = counter
        self.node = node
    }

    /// 旧数据（没有时间戳）迁移时使用：用记录自身的修改时间，所有设备算出来都一样。
    static func legacy(_ date: Date) -> SyncStamp {
        SyncStamp(millis: Int64((date.timeIntervalSince1970 * 1000).rounded()), counter: 0, node: "legacy")
    }

    var date: Date { Date(timeIntervalSince1970: Double(millis) / 1000) }

    static func < (lhs: SyncStamp, rhs: SyncStamp) -> Bool {
        if lhs.millis != rhs.millis { return lhs.millis < rhs.millis }
        if lhs.counter != rhs.counter { return lhs.counter < rhs.counter }
        return lhs.node < rhs.node
    }

    var description: String { "\(millis)-\(counter)-\(node)" }

    init?(string: String) {
        let parts = string.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let millis = Int64(parts[0]), let counter = Int(parts[1]), !parts[2].isEmpty else { return nil }
        self.init(millis: millis, counter: counter, node: String(parts[2]))
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let string = try container.decode(String.self)
        guard let stamp = SyncStamp(string: string) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "无效的时间戳：\(string)")
        }
        self = stamp
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

/// 混合逻辑时钟。本机修改取「当前时间」和「见过的最大时间戳」中较大的，
/// 所以即使本机时间偏慢，看到别人的修改之后做的修改也一定排在后面。
nonisolated struct HybridClock: Sendable, Equatable {
    private(set) var last: SyncStamp?

    init(last: SyncStamp? = nil) {
        self.last = last
    }

    mutating func tick(node: String, now: Date = Date()) -> SyncStamp {
        let wall = Int64((now.timeIntervalSince1970 * 1000).rounded(.down))
        let stamp: SyncStamp
        if let last, last.millis >= wall {
            stamp = SyncStamp(millis: last.millis, counter: last.counter + 1, node: node)
        } else {
            stamp = SyncStamp(millis: wall, counter: 0, node: node)
        }
        last = stamp
        return stamp
    }

    /// 记住远端出现过的时间戳。
    mutating func observe(_ stamp: SyncStamp) {
        guard let current = last else {
            last = stamp
            return
        }
        if stamp.millis > current.millis || (stamp.millis == current.millis && stamp.counter > current.counter) {
            last = stamp
        }
    }
}

/// 一条可同步记录的引用。
nonisolated struct RecordRef: Hashable, Codable, Sendable, CustomStringConvertible {
    enum Kind: String, Codable, Sendable, CaseIterable {
        case bookmark = "Bookmark"
        case folder = "Folder"
        case device = "Device"
    }

    var kind: Kind
    var id: String

    static func bookmark(_ id: String) -> RecordRef { RecordRef(kind: .bookmark, id: id) }
    static func folder(_ id: String) -> RecordRef { RecordRef(kind: .folder, id: id) }
    static func device(_ id: String) -> RecordRef { RecordRef(kind: .device, id: id) }

    var description: String { "\(kind.rawValue)/\(id)" }
}

/// 本机修改产生的待同步变化。
nonisolated struct LocalChangeSet: Sendable, Equatable {
    var saved: Set<RecordRef> = []
    var deleted: Set<RecordRef> = []
    /// 这次修改使用的时间戳（删除时用来和其他设备的编辑比较先后）。
    var stamp: SyncStamp?

    var isEmpty: Bool { saved.isEmpty && deleted.isEmpty }
}

/// 单台设备上某个书签的打开记录。
nonisolated struct UsageEntry: Codable, Hashable, Sendable {
    var count: Int
    var lastOpenedAt: Date?
}

/// 这台 Mac 在同步里的身份。设备 ID 与硬件 UUID 绑定：
/// 用迁移助理把数据搬到另一台 Mac 时会自动换一个新 ID，避免两台机器冒用同一个身份。
nonisolated struct DeviceIdentity: Sendable, Equatable {
    var id: String
    var name: String

    private static let idKey = "sync.deviceID"
    private static let hardwareKey = "sync.deviceHardwareUUID"

    static func current(defaults: UserDefaults = .standard) -> DeviceIdentity {
        let hardware = hardwareUUID() ?? "unknown"
        let name = Host.current().localizedName ?? "Mac"
        if let id = defaults.string(forKey: idKey), !id.isEmpty, defaults.string(forKey: hardwareKey) == hardware {
            return DeviceIdentity(id: id, name: name)
        }
        let id = "d" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16)
        defaults.set(id, forKey: idKey)
        defaults.set(hardware, forKey: hardwareKey)
        return DeviceIdentity(id: id, name: name)
    }

    private static func hardwareUUID() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)
        return value?.takeRetainedValue() as? String
    }
}
