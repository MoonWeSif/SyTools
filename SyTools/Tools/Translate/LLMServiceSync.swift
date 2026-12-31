import Foundation

private struct LocalKeyFailure: LocalizedError {
    var errorDescription: String? { "没能在这台 Mac 的钥匙串里存好 API Key。" }
}

/// 大模型服务列表和 API Key 怎么在几台 Mac 之间合并。
///
/// - 每个服务一条记录，顺序单独一条，Key 放在 iCloud 钥匙串里（另有一条只写「有没有 Key」的记录）。
/// - 只有收到明确的删除记录才删本机的服务；云端的记录不见了不算删除。
/// - 覆盖或删除本机的 Key 之前，先确认它不是唯一的一份。
final class LLMServiceSync: SettingsSyncParticipant {
    static let servicePrefix = "llm.service."
    static let orderID = "llm.order"

    static func recordID(_ service: LLMService) -> String { servicePrefix + service.id.uuidString }

    private let store: LLMServiceStore

    init(store: LLMServiceStore) {
        self.store = store
    }

    var isBusy: Bool { store.isEditing }
    var existingIDs: [String] { store.services.map(\.id.uuidString) }

    // MARK: - 哪些能同步

    /// 地址指向本机的服务（Ollama 等）在另一台 Mac 上不一定有；地址里带密码、参数的可能夹着密钥，
    /// 而键值存储不是端到端加密的。这两种都不同步。
    nonisolated static func isShareable(_ service: LLMService) -> Bool {
        let address = service.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.contains(where: "@?#".contains) else { return false }
        // 没写 http:// 的地址读不出主机名，就看开头。
        let host = (URLComponents(string: address)?.host ?? address).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        let locals = ["localhost", "127.", "::1", "0.0.0.0"]
        return !locals.contains(where: host.hasPrefix) && !host.hasSuffix(".localhost") && host != "::"
    }

    /// 刚装好时自动放的那种：没填 Key，其他也没改过。
    private func isPristine(_ service: LLMService) -> Bool {
        var preset = LLMService(provider: service.provider)
        preset.id = service.id
        preset.isEnabled = service.isEnabled
        return service.provider.requiresKey && preset == service && store.apiKey(for: service).isEmpty
    }

    private static func encode(_ service: LLMService) -> String? { SettingJSON.encode(service) }

    private static func decode(_ json: String?, over local: LLMService? = nil) -> LLMService? {
        json.flatMap { SettingJSON.decode(LLMService.self, from: $0, over: local) }
    }

    // MARK: - 记下本机的修改

    func capture(_ pass: SettingsSyncPass) {
        let shared = sharedIDs(pass)
        if let known = pass.state.known[Self.orderID], Self.order(known.value, of: shared) != shared {
            pass.recordChange(Self.orderID, value: SettingJSON.encode(shared))
        }
        for service in store.services where Self.isShareable(service) {
            let id = service.id.uuidString
            let recordID = Self.recordID(service)
            if let known = pass.state.known[recordID] {
                guard !known.isDeleted, Self.decode(known.value, over: service) != service else { continue }
            } else if pass.state.mergeCandidates.contains(id) || isPristine(service) {
                continue
            }
            pass.recordChange(recordID, value: Self.encode(service))
            pass.state.mergeCandidates.remove(id)
        }
        let present = Set(store.services.map(Self.recordID))
        for (recordID, known) in pass.state.known where recordID.hasPrefix(Self.servicePrefix) && !known.isDeleted && !present.contains(recordID) {
            markDeleted(String(recordID.dropFirst(Self.servicePrefix.count)), pass)
        }
    }

    private func markDeleted(_ id: String, _ pass: SettingsSyncPass) {
        pass.recordDeletion(Self.servicePrefix + id)
        forgetKey(id, pass)
    }

    private func forgetKey(_ id: String, _ pass: SettingsSyncPass) {
        pass.state.known[KeyRecord.id(id)] = nil
        pass.state.keyStamps[id] = nil
        pass.state.clearedKeys.remove(id)
        pass.state.mergeCandidates.remove(id)
        pass.state.keyDeletions.insert(id)
    }

