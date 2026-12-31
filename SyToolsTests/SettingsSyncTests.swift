import Foundation
import Testing
@testable import SyTools

/// 模拟的 iCloud：键值存储和钥匙串各一份，几台「Mac」共用。
private final class FakeICloud {
    var values: [String: Data] = [:]
    var keys: [String: SyncedKey] = [:]
    var accountID = "user-1"
}

/// 一台 Mac 看到的键值存储：离线时写在本地，联网后以最后写到服务器的为准（和真实的一样，不看时间先后）。
private final class FakeSettingsCloud: SettingsCloud {
    var onEvent: ((SettingsCloudEvent) -> Void)?
    let server: FakeICloud
    var isOnline = true
    var accountOverride: SettingsCloudAccount?
    private var cache: [String: Data] = [:]
    private var unsent: [String: Data?] = [:]

    init(server: FakeICloud) { self.server = server }

    func start() { exchange() }
    func stop() {}
    func read() -> [String: Data] { cache }
    func write(_ data: Data?, for key: String) {
        cache[key] = data
        unsent[key] = .some(data)
    }
    func flush() { exchange() }
    func account() async -> SettingsCloudAccount { accountOverride ?? .available(server.accountID) }

    func exchange() {
        guard isOnline else { return }
        for (key, data) in unsent { server.values[key] = data }
        unsent = [:]
        cache = server.values
    }
}

/// 一台 Mac 看到的 iCloud 钥匙串。
private final class FakeKeychain: SyncedKeyStore {
    let server: FakeICloud
    /// 没打开「密码与钥匙串」，或者还没传到。
    var isDelivering = true
    var failure: KeychainFailure?
    private var local: [String: SyncedKey] = [:]

    init(server: FakeICloud) { self.server = server }

    func read(_ id: String) throws -> SyncedKey? {
        if let failure { throw failure }
        return isDelivering ? server.keys[id] : local[id]
    }
    func write(_ key: SyncedKey, for id: String) throws {
        if let failure { throw failure }
        if isDelivering { server.keys[id] = key } else { local[id] = key }
    }
    func delete(_ id: String) throws {
        if let failure { throw failure }
        if isDelivering { server.keys[id] = nil } else { local[id] = nil }
    }
    func ids() throws -> [String] {
        if let failure { throw failure }
        return Array(isDelivering ? server.keys.keys : local.keys)
    }
}

/// 只在内存里的偏好设置，不在「偏好设置」目录里留文件。
private final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    init() { super.init(suiteName: nil)! }
    override func object(forKey key: String) -> Any? { values[key] }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
}

/// 一台模拟的 Mac：自己的设置、登录钥匙串、快捷键和同步控制器。
private final class FakeMac {
    static var clock = Date(timeIntervalSince1970: 1_800_000_000)

    let name: String
    let defaults: UserDefaults
    let memory = MemoryLLMStorage()
    let store: LLMServiceStore
    let cloud: FakeSettingsCloud
    let keychain: FakeKeychain
    let hotKeys: HotKeyManager
    let sync: SettingsSyncController
    var isConverting = false

    init(_ name: String, server: FakeICloud, services: [(LLMService, String)] = [], extra: [SyncedSetting] = [], available: Bool = true) {
        self.name = name
        let defaults = MemoryDefaults()
        self.defaults = defaults
        if !services.isEmpty {
            memory.servicesData = try? JSONEncoder().encode(services.map(\.0))
            for (service, key) in services where !key.isEmpty { memory.keys[service.keychainAccount] = key }
        }
        store = LLMServiceStore(storage: memory.storage)
        let cloud = FakeSettingsCloud(server: server)
        self.cloud = cloud
        keychain = FakeKeychain(server: server)
        var hotKeyValues: [String: String] = [:]
        let hotKeys = HotKeyManager(
            storage: HotKeyStorage(read: { hotKeyValues[$0] }, write: { hotKeyValues[$0] = $1 }), register: { _, _ in 1 }, unregister: { _ in }
        )
        hotKeys.define([
            HotKeyDefinition(id: HotKeyManager.launcherID, group: "启动器", title: "打开启动器", defaultCombo: .defaultLauncher) {},
            HotKeyDefinition(id: "other", group: "书签", title: "没有默认", defaultCombo: nil) {},
        ])
        self.hotKeys = hotKeys
        var busy: () -> Bool = { false }
        sync = SettingsSyncController(
            availability: SettingsSyncAvailability(isAvailable: available), stateURL: nil, node: name,
            settings: {
                var trigger = SyncedSetting.choice(TranslateSettings.llmTriggerKey, default: TranslateLLMTrigger.pause, in: defaults)
                trigger.isBusy = { busy() }
                return [
                    .preference(TranslateSettings.firstLanguageKey, default: "zh-Hans", in: defaults),
                    .preference(TranslateSettings.autoCopyKey, default: false, in: defaults),
                    trigger,
                ] + extra + AppServices.hotKeySettings(hotKeys)
            },
            participants: [LLMServiceSync(store: store)], keys: keychain, makeCloud: { cloud }
        )
        // 测试里由 `exchange` 推着走，不靠计时。
        sync.localDelay = .seconds(3600)
        sync.retryDelay = .seconds(3600)
        sync.firstDownloadTimeout = .zero
        sync.now = { Self.clock }
        store.onKeyChange = { [weak sync] id, isEmpty in sync?.keyChanged(id.uuidString, isEmpty: isEmpty) }
        busy = { [weak self] in self?.isConverting ?? false }
    }

