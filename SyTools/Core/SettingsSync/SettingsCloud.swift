import CloudKit
import Foundation
import Security

// MARK: - 能不能用

/// 这个版本的 App 能不能同步设置（看签名里的权限）。自己编译、没有开发者账号的版本不能。
nonisolated struct SettingsSyncAvailability: Sendable, Equatable {
    var isAvailable: Bool
    /// iCloud 钥匙串用的访问组。
    var accessGroup: String?
    /// 用来确认当前是哪个 iCloud 账户。
    var containerIdentifier: String?

    static let unavailableReason = "这个版本没有 iCloud 权限：需要用 Apple 开发者账号签名后才能同步。"

    static func current() -> SettingsSyncAvailability {
        guard let task = SecTaskCreateFromSelf(nil) else { return SettingsSyncAvailability(isAvailable: false) }
        func entitlement(_ key: String) -> Any? { SecTaskCopyValueForEntitlement(task, key as CFString, nil) }
        let store = entitlement("com.apple.developer.ubiquity-kvstore-identifier") as? String
        let group = (entitlement("keychain-access-groups") as? [String])?.first
        let container = (entitlement("com.apple.developer.icloud-container-identifiers") as? [String])?.first
        return SettingsSyncAvailability(isAvailable: store != nil && group != nil && container != nil, accessGroup: group, containerIdentifier: container)
    }
}

// MARK: - 普通设置

nonisolated enum SettingsCloudAccount: Equatable, Sendable {
    case available(String)
    case none
    /// 暂时查不到（通常是没联网）。
    case unknown
}

nonisolated enum SettingsCloudEvent: Sendable {
    case changed
    case accountChanged
    case quotaExceeded
}

/// 存普通设置的云端。真实环境是 iCloud 键值存储，测试里是模拟的。
protocol SettingsCloud: AnyObject {
    var onEvent: ((SettingsCloudEvent) -> Void)? { get set }
    func start()
    func stop()
    func read() -> [String: Data]
    func write(_ data: Data?, for key: String)
    func flush()
    func account() async -> SettingsCloudAccount
}

/// iCloud 键值存储。系统在后台负责上传、下载；它不是端到端加密的，所以这里不放 Key。
final class UbiquitousSettings: SettingsCloud {
    var onEvent: ((SettingsCloudEvent) -> Void)?
    private let containerIdentifier: String
    private var observers: [NSObjectProtocol] = []
    private var store: NSUbiquitousKeyValueStore { .default }

    init(containerIdentifier: String) {
        self.containerIdentifier = containerIdentifier
    }

    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: store, queue: .main) { [weak self] note in
                let reason = note.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int
                MainActor.assumeIsolated {
                    switch reason {
                    case NSUbiquitousKeyValueStoreAccountChange: self?.onEvent?(.accountChanged)
                    case NSUbiquitousKeyValueStoreQuotaViolationChange: self?.onEvent?(.quotaExceeded)
                    default: self?.onEvent?(.changed)
                    }
                }
            },
            center.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.onEvent?(.accountChanged) }
            },
        ]
        store.synchronize()
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }

    func read() -> [String: Data] {
        store.dictionaryRepresentation.compactMapValues { $0 as? Data }
    }

    func write(_ data: Data?, for key: String) {
        if let data { store.set(data, forKey: key) } else { store.removeObject(forKey: key) }
    }

    func flush() {
        store.synchronize()
    }

    func account() async -> SettingsCloudAccount {
        let container = CKContainer(identifier: containerIdentifier)
        do {
            switch try await container.accountStatus() {
            case .available: return .available(try await container.userRecordID().recordName)
            case .noAccount, .restricted: return .none
            default: return .unknown
            }
        } catch {
            return .unknown
        }
    }
}

// MARK: - API Key

/// 放进 iCloud 钥匙串的一个 Key，带修改时间：苹果只保证几台设备最后一致，没说两边都改过时选哪个。
nonisolated struct SyncedKey: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    var key: String
    var stamp: SyncStamp
    var epoch: Int

    /// 打日志时不会带出 Key。
    var description: String { "SyncedKey(\(stamp), \(key.isEmpty ? "空" : "有内容"))" }
    var debugDescription: String { description }
}

protocol SyncedKeyStore {
    func read(_ id: String) throws -> SyncedKey?
    /// 写完会读回来核对，不一致就报错。
    func write(_ key: SyncedKey, for id: String) throws
    func delete(_ id: String) throws
    func ids() throws -> [String]
}

nonisolated struct KeychainFailure: LocalizedError, Equatable {
    var status: OSStatus
    var action: String

    var errorDescription: String? {
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "错误 \(status)"
        return "\(action) iCloud 钥匙串失败：\(reason)"
    }
}

/// iCloud 钥匙串：端到端加密。用户没打开「密码与钥匙串」时，这里照样能存，只是不会传到其他设备。
struct ICloudKeychain: SyncedKeyStore {
    static let service = "com.syferie.SyTools.settings-sync"
    let accessGroup: String

    private func query(_ id: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrSynchronizable as String: true,
        ]
        if let id { query[kSecAttrAccount as String] = id }
        return query
    }

    func read(_ id: String) throws -> SyncedKey? {
        var query = query(id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainFailure(status: status, action: "读取") }
        // 读不懂就报错，不当成「没有」，免得拿本机的把它盖掉。
        guard let key = try? JSONDecoder.sync.decode(SyncedKey.self, from: data) else { throw KeychainFailure(status: errSecDecode, action: "读取") }
        return key
    }

    func write(_ key: SyncedKey, for id: String) throws {
        let data = try JSONEncoder.sync.encode(key)
        var status = SecItemUpdate(query(id) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query(id)
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = "SyTools 翻译 API Key"
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainFailure(status: status, action: "写入") }
        guard try read(id) == key else { throw KeychainFailure(status: errSecDecode, action: "核对") }
    }

    func delete(_ id: String) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainFailure(status: status, action: "删除") }
    }

    func ids() throws -> [String] {
        var query = query()
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { throw KeychainFailure(status: status, action: "读取") }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }
    }
}