    // MARK: - 合并

    func merge(_ pass: SettingsSyncPass) {
        separateLocalOnes(pass)
        applyRemote(pass)
        let undecided = removeDuplicates(pass)
        shareExisting(pass, except: undecided)
        mergeOrder(pass)
        if pass.state.includesKeys { mergeKeys(pass) }
        deleteKeys(pass)
    }

    /// 已经共用的服务在这台改成了不能同步的地址：这台的改动单独成一份，共用的那份恢复原样，不影响其他 Mac。
    private func separateLocalOnes(_ pass: SettingsSyncPass) {
        for service in store.services where !Self.isShareable(service) {
            let id = service.id.uuidString
            guard let known = pass.state.known[Self.recordID(service)], !known.isDeleted,
                  let shared = Self.decode(known.value), shared.id == service.id, Self.isShareable(shared)
            else { continue }
            guard store.duplicate(service, key: store.apiKey(for: service)) != nil else {
                pass.keyError = LocalKeyFailure().localizedDescription
                continue
            }
            store.applySynced(shared)
            // 如果连 Key 也改了，共用的那份用回原来的 Key。
            if pass.state.includesKeys, let key = try? pass.keys.read(id), key.epoch == pass.state.epoch, !key.key.isEmpty,
               store.applySyncedKey(key.key, for: shared) {
                pass.state.keyStamps[id] = key.stamp
                pass.state.clearedKeys.remove(id)
            }
        }
    }

    private func applyRemote(_ pass: SettingsSyncPass) {
        for (recordID, remote) in pass.remote.sorted(by: { $0.key < $1.key }) where recordID.hasPrefix(Self.servicePrefix) {
            let id = String(recordID.dropFirst(Self.servicePrefix.count))
            guard let uuid = UUID(uuidString: id) else { continue }
            let known = pass.state.known[recordID]
            let local = store.services.first { $0.id == uuid }

            if remote.isDeleted {
                if known?.isDeleted == true {
                    if remote.stamp > known!.stamp { pass.state.known[recordID] = remote }
                    continue
                }
                if let local {
                    // 打开同步之前就有的，不因为以前的删除记录丢掉：换个编号，当作新加的。
                    if known == nil, !isPristine(local), store.duplicate(local, key: store.apiKey(for: local)) == nil {
                        pass.keyError = LocalKeyFailure().localizedDescription
                        continue
                    }
                    store.remove(uuid)
                }
                pass.state.known[recordID] = remote
                forgetKey(id, pass)
                continue
            }
            if let known, known.isDeleted {
                // 这台删了、另一台又改过：以删除为准，再说一遍。
                if remote.stamp > known.stamp { markDeleted(id, pass) }
                continue
            }
            guard known == nil || known!.stamp < remote.stamp || (pass.state.foreign.contains(recordID) && known!.stamp == remote.stamp) else { continue }
            guard let service = Self.decode(remote.value, over: local), service.id == uuid, Self.isShareable(service) else {
                // 读不懂：本机有就留着自己的，没有就先不显示。
                if let local, known != nil || Self.isShareable(local) {
                    pass.state.known[recordID] = SettingRecord(stamp: remote.stamp, value: Self.encode(local))
                    pass.state.foreign.insert(recordID)
                }
                continue
            }
            // 编号相同、但这台的是本机地址（用迁移助理搬过来的）：这台的留一份。
            if known == nil, let local, !Self.isShareable(local), store.duplicate(local, key: store.apiKey(for: local)) == nil {
                pass.keyError = LocalKeyFailure().localizedDescription
                continue
            }
            store.applySynced(service)
            pass.state.known[recordID] = SettingRecord(stamp: remote.stamp, value: Self.encode(service))
            pass.state.foreign.remove(recordID)
        }
    }