    static func later(_ seconds: TimeInterval = 60) { clock += seconds }

    func enable() async {
        Self.later()
        sync.setEnabled(true)
        await sync.prepare()
        cloud.exchange()
    }

    /// 联网交换一次，再合并。
    func exchange() {
        sync.captureLocalChanges()
        cloud.exchange()
        sync.reconcile()
        cloud.exchange()
    }

    func set(_ value: Any?, _ key: String) {
        Self.later()
        defaults.set(value, forKey: key)
        sync.captureLocalChanges()
    }

    var firstLanguage: String? { defaults.string(forKey: TranslateSettings.firstLanguageKey) }
    var names: [String] { store.services.map(\.name) }
    func key(_ service: LLMService) -> String { store.apiKey(for: service) }
    func service(_ id: UUID) -> LLMService? { store.services.first { $0.id == id } }
}

private func settle(_ macs: FakeMac...) {
    for _ in 0..<4 { for mac in macs { mac.exchange() } }
}

private func service(_ provider: String, name: String? = nil, url: String? = nil, model: String? = nil) -> LLMService {
    var service = LLMService(provider: LLMProvider.find(provider))
    if let name { service.name = name }
    if let url { service.baseURL = url }
    if let model { service.model = model }
    return service
}

@Suite("设置同步：普通设置", .serialized)
struct SettingsSyncPreferenceTests {
    @Test func offByDefaultAndUploadsNothing() {
        let cloud = FakeICloud()
        let mac = FakeMac("a", server: cloud, services: [(service("deepseek"), "sk-secret")])
        mac.set("ja", TranslateSettings.firstLanguageKey)
        mac.sync.start()
        mac.exchange()
        #expect(mac.sync.status == .off)
        #expect(cloud.values.isEmpty)
        #expect(cloud.keys.isEmpty)
    }

    @Test func unavailableWithoutEntitlement() async {
        let cloud = FakeICloud()
        let mac = FakeMac("a", server: cloud, available: false)
        await mac.enable()
        #expect(!mac.sync.isEnabled)
        #expect(mac.sync.status == .unavailable(SettingsSyncAvailability.unavailableReason))
        #expect(cloud.values.isEmpty)
    }

    @Test func secondMacTakesCloudAndFillsGaps() async {
        let cloud = FakeICloud()
        let a = FakeMac("a", server: cloud), b = FakeMac("b", server: cloud)
        a.set("ja", TranslateSettings.firstLanguageKey)
        b.set("fr", TranslateSettings.firstLanguageKey) // b 改得更晚，但那时还没打开同步
        b.set(true, TranslateSettings.autoCopyKey)
        await a.enable()
        await b.enable()
        settle(a, b)
        #expect(b.firstLanguage == "ja")
        #expect(a.firstLanguage == "ja")
        #expect(a.defaults.bool(forKey: TranslateSettings.autoCopyKey)) // 云端没有的用 b 的补上
        #expect(a.sync.status == .on)
    }

    @Test func laterChangeWinsEvenIfItArrivesFirst() async {
        let cloud = FakeICloud()
        let a = FakeMac("a", server: cloud), b = FakeMac("b", server: cloud)
        await a.enable()
        await b.enable()
        settle(a, b)
        a.cloud.isOnline = false
        a.set("ja", TranslateSettings.firstLanguageKey)
        b.set("fr", TranslateSettings.firstLanguageKey)
        settle(b)
        // a 后联网，它较早的修改会先盖到服务器上，最后仍应以 b 的为准。
        a.cloud.isOnline = true
        settle(a, b)
        #expect(a.firstLanguage == "fr")
        #expect(b.firstLanguage == "fr")
    }

