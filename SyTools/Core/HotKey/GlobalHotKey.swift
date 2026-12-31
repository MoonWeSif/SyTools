import AppKit
import Carbon.HIToolbox
import Observation

/// Carbon 全局快捷键的轻量封装。系统原生 API，无需辅助功能权限。
final class GlobalHotKeyCenter {
    static let shared = GlobalHotKeyCenter()

    private var actions: [UInt32: () -> Void] = [:]
    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var nextID: UInt32 = 1
    private var handlerInstalled = false
    private let signature: OSType = 0x5359_544C // "SYTL"

    /// 注册成功返回 token；若组合已被其他应用占用则返回 nil。
    func register(_ combo: KeyCombo, action: @escaping () -> Void) -> UInt32? {
        installHandlerIfNeeded()
        let id = nextID
        nextID += 1
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            combo.keyCode, combo.modifiers,
            EventHotKeyID(signature: signature, id: id),
            GetApplicationEventTarget(), 0, &ref
        )
        guard status == noErr, let ref else { return nil }
        refs[id] = ref
        actions[id] = action
        return id
    }

    func unregister(_ id: UInt32) {
        if let ref = refs.removeValue(forKey: id) {
            UnregisterEventHotKey(ref)
        }
        actions[id] = nil
    }

    fileprivate func fire(_ id: UInt32) {
        actions[id]?()
    }

    private func installHandlerIfNeeded() {
        guard !handlerInstalled else { return }
        handlerInstalled = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), hotKeyEventHandler, 1, &spec, nil, nil)
    }
}

private nonisolated func hotKeyEventHandler(
    _ next: EventHandlerCallRef?, _ event: EventRef?, _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
        nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID
    )
    guard status == noErr else { return status }
    let id = hotKeyID.id
    // Carbon 事件在主线程分发。
    MainActor.assumeIsolated {
        GlobalHotKeyCenter.shared.fire(id)
    }
    return noErr
}

/// 快捷键设置存在哪里（单元测试用内存里的字典）。
struct HotKeyStorage {
    var read: (String) -> String?
    var write: (String, String) -> Void

    static let userDefaults = HotKeyStorage(
        read: { UserDefaults.standard.string(forKey: $0) },
        write: { UserDefaults.standard.set($1, forKey: $0) }
    )
}

/// 一个可以在设置里修改的全局快捷键。
struct HotKeyDefinition: Identifiable {
    let id: String
    /// 设置里的分组标题，例如「启动器」「书签」。
    let group: String
    let title: String
    /// 默认组合；nil 表示默认不设，由用户自己录制。
    let defaultCombo: KeyCombo?
    let action: () -> Void
}

/// 管理应用里所有的全局快捷键，并持久化用户设置。
/// 每个工具在启动时登记自己的快捷键（`define`）；设置页按分组统一列出。
@Observable
final class HotKeyManager {
    static let launcherID = "launcher"

    private(set) var definitions: [HotKeyDefinition] = []
    /// 当前生效的组合；没有条目表示未设置。
    private(set) var combos: [String: KeyCombo] = [:]
    /// 注册失败（被其他应用占用，或和本应用里另一个快捷键重复）的快捷键。
    private(set) var failedIDs: Set<String> = []

    @ObservationIgnored private var tokens: [String: UInt32] = [:]
    /// 正在录制快捷键。
    @ObservationIgnored private(set) var isPaused = false
    @ObservationIgnored private let storage: HotKeyStorage
    @ObservationIgnored private let register: (KeyCombo, @escaping () -> Void) -> UInt32?
    @ObservationIgnored private let unregister: (UInt32) -> Void

    /// 单元测试传入假的注册函数，免得真的注册全局快捷键、抢走正在用的 ⌥Space。
    init(
        storage: HotKeyStorage = .userDefaults,
        register: @escaping (KeyCombo, @escaping () -> Void) -> UInt32? = { GlobalHotKeyCenter.shared.register($0, action: $1) },
        unregister: @escaping (UInt32) -> Void = { GlobalHotKeyCenter.shared.unregister($0) }
    ) {
        self.storage = storage
        self.register = register
        self.unregister = unregister
    }

    var launcherCombo: KeyCombo? { combos[Self.launcherID] }

    /// 登记全部快捷键并注册。再次调用会替换之前的登记。
    func define(_ definitions: [HotKeyDefinition]) {
        unregisterAll()
        self.definitions = definitions
        var loaded: [String: KeyCombo] = [:]
        for definition in definitions {
            if let combo = storedCombo(for: definition) { loaded[definition.id] = combo }
        }
        combos = loaded
        registerAll()
    }

    func combo(for id: String) -> KeyCombo? { combos[id] }

    /// 修改（或清除）一个快捷键，立即生效并保存。
    func setCombo(_ combo: KeyCombo?, for id: String) {
        guard let definition = definitions.first(where: { $0.id == id }), combos[id] != combo else { return }
        combos[id] = combo
        storage.write(Self.storageKey(for: definition.id), combo?.rawValue ?? "")
        guard !isPaused else { return }
        registerAll()
    }

    /// 本应用里用了同一个组合的另一个快捷键（排在前面的那个先注册成功）。
    func duplicate(of id: String) -> HotKeyDefinition? {
        guard let combo = combos[id] else { return nil }
        return definitions.first { $0.id != id && combos[$0.id] == combo }
    }

    /// 录制新快捷键时暂停全部，避免按下已有的组合直接触发。
    func pause() {
        isPaused = true
        unregisterAll()
    }

    func resume() {
        isPaused = false
        registerAll()
    }

    // MARK: -

    static func storageKey(for id: String) -> String {
        id == launcherID ? SettingsKey.launcherHotKey : SettingsKey.hotKey(id)
    }

    /// 没存过 → 默认值；存的是空字符串 → 用户清除了；否则按存的组合。
    private func storedCombo(for definition: HotKeyDefinition) -> KeyCombo? {
        guard let raw = storage.read(Self.storageKey(for: definition.id)) else { return definition.defaultCombo }
        return raw.isEmpty ? nil : KeyCombo(rawValue: raw)
    }

    private func registerAll() {
        unregisterAll()
        var failed = Set<String>()
        var used = Set<KeyCombo>()
        for definition in definitions {
            guard let combo = combos[definition.id] else { continue }
            // 和排在前面的快捷键重复：不注册，设置里提示。
            guard used.insert(combo).inserted else {
                failed.insert(definition.id)
                continue
            }
            let action = definition.action
            if let token = register(combo, action) {
                tokens[definition.id] = token
            } else {
                failed.insert(definition.id)
            }
        }
        failedIDs = failed
    }

    private func unregisterAll() {
        for token in tokens.values {
            unregister(token)
        }
        tokens.removeAll()
    }
}