    /// 第一次合并：云端已经有的服务，这台重复的那个去掉。返回还不能决定的（云端那个的 Key 还没传到）。
    private func removeDuplicates(_ pass: SettingsSyncPass) -> Set<String> {
        var undecided = Set<String>()
        for candidate in pass.state.mergeCandidates {
            guard let mine = store.services.first(where: { $0.id.uuidString == candidate }), Self.isShareable(mine) else { continue }
            // 云端以前就有的服务（比这台传上去的早）。
            let known = pass.state.known[Self.recordID(mine)]
            let others = store.services.filter { other in
                guard other.id != mine.id, let remote = pass.remote[Self.recordID(other)], !remote.isDeleted else { return false }
                return known == nil || known!.stamp < remote.stamp
            }
            guard !others.isEmpty, pass.remote[Self.recordID(mine)].map({ $0.stamp.node == pass.node }) ?? true else { continue }
            if isPristine(mine) {
                drop(mine, pass)
                continue
            }
            for other in others where Self.isSame(mine, other) {
                switch relation(of: mine, to: other, pass) {
                case .same: drop(mine, pass)
                case .undecided: undecided.insert(candidate)
                case .different: continue
                }
                break
            }
        }
        return undecided
    }

    private func drop(_ service: LLMService, _ pass: SettingsSyncPass) {
        let wasShared = pass.state.known[Self.recordID(service)] != nil
        store.remove(service.id)
        if wasShared { markDeleted(service.id.uuidString, pass) }
        pass.state.mergeCandidates.remove(service.id.uuidString)
    }

    private static func isSame(_ a: LLMService, _ b: LLMService) -> Bool {
        func address(_ service: LLMService) -> String {
            var address = service.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            while address.hasSuffix("/") { address.removeLast() }
            return address
        }
        return a.providerID == b.providerID && address(a) == address(b)
            && a.model.trimmingCharacters(in: .whitespaces) == b.model.trimmingCharacters(in: .whitespaces)
    }

    private enum Relation { case same, different, undecided }

    /// 两个服务的 Key 一样不一样。云端那个没有 Key 时把这台的给它，也算一样。
    private func relation(of mine: LLMService, to other: LLMService, _ pass: SettingsSyncPass) -> Relation {
        let myKey = store.apiKey(for: mine)
        if myKey.isEmpty { return .same }
        let id = other.id.uuidString
        var otherKey = store.apiKey(for: other)
        if pass.state.includesKeys {
            do {
                if let synced = try pass.keys.read(id), synced.epoch == pass.state.epoch {
                    otherKey = synced.key
                } else if otherKey.isEmpty, pass.remote[KeyRecord.id(id)]?.value == Self.hasKey {
                    return .undecided
                }
            } catch {
                pass.keyError = error.localizedDescription
                return .undecided
            }
        }
        if otherKey == myKey { return .same }
        guard otherKey.isEmpty else { return .different }
        guard store.applySyncedKey(myKey, for: other) else {
            pass.keyError = LocalKeyFailure().localizedDescription
            return .undecided
        }
        pass.state.keyStamps[id] = pass.tick()
        pass.state.clearedKeys.remove(id)
        return .same
    }

    /// 打开同步时这台已有、云端没有的服务。
    private func shareExisting(_ pass: SettingsSyncPass, except undecided: Set<String>) {
        for service in store.services {
            let id = service.id.uuidString
            let recordID = Self.recordID(service)
            guard pass.state.mergeCandidates.contains(id), !undecided.contains(id), pass.state.known[recordID] == nil, pass.remote[recordID] == nil,
                  Self.isShareable(service), !isPristine(service)
            else { continue }
            pass.state.known[recordID] = SettingRecord(stamp: pass.initialStamp, value: Self.encode(service))
        }
    }

    // MARK: - 顺序

    /// 已经共用的服务，按这台现在的顺序。
    private func sharedIDs(_ pass: SettingsSyncPass) -> [String] {
        store.services.filter { pass.state.known[Self.recordID($0)].map { !$0.isDeleted } ?? false }.map(\.id.uuidString)
    }

    /// 按记录里的顺序排；记录里没有的（几台 Mac 同时加的）放在最后，按编号排，各台结果一样。
    private static func order(_ json: String?, of ids: [String]) -> [String] {
        let recorded = (json.flatMap { SettingJSON.decode([String].self, from: $0) } ?? []).filter(ids.contains)
        return recorded + ids.filter { !recorded.contains($0) }.sorted()
    }