    @Test func differentSettingsChangedOnBothMacsAreBothKept() async {
        let cloud = FakeICloud()
        let a = FakeMac("a", server: cloud), b = FakeMac("b", server: cloud)
        await a.enable()
        await b.enable()
        settle(a, b)
        a.cloud.isOnline = false
        a.set("ja", TranslateSettings.firstLanguageKey)
        b.set(TranslateLLMTrigger.enterOnly.rawValue, TranslateSettings.llmTriggerKey)
        settle(b)
        a.cloud.isOnline = true
        settle(a, b)
        for mac in [a, b] {
            #expect(mac.firstLanguage == "ja")
            #expect(mac.defaults.string(forKey: TranslateSettings.llmTriggerKey) == "enterOnly")
        }
    }

    @Test func resettingToDefaultIsSynced() async {
        let cloud = FakeICloud()
        let a = FakeMac("a", server: cloud), b = FakeMac("b", server: cloud)
        a.set("ja", TranslateSettings.firstLanguageKey)
        await a.enable()
        await b.enable()
        settle(a, b)
        #expect(b.firstLanguage == "ja")
        a.set("zh-Hans", TranslateSettings.firstLanguageKey)
        settle(a, b)
        #expect(b.firstLanguage == nil)
    }

    @Test func unreadableValueKeepsLocalUntilChanged() async throws {
        let cloud = FakeICloud()
        let a = FakeMac("a", server: cloud), b = FakeMac("b", server: cloud)
        b.set(TranslateLLMTrigger.longPause.rawValue, TranslateSettings.llmTriggerKey)
        await a.enable()
        await b.enable()
        settle(a, b)
        // 更新的版本存了这个版本不认识的选项。
        FakeMac.later()
        let future = SettingRecord(stamp: SyncStamp(millis: Int64(FakeMac.clock.timeIntervalSince1970 * 1000), node: "new"), value: "\"whenIdle\"")
        cloud.values[TranslateSettings.llmTriggerKey] = future.encoded(epoch: 0)
        settle(a, b)
        #expect(b.defaults.string(forKey: TranslateSettings.llmTriggerKey) == "longPause")
        // 没有把云端的盖掉。
        let stored = try JSONDecoder.sync.decode(SettingRecord.self, from: #require(cloud.values[TranslateSettings.llmTriggerKey]))
        #expect(stored.value == "\"whenIdle\"")
        // 用户在这台重新选了，就以新选的为准。
        b.set(TranslateLLMTrigger.enterOnly.rawValue, TranslateSettings.llmTriggerKey)
        settle(a, b)
        #expect(a.defaults.string(forKey: TranslateSettings.llmTriggerKey) == "enterOnly")
    }

    @Test func missingOptionsKeepLocalValues() {
        var options = VideoOptions()
        options.gifFPS = 24
        let setting = SyncedSetting(id: "video", default: VideoOptions()) { options } set: { options = $0 }
        #expect(setting.apply(#"{"compression":"small","addedLater":true}"#))
        #expect(options.compression == .small)
        #expect(options.gifFPS == 24)
        #expect(!setting.apply(#"{"compression":"未知"}"#))
        #expect(options.compression == .small)
        #expect(setting.apply(nil))
        #expect(options == VideoOptions())
        #expect(setting.read() == nil)
    }

    @Test func busySettingWaits() async {
        let cloud = FakeICloud()
        let a = FakeMac("a", server: cloud), b = FakeMac("b", server: cloud)
        await a.enable()
        await b.enable()
        settle(a, b)
        b.isConverting = true
        a.set(TranslateLLMTrigger.enterOnly.rawValue, TranslateSettings.llmTriggerKey)
        settle(a, b)
        #expect(b.defaults.string(forKey: TranslateSettings.llmTriggerKey) == nil)
        b.isConverting = false
        settle(b)
        #expect(b.defaults.string(forKey: TranslateSettings.llmTriggerKey) == "enterOnly")
    }

    @Test func hotKeysOnlyWhenIncluded() async {
        let cloud = FakeICloud()
        let a = FakeMac("a", server: cloud), b = FakeMac("b", server: cloud)
        let combo = KeyCombo(keyCode: 11, modifiers: 256)
        a.hotKeys.setCombo(combo, for: "other")
        a.hotKeys.setCombo(nil, for: HotKeyManager.launcherID)
        await a.enable()
        await b.enable()
        settle(a, b)
        #expect(b.hotKeys.combo(for: "other") == nil)
        a.sync.setIncludesHotKeys(true)
        settle(a, b)
        #expect(b.hotKeys.combo(for: "other") == nil)
        b.sync.setIncludesHotKeys(true)
        settle(a, b)
        #expect(b.hotKeys.combo(for: "other") == combo)
        #expect(b.hotKeys.combo(for: HotKeyManager.launcherID) == nil) // 清除也同步
    }

    @Test func convertSettingsFollowTheirCategory() {
        let model = ConvertModel(defaults: MemoryDefaults(), detectTools: false, persistsSettings: false)
        let settings = Dictionary(uniqueKeysWithValues: AppServices.convertSettings(model).map { ($0.id, $0) })
        #expect(settings.values.allSatisfy { $0.read() == nil })
        model.options.video.removeAudio = true
        #expect(settings["convert.options.video"]?.read() != nil)
        #expect(settings["convert.options.image"]?.read() == nil)
        #expect(settings["convert.format.image"]?.apply("\"\(OutputFormat.png.id)\"") == true)
        #expect(model.formats[.image] == .png)
        #expect(settings["convert.format.image"]?.apply("\"\(OutputFormat.imagePDF.id)\"") == false)
        #expect(settings["convert.format.audio"]?.apply("\"\(OutputFormat.png.id)\"") == false)
    }
}

@Suite("设置同步：大模型服务和 Key", .serialized)
struct SettingsSyncServiceTests {
    @Test func serviceAndKeyReachTheOtherMac() async {
        let cloud = FakeICloud()
        let mine = service("deepseek", model: "deepseek-flash")
        let a = FakeMac("a", server: cloud, services: [(mine, "sk-one")])
        let b = FakeMac("b", server: cloud) // 只有自动放的、没填 Key 的 DeepSeek
        await a.enable()
        await b.enable()
        settle(a, b)
        #expect(b.store.services == [mine])
        #expect(b.key(mine) == "sk-one")
        #expect(a.store.services == [mine])
        #expect(a.memory.keys[mine.keychainAccount] == "sk-one") // 原来的一直在
        // Key 只在钥匙串里。
        for data in cloud.values.values { #expect(!String(decoding: data, as: UTF8.self).contains("sk-one")) }
    }

    @Test func descriptionNeverShowsTheKey() {
        let key = SyncedKey(key: "sk-one", stamp: .never, epoch: 0)
        #expect(!"\(key)".contains("sk-one"))
        #expect(!String(reflecting: key).contains("sk-one"))
    }

    @Test func sameServiceMergesDifferentKeysAreBothKept() async {
        let cloud = FakeICloud()
        let a = FakeMac("a", server: cloud, services: [(service("deepseek"), "sk-same"), (service("openai"), "sk-a")])
        let b = FakeMac("b", server: cloud, services: [(service("deepseek"), "sk-same"), (service("openai"), "sk-b")])
        await a.enable()
        await b.enable()
        settle(a, b)
        for mac in [a, b] {
            #expect(mac.store.services.map(\.providerID).sorted() == ["deepseek", "openai", "openai"])
            #expect(Set(mac.store.services.map(mac.key)) == ["sk-same", "sk-a", "sk-b"])
        }
        #expect(a.store.services == b.store.services)
    }

    @Test func cloudServiceWithoutKeyTakesMine() async {
        let cloud = FakeICloud()
        let theirs = service("openai", name: "公司")
        let a = FakeMac("a", server: cloud, services: [(theirs, "")])
        let b = FakeMac("b", server: cloud, services: [(service("openai"), "sk-b")])
        await a.enable()
        await b.enable()
        settle(a, b)
        #expect(b.store.services == [theirs])
        #expect(b.key(theirs) == "sk-b")
        #expect(a.key(theirs) == "sk-b")
    }

    /// 用迁移助理搬过来的 Mac：编号一样，Key 却各改各的。
    @Test func sameIDWithDifferentKeysKeepsBoth() async {
        let cloud = FakeICloud()
        let shared = service("deepseek")
        let a = FakeMac("a", server: cloud, services: [(shared, "sk-a")])
        let b = FakeMac("b", server: cloud, services: [(shared, "sk-b")])
        await a.enable()
        await b.enable()
        settle(a, b)
        for mac in [a, b] {
            #expect(mac.key(shared) == "sk-a")
            #expect(Set(mac.store.services.map(mac.key)) == ["sk-a", "sk-b"])
            #expect(mac.store.services.count == 2)
            #expect(mac.store.services.filter(\.isEnabled).count == 1)
        }
        #expect(b.sync.notice?.contains("两个都留下了") == true)
        #expect(a.sync.notice == nil)
    }

    @Test func laterKeyWinsWhenBothChange() async {
        let cloud = FakeICloud()
        let shared = service("deepseek")
        let a = FakeMac("a", server: cloud, services: [(shared, "sk-old")]), b = FakeMac("b", server: cloud)
        await a.enable()
        await b.enable()
        settle(a, b)
        a.cloud.isOnline = false
        a.keychain.isDelivering = false
        FakeMac.later()
        b.store.setAPIKey("sk-early", for: shared)
        settle(b)
        FakeMac.later()
        a.store.setAPIKey("sk-late", for: shared)
        a.exchange()
        // 钥匙串留下了较早的那个；改得晚的 a 联网后要补写。
        a.cloud.isOnline = true
        a.keychain.isDelivering = true
        settle(a, b)
        #expect(a.key(shared) == "sk-late")
        #expect(b.key(shared) == "sk-late")
        #expect(cloud.keys[shared.id.uuidString]?.key == "sk-late")
        #expect(b.store.services == [shared])
    }

    @Test func clearingAKeyIsSynced() async {
        let cloud = FakeICloud()
        let shared = service("deepseek")
        let a = FakeMac("a", server: cloud, services: [(shared, "sk")]), b = FakeMac("b", server: cloud)
        await a.enable()
        await b.enable()
        settle(a, b)
        FakeMac.later()
        b.store.setAPIKey("", for: shared)
        settle(b, a)
        #expect(a.key(shared) == "")
        #expect(a.store.services == [shared])
    }

    /// 本机钥匙串读不出来（锁住了）时，不能把空的当成「清空了」传上去。
    @Test func unreadableLocalKeyIsNotUploadedAsEmpty() async {
        let cloud = FakeICloud()
        let shared = service("deepseek")
        let a = FakeMac("a", server: cloud, services: [(shared, "sk")])
        await a.enable()
        a.memory.keys = [:]
        _ = a.store.applySyncedKey("", for: shared)
        cloud.keys = [:]
        settle(a)
        #expect(cloud.keys.isEmpty)
        // 钥匙串里还有的话就补回本机。
        cloud.keys[shared.id.uuidString] = SyncedKey(key: "sk", stamp: a.sync.state.keyStamps[shared.id.uuidString]!, epoch: 0)
        settle(a)
        #expect(a.key(shared) == "sk")
    }

    @Test func editsDeletesAndOrderAreSynced() async {
        let cloud = FakeICloud()
        let one = service("deepseek"), two = service("openai"), three = service("kimi")
        let a = FakeMac("a", server: cloud, services: [(one, "1"), (two, "2"), (three, "3")]), b = FakeMac("b", server: cloud)
        await a.enable()
        await b.enable()
        settle(a, b)
        #expect(b.store.services == [one, two, three])

        FakeMac.later()
        b.store.move(three.id, by: -1)
        var renamed = one
        renamed.name = "便宜的"
        a.store.update(renamed)
        settle(a, b)
        #expect(a.store.services.map(\.id) == [one.id, three.id, two.id])
        #expect(b.service(one.id)?.name == "便宜的")

        FakeMac.later()
        a.store.remove(two.id)
        settle(a, b)
        #expect(b.store.services.map(\.id) == [one.id, three.id])
        #expect(b.memory.keys[two.keychainAccount] == nil)
        #expect(cloud.keys[two.id.uuidString] == nil)
        #expect(cloud.values[KeyRecord.id(two.id.uuidString)] == nil)
    }

    @Test func deletionBeatsALaterEdit() async {
        let cloud = FakeICloud()
        let one = service("deepseek"), two = service("openai")
        let a = FakeMac("a", server: cloud, services: [(one, "1"), (two, "2")]), b = FakeMac("b", server: cloud)
        await a.enable()
        await b.enable()
        settle(a, b)
        b.cloud.isOnline = false
        FakeMac.later()
        a.store.remove(two.id)
        settle(a)
        FakeMac.later()
        var edited = two
        edited.name = "改过"
        b.store.update(edited)
        b.sync.captureLocalChanges()
        b.cloud.isOnline = true
        settle(b, a)
        #expect(a.store.services.map(\.id) == [one.id])
        #expect(b.store.services.map(\.id) == [one.id])
        #expect(cloud.keys[two.id.uuidString] == nil)
    }

    /// 云端的数据不见了（换账户、重置）不等于删除。
    @Test func emptyCloudNeverDeletesLocalServices() async {
        let cloud = FakeICloud()
        let one = service("deepseek")
        let a = FakeMac("a", server: cloud, services: [(one, "1")]), b = FakeMac("b", server: cloud)
        await a.enable()
        await b.enable()
        settle(a, b)
        cloud.values = [:]
        cloud.keys = [:]
        settle(a, b)
        for mac in [a, b] {
            #expect(mac.store.services == [one])
            #expect(mac.key(one) == "1")
        }
        #expect(cloud.keys[one.id.uuidString]?.key == "1")
    }

    @Test func localAndSecretAddressesStayHere() async {
        #expect(!LLMServiceSync.isShareable(service("ollama")))
        for address in ["http://127.0.0.1:8080/v1", "http://[::1]:11434", "localhost:11434", "https://me:pw@example.com/v1", "https://example.com/v1?key=abc"] {
            #expect(!LLMServiceSync.isShareable(service("custom", url: address)), "\(address)")
        }
        for address in ["https://api.deepseek.com/v1", "http://mac-mini.local:11434/v1", "http://192.168.1.5/v1", ""] {
            #expect(LLMServiceSync.isShareable(service("custom", url: address)), "\(address)")
        }
        let cloud = FakeICloud()
        let ollama = service("ollama"), one = service("deepseek")
        let a = FakeMac("a", server: cloud, services: [(ollama, ""), (one, "1")]), b = FakeMac("b", server: cloud)
        await a.enable()
        await b.enable()
        settle(a, b)
        #expect(a.store.services == [ollama, one])
        #expect(b.store.services == [one])
    }

    @Test func sharedServiceChangedToLocalAddressSplits() async {
        let cloud = FakeICloud()
        let shared = service("custom", name: "转发", url: "https://proxy.example.com/v1", model: "m")
        let a = FakeMac("a", server: cloud, services: [(shared, "sk")]), b = FakeMac("b", server: cloud)
        await a.enable()
        await b.enable()
        settle(a, b)
        FakeMac.later()
        var local = shared
        local.baseURL = "http://localhost:9000/v1"
        a.store.update(local)
        settle(a, b)
        #expect(b.store.services == [shared])
        #expect(b.key(shared) == "sk")
        #expect(a.store.services.count == 2)
        #expect(a.service(shared.id) == shared)
        let copy = a.store.services.first { $0.id != shared.id }
        #expect(copy?.baseURL == "http://localhost:9000/v1")
        #expect(copy.map(a.key) == "sk")
        #expect(!cloud.values.values.contains { String(decoding: $0, as: UTF8.self).contains("localhost") })
    }

    @Test func waitsForKeyThatHasNotArrived() async {
        let cloud = FakeICloud()
        let one = service("deepseek")
        let a = FakeMac("a", server: cloud, services: [(one, "sk")]), b = FakeMac("b", server: cloud)
        b.keychain.isDelivering = false
        await a.enable()
        await b.enable()
        settle(a, b)
        #expect(b.store.services == [one])
        #expect(b.key(one) == "")
        #expect(b.sync.waitingKeys == [one.id.uuidString])
        b.keychain.isDelivering = true
        settle(b)
        #expect(b.key(one) == "sk")
        #expect(b.sync.waitingKeys.isEmpty)
    }

    /// 云端那个的 Key 还没传到时，不知道是不是同一个，先都留着。
    @Test func duplicateIsKeptUntilItsKeyArrives() async {
        let cloud = FakeICloud()
        let theirs = service("deepseek"), mine = service("deepseek")
        let a = FakeMac("a", server: cloud, services: [(theirs, "sk")]), b = FakeMac("b", server: cloud, services: [(mine, "sk")])
        b.keychain.isDelivering = false
        await a.enable()
        await b.enable()
        settle(a, b)
        #expect(Set(b.store.services.map(\.id)) == [theirs.id, mine.id])
        #expect(a.store.services == [theirs])
        b.keychain.isDelivering = true
        settle(b, a)
        #expect(b.store.services == [theirs])
        #expect(b.key(theirs) == "sk")
    }

    @Test func keychainFailureKeepsLocalKey() async {
        let cloud = FakeICloud()
        let one = service("deepseek")
        let a = FakeMac("a", server: cloud, services: [(one, "sk")])
        a.keychain.failure = KeychainFailure(status: -34018, action: "写入")
        await a.enable()
        settle(a)
        #expect(a.key(one) == "sk")
        #expect(a.memory.keys[one.keychainAccount] == "sk")
        guard case let .error(message) = a.sync.status else { Issue.record("应该显示出错"); return }
        #expect(message.contains("iCloud 钥匙串失败"))
        #expect(cloud.values[KeyRecord.id(one.id.uuidString)] == nil) // 没存成功就不说「有 Key」
        a.keychain.failure = nil
        settle(a)
        #expect(a.sync.status == .on)
        #expect(cloud.keys[one.id.uuidString]?.key == "sk")
    }

    @Test func keysStayHereWhenNotIncluded() async {
        let cloud = FakeICloud()
        let one = service("deepseek")
        let a = FakeMac("a", server: cloud, services: [(one, "sk")]), b = FakeMac("b", server: cloud)
        a.sync.setIncludesKeys(false)
        await a.enable()
        await b.enable()
        settle(a, b)
        #expect(cloud.keys.isEmpty)
        #expect(b.store.services == [one])
        #expect(b.key(one) == "")
        #expect(b.sync.waitingKeys.isEmpty)
        a.sync.setIncludesKeys(true)
        settle(a, b)
        #expect(b.key(one) == "sk")
    }

    @Test func editingPausesMerging() async {
        let cloud = FakeICloud()
        let one = service("deepseek"), two = service("openai")
        let a = FakeMac("a", server: cloud, services: [(one, "1"), (two, "2")]), b = FakeMac("b", server: cloud)
        await a.enable()
        await b.enable()
        settle(a, b)
        b.store.isEditing = true
        FakeMac.later()
        a.store.remove(two.id)
        settle(a, b)
        #expect(b.store.services.count == 2)
        b.store.isEditing = false
        settle(b)
        #expect(b.store.services == [one])
    }
}

@Suite("设置同步：关闭、删除、换账户", .serialized)
struct SettingsSyncLifecycleTests {
    @Test func turningOffKeepsEverythingEverywhere() async {
        let cloud = FakeICloud()
        let one = service("deepseek")
        let a = FakeMac("a", server: cloud, services: [(one, "sk")]), b = FakeMac("b", server: cloud)
        await a.enable()
        await b.enable()
        settle(a, b)
        b.sync.setEnabled(false)
        #expect(b.store.services == [one])
        #expect(b.key(one) == "sk")
        #expect(cloud.keys[one.id.uuidString]?.key == "sk")
        // 关掉以后互不影响。
        FakeMac.later()
        b.store.remove(one.id)
        a.set("ja", TranslateSettings.firstLanguageKey)
        settle(a, b)
        #expect(a.store.services == [one])
        #expect(b.firstLanguage == nil)
    }

