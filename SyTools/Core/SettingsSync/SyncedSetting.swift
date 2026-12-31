import Foundation

/// 一项要同步的设置：怎么读本机的值，怎么套用别处来的值。
struct SyncedSetting {
    let id: String
    /// 快捷键由单独的选项控制。
    var isHotKey = false
    /// 本机现在的值（JSON 文字）；nil 表示默认值。
    let read: () -> String?
    /// 套用云端的值；读不懂时返回 false，本机不变。
    let apply: (String?) -> Bool
    /// 用这个版本的写法重写一遍（以后加了选项，旧记录比较时不算「改过」）。
    let normalize: (String?) -> String?
    /// 正在用着，先别改。
    var isBusy: () -> Bool = { false }

    init<Value: Codable & Equatable>(
        id: String, default defaultValue: Value,
        get: @escaping () -> Value, set: @escaping (Value) -> Void, isValid: @escaping (Value) -> Bool = { _ in true }
    ) {
        self.id = id
        read = {
            let value = get()
            return value == defaultValue ? nil : SettingJSON.encode(value)
        }
        apply = { json in
            guard let json else {
                set(defaultValue)
                return true
            }
            // 缺的选项保留本机的，不会变回默认值。
            guard let value = SettingJSON.decode(Value.self, from: json, over: get()), isValid(value) else { return false }
            set(value)
            return true
        }
        normalize = { json in
            guard let json else { return nil }
            guard let value = SettingJSON.decode(Value.self, from: json, over: defaultValue) else { return json }
            return value == defaultValue ? nil : SettingJSON.encode(value)
        }
    }

    /// 直接存在偏好设置里的一个值。
    static func preference<Value: Codable & Equatable>(_ key: String, default defaultValue: Value, in defaults: UserDefaults) -> SyncedSetting {
        SyncedSetting(id: key, default: defaultValue) {
            defaults.object(forKey: key) as? Value ?? defaultValue
        } set: { value in
            if value == defaultValue { defaults.removeObject(forKey: key) } else { defaults.set(value, forKey: key) }
        }
    }

    /// 存成文字的几选一。
    static func choice<Value: RawRepresentable & Codable & Equatable>(
        _ key: String, default defaultValue: Value, in defaults: UserDefaults
    ) -> SyncedSetting where Value.RawValue == String {
        SyncedSetting(id: key, default: defaultValue) {
            defaults.string(forKey: key).flatMap(Value.init(rawValue:)) ?? defaultValue
        } set: { value in
            if value == defaultValue { defaults.removeObject(forKey: key) } else { defaults.set(value.rawValue, forKey: key) }
        }
    }
}

nonisolated enum SettingJSON {
    static func encode<Value: Encodable>(_ value: Value) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// 读出一个值；是一组选项时，json 里没有的选项用 base 的。
    static func decode<Value: Codable>(_ type: Value.Type, from json: String, over base: Value? = nil) -> Value? {
        var data = Data(json.utf8)
        if let base, let baseJSON = encode(base),
           var merged = (try? JSONSerialization.jsonObject(with: Data(baseJSON.utf8))) as? [String: Any],
           let new = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            merged.merge(new) { $1 }
            guard let combined = try? JSONSerialization.data(withJSONObject: merged) else { return nil }
            data = combined
        }
        return try? JSONDecoder().decode(type, from: data)
    }
}