    private func mergeOrder(_ pass: SettingsSyncPass) {
        if let remote = pass.remote[Self.orderID], pass.state.known[Self.orderID].map({ $0.stamp < remote.stamp }) ?? true {
            pass.state.known[Self.orderID] = remote
        }
        let shared = sharedIDs(pass)
        if let known = pass.state.known[Self.orderID] {
            store.reorder(Self.order(known.value, of: shared).compactMap(UUID.init(uuidString:)))
        } else if shared.count > 1 {
            pass.state.known[Self.orderID] = SettingRecord(stamp: pass.initialStamp, value: SettingJSON.encode(shared))
        }
    }

    // MARK: - Key

    private static let hasKey = "true"

    private func mergeKeys(_ pass: SettingsSyncPass) {
        for service in store.services {
            guard let known = pass.state.known[Self.recordID(service)], !known.isDeleted else { continue }
            do {
                try mergeKey(of: service, pass)
            } catch {
                pass.keyError = error.localizedDescription
            }
        }
    }

    private func mergeKey(of service: LLMService, _ pass: SettingsSyncPass) throws {
        let id = service.id.uuidString
        let local = store.apiKey(for: service)
        let stamp = pass.state.keyStamps[id]
        let synced = try pass.keys.read(id).flatMap { $0.epoch == pass.state.epoch ? $0 : nil }
        let announced = pass.remote[KeyRecord.id(id)]
        let isLocalMissing = local.isEmpty && !pass.state.clearedKeys.contains(id)

        if let synced, stamp == nil || synced.stamp > stamp! || (synced.stamp == stamp! && isLocalMissing) {
            if synced.key != local {
                // 两台打开同步前就各有各的 Key：这台的另存一个服务，不覆盖掉。
                if !local.isEmpty, stamp == nil || (stamp!.isInitial && synced.stamp.isInitial) {
                    guard store.duplicate(service, key: local, change: { copy in
                        copy.name += "（另一个 Key）"
                        copy.isEnabled = false
                    }) != nil else { throw LocalKeyFailure() }
                    pass.notice = "「\(service.name)」在两台 Mac 上的 API Key 不一样，两个都留下了；这台原来的那个先关着。"
                }
                guard store.applySyncedKey(synced.key, for: service) else { throw LocalKeyFailure() }
            }
            pass.state.keyStamps[id] = synced.stamp
            if synced.key.isEmpty { pass.state.clearedKeys.insert(id) } else { pass.state.clearedKeys.remove(id) }
        } else if synced == nil || synced!.stamp < stamp! {
            let isNewerComing = announced.map { $0.value == Self.hasKey && (stamp == nil || $0.stamp > stamp!) } ?? false
            if !isNewerComing, !isLocalMissing {
                let mine = stamp ?? pass.initialStamp
                try pass.keys.write(SyncedKey(key: local, stamp: mine, epoch: pass.state.epoch), for: id)
                pass.state.keyStamps[id] = mine
            }
        }

        if let current = pass.state.keyStamps[id], pass.state.known[KeyRecord.id(id)]?.stamp != current {
            let isEmpty = pass.state.clearedKeys.contains(id)
            pass.state.known[KeyRecord.id(id)] = SettingRecord(stamp: current, value: isEmpty ? "false" : Self.hasKey)
        }
        if let announced, announced.value == Self.hasKey, pass.state.keyStamps[id].map({ $0 < announced.stamp }) ?? true {
            pass.waitingKeys.insert(id)
        }
    }

    /// 服务已经删掉：iCloud 钥匙串里的 Key 和「有没有 Key」的记录也删掉。
    private func deleteKeys(_ pass: SettingsSyncPass) {
        for recordID in pass.remote.keys where recordID.hasPrefix(KeyRecord.prefix) {
            let id = recordID.dropFirst(KeyRecord.prefix.count)
            if pass.state.known[Self.servicePrefix + id]?.isDeleted == true { pass.removals.insert(recordID) }
        }
        for id in pass.state.keyDeletions {
            do {
                try pass.keys.delete(id)
                pass.state.keyDeletions.remove(id)
            } catch {
                pass.keyError = error.localizedDescription
            }
        }
    }
}