    /// 关着的时候别处删了一个服务，重新打开时这台的那份要留下。
    @Test func reopeningKeepsAServiceDeletedElsewhere() async {
        let cloud = FakeICloud()
        let one = service("deepseek"), two = service("openai")
        let a = FakeMac("a", server: cloud, services: [(one, "1"), (two, "2")]), b = FakeMac("b", server: cloud)
        await a.enable()
        await b.enable()
        settle(a, b)
        b.sync.setEnabled(false)
        FakeMac.later()
        a.store.remove(two.id)
        settle(a)
        await b.enable()
        settle(a, b)
        #expect(b.store.services.map(\.providerID).sorted() == ["deepseek", "openai"])
        #expect(Set(b.store.services.map(b.key)) == ["1", "2"])
        #expect(b.service(two.id) == nil) // 换了编号
    }

    @Test func deletingCloudDataTurnsOffOtherMacsButKeepsTheirKeys() async {
        let cloud = FakeICloud()
        let one = service("deepseek")
        let a = FakeMac("a", server: cloud, services: [(one, "sk")]), b = FakeMac("b", server: cloud)
        await a.enable()
        await b.enable()
        settle(a, b)
        a.sync.deleteCloudData()
        a.cloud.exchange()
        #expect(cloud.keys.isEmpty)
        #expect(Array(cloud.values.keys) == [SettingsSyncController.epochKey])
        settle(b)
        for mac in [a, b] {
            #expect(!mac.sync.isEnabled)
            #expect(mac.sync.notice != nil)
            #expect(mac.store.services == [one])
            #expect(mac.key(one) == "sk")
        }
        #expect(cloud.keys.isEmpty)
        #expect(Array(cloud.values.keys) == [SettingsSyncController.epochKey])
        // 之后可以重新打开。
        await b.enable()
        await a.enable()
        settle(a, b)
        #expect(a.sync.isEnabled && b.sync.isEnabled)
        #expect(cloud.keys[one.id.uuidString]?.key == "sk")
        #expect(a.store.services == [one])
        #expect(b.store.services == [one])
    }

