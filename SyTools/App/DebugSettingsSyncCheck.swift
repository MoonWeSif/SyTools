#if DEBUG
import Foundation

/// 设置同步实测（--settings-sync-check）：用调试版自己的 iCloud 键值存储和 iCloud 钥匙串，正式版的碰不到。
///
/// 服务列表和「本机钥匙串」都放在内存里，Key 是假的；两个控制器模拟两台 Mac，做完把云端清干净。
/// 真正的跨设备传输要两台 Mac 才能验证，这里只查权限、存取和合并。结果打到日志，不打印 Key。
@MainActor
enum DebugSettingsSyncCheck {
    private final class Mac {
        var servicesData: Data?
        var localKeys: [String: String] = [:]
        private(set) var store: LLMServiceStore!
        private(set) var sync: SettingsSyncController!

        init(_ node: String, services: [LLMService], key: String, availability: SettingsSyncAvailability) {
            servicesData = try? JSONEncoder().encode(services)
            for service in services { localKeys[service.keychainAccount] = key }
            store = LLMServiceStore(storage: LLMServiceStorage(
                readServices: { [unowned self] in servicesData }, writeServices: { [unowned self] in servicesData = $0 },
                readKey: { [unowned self] in localKeys[$0] }, writeKey: { [unowned self] in localKeys[$0] = $1 }
            ))
            sync = SettingsSyncController(
                availability: availability, stateURL: nil, node: node, settings: { [] }, participants: [LLMServiceSync(store: store)],
                keys: ICloudKeychain(accessGroup: availability.accessGroup ?? ""),
                makeCloud: { UbiquitousSettings(containerIdentifier: availability.containerIdentifier ?? "") }
            )
            sync.firstDownloadTimeout = .seconds(3)
            store.onKeyChange = { [unowned self] id, isEmpty in sync.keyChanged(id.uuidString, isEmpty: isEmpty) }
        }

        func settle() async {
            for _ in 0..<150 where sync.status == .connecting { try? await Task.sleep(for: .milliseconds(100)) }
            sync.refresh()
        }
    }

    static func run() async {
        var failures = 0
        func check(_ name: String, _ passed: Bool) {
            if !passed { failures += 1 }
            NSLog("SETTINGS-SYNC \(passed ? "PASS" : "FAIL") \(name)")
        }
        guard Bundle.main.bundleIdentifier == "com.syferie.SyTools.debug" else { return NSLog("SETTINGS-SYNC FAIL 只能在调试版里跑") }
        let availability = SettingsSyncAvailability.current()
        check("签名里有权限，访问组是调试版自己的", availability.isAvailable && availability.accessGroup?.hasSuffix(".com.syferie.SyTools.debug") == true)

        // 1. 直接存取 iCloud 钥匙串。
        let keychain = ICloudKeychain(accessGroup: availability.accessGroup ?? "")
        let id = "check-" + UUID().uuidString
        do {
            let first = SyncedKey(key: "fake-1", stamp: SyncStamp(millis: 1, node: "check"), epoch: 0)
            var second = first
            second.key = "fake-2"
            check("没有时读到空", try keychain.read(id) == nil)
            try keychain.write(first, for: id)
            check("写入后读回一致", try keychain.read(id) == first)
            try keychain.write(second, for: id)
            check("改写后读回一致", try keychain.read(id) == second)
            check("能列出来", try keychain.ids().contains(id))
            try keychain.delete(id)
            check("删除后读不到", try keychain.read(id) == nil)
        } catch {
            check("iCloud 钥匙串：\(error.localizedDescription)", false)
            try? keychain.delete(id)
        }

        // 2. 两个控制器走一遍完整流程。
        var service = LLMService(provider: LLMProvider.find("deepseek"))
        service.name = "实测用"
        let a = Mac("check-a", services: [service], key: "fake-a", availability: availability)
        let b = Mac("check-b", services: [LLMService(provider: LLMProvider.find("deepseek"))], key: "", availability: availability)
        a.sync.setEnabled(true)
        await a.settle()
        check("第一台打开后状态正常（\(a.sync.status)）", a.sync.status == .on)
        check("Key 进了 iCloud 钥匙串", (try? keychain.read(service.id.uuidString))??.key == "fake-a")
        let stored = NSUbiquitousKeyValueStore.default.dictionaryRepresentation.compactMapValues { $0 as? Data }
        check("服务进了键值存储", stored[LLMServiceSync.recordID(service)] != nil)
        check("键值存储里没有 Key", !stored.values.contains { String(decoding: $0, as: UTF8.self).contains("fake-a") })
        b.sync.setEnabled(true)
        await b.settle()
        check("第二台拿到服务和 Key", b.store.services == [service] && b.store.apiKey(for: service) == "fake-a")
        b.store.setAPIKey("fake-b", for: service)
        b.sync.refresh()
        a.sync.refresh()
        check("第二台改 Key，第一台跟着变", a.store.apiKey(for: service) == "fake-b")
        a.sync.deleteCloudData()
        b.sync.refresh()
        check("删除云端后两台都关闭，本机的都在", !a.sync.isEnabled && !b.sync.isEnabled
              && a.store.apiKey(for: service) == "fake-b" && b.store.apiKey(for: service) == "fake-b" && b.store.services == [service])
        check("iCloud 钥匙串里没有留下东西", (try? keychain.ids()) == [])

        let cloud = NSUbiquitousKeyValueStore.default
        for key in cloud.dictionaryRepresentation.keys { cloud.removeObject(forKey: key) }
        cloud.synchronize()
        check("键值存储清空了", cloud.dictionaryRepresentation.isEmpty)
        NSLog("SETTINGS-SYNC \(failures == 0 ? "全部通过" : "失败 \(failures) 项")")
    }
}
#endif