    @Test func failedDeletionStaysOn() async {
        let cloud = FakeICloud()
        let a = FakeMac("a", server: cloud, services: [(service("deepseek"), "sk")])
        await a.enable()
        a.keychain.failure = KeychainFailure(status: -25293, action: "删除")
        a.sync.deleteCloudData()
        #expect(a.sync.isEnabled)
        guard case .error = a.sync.status else { Issue.record("应该显示出错"); return }
        #expect(!cloud.values.isEmpty)
    }

    @Test func anotherAccountStopsBeforeUploading() async {
        let cloud = FakeICloud(), otherCloud = FakeICloud()
        let one = service("deepseek")
        let a = FakeMac("a", server: cloud, services: [(one, "sk")])
        await a.enable()
        a.cloud.accountOverride = .available("user-2")
        await a.sync.prepare()
        #expect(!a.sync.isEnabled)
        #expect(a.sync.notice?.contains("换了 Apple 账户") == true)
        #expect(a.key(one) == "sk")
        #expect(otherCloud.keys.isEmpty)
    }

    @Test func signedOutOrOfflineWaits() async {
        let cloud = FakeICloud()
        let one = service("deepseek")
        let a = FakeMac("a", server: cloud, services: [(one, "sk")])
        a.cloud.accountOverride = SettingsCloudAccount.none
        await a.enable()
        #expect(a.sync.status == .noAccount)
        #expect(cloud.values.isEmpty)
        a.cloud.accountOverride = .unknown
        await a.sync.prepare()
        #expect(a.sync.status == .offline)
        #expect(cloud.keys.isEmpty)
        a.cloud.accountOverride = nil
        await a.sync.prepare()
        #expect(a.sync.status == .on)
        #expect(cloud.keys[one.id.uuidString]?.key == "sk")
    }

    /// 进度文件存盘再读回来，重启后接着同步；里面没有 Key。
    @Test func stateSurvivesRestartWithoutKeys() async throws {
        let cloud = FakeICloud()
        let a = FakeMac("a", server: cloud, services: [(service("deepseek"), "sk-secret")])
        await a.enable()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sytools-tests-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        a.sync.state.save(to: url)
        #expect(SettingsSyncState.load(from: url) == a.sync.state)
        #expect(try !String(contentsOf: url, encoding: .utf8).contains("sk-secret"))
        #expect(!SettingsSyncState.load(from: url.appendingPathExtension("missing")).isEnabled)
    }

    @Test func initialStampsOrderByWhoTurnedOnFirst() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let first = SyncStamp.initial(node: "b", now: now), second = SyncStamp.initial(node: "a", now: now + 60)
        let edit = SyncStamp(millis: Int64(now.timeIntervalSince1970 * 1000), node: "a")
        #expect(first > second)
        #expect(edit > first)
        #expect(second > .never)
        #expect(first.isInitial && !edit.isInitial)
    }
}

/// 固定种子的随机数，出错时能重现。
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// 三台 Mac 随机断网、加服务、改名、改 Key、调顺序、删除、改设置：全部联网后必须一致，
/// 没删过的服务都在，每个 Key 都是最后填的那个。
@Suite("设置同步：随机操作")
struct SettingsSyncRandomTests {
    @Test(arguments: 1...60) func macsConvergeWithoutLosingKeys(seed: Int) async {
        var random = SeededGenerator(state: UInt64(seed))
        let cloud = FakeICloud()
        let first = service("deepseek")
        let macs = [FakeMac("a", server: cloud, services: [(first, "k0")]), FakeMac("b", server: cloud), FakeMac("c", server: cloud)]
        for mac in macs { await mac.enable() }
        for _ in 0..<3 { for mac in macs { mac.exchange() } }

        var expectedKeys = [first.id: "k0"]
        var deleted = Set<UUID>()
        var language: String?
        for step in 1...50 {
            FakeMac.later(Double(Int.random(in: 1...90, using: &random)))
            let mac = macs.randomElement(using: &random)!
            let target = mac.store.services.randomElement(using: &random)
            switch Int.random(in: 0..<10, using: &random) {
            case 0:
                mac.cloud.isOnline.toggle()
            case 1:
                let added = service("openai", name: "加\(step)", model: "m\(step)")
                mac.store.insert(added)
                mac.store.setAPIKey("k\(step)", for: added)
                expectedKeys[added.id] = "k\(step)"
            case 2, 3:
                guard var changed = target else { continue }
                changed.name = "名\(step)"
                mac.store.update(changed)
            case 4, 5:
                guard let target else { continue }
                mac.store.setAPIKey("k\(step)", for: target)
                expectedKeys[target.id] = "k\(step)"
            case 6:
                guard let target else { continue }
                mac.store.move(target.id, by: Bool.random(using: &random) ? 1 : -1)
            case 7:
                guard let target, mac.store.services.count > 1 else { continue }
                mac.store.remove(target.id)
                deleted.insert(target.id)
            case 8:
                // 选了和这台现在一样的不算修改。
                let picked = ["ja", "fr", "ko", "de"].randomElement(using: &random)!
                guard picked != mac.firstLanguage else { continue }
                language = picked
                mac.defaults.set(picked, forKey: TranslateSettings.firstLanguageKey)
            default:
                mac.exchange()
            }
            mac.sync.captureLocalChanges()
        }

        for mac in macs { mac.cloud.isOnline = true }
        for _ in 0..<5 { for mac in macs { mac.exchange() } }
        let expected = expectedKeys.filter { !deleted.contains($0.key) }
        for mac in macs {
            #expect(mac.sync.status == .on)
            #expect(mac.store.services == macs[0].store.services)
            #expect(Dictionary(uniqueKeysWithValues: mac.store.services.map { ($0.id, mac.key($0)) }) == expected)
            #expect(mac.firstLanguage == language)
            #expect(mac.sync.waitingKeys.isEmpty)
        }
        #expect(Set(cloud.keys.keys) == Set(expected.keys.map(\.uuidString)))
        // 已经一致了就不再来回写。
        let settled = cloud.values
        for mac in macs { mac.exchange() }
        #expect(cloud.values == settled)
    }
}
