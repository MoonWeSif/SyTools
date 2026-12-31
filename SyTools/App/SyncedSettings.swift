import Foundation

/// 「同步设置」包含哪些设置。新工具有值得同步的设置时加在这里。
///
/// 不同步的：窗口布局、保存位置、用哪个浏览器打开、登录启动和图标、应用打开次数（跟着每台电脑走），
/// 最近翻译和 Markdown 草稿（是内容，不是设置）。
extension AppServices {
    static func makeSettingsSync(
        node: String, hotKeys: HotKeyManager, translate: TranslateService, convert: ConvertWindowController,
        markdownEditor: MarkdownEditorController, imagePDF: ImagePDFController
    ) -> SettingsSyncController {
        var availability = SettingsSyncAvailability.current()
        var keys: SyncedKeyStore = ICloudKeychain(accessGroup: availability.accessGroup ?? "")
        let container = availability.containerIdentifier ?? ""
        var makeCloud: () -> SettingsCloud = { UbiquitousSettings(containerIdentifier: container) }
        #if DEBUG
        // 调试：--simulate-cloud 用内存里的云端预览界面，不碰 iCloud。
        if ProcessInfo.processInfo.arguments.contains("--simulate-cloud") {
            availability.isAvailable = true
            keys = InertKeychain()
            // --simulate-waiting-key：装作另一台 Mac 的 Key 还在路上。
            let waiting = ProcessInfo.processInfo.arguments.contains("--simulate-waiting-key") ? translate.llmServices.services.first : nil
            makeCloud = { InertSettingsCloud(waiting: waiting) }
        }
        #endif
        let stateURL = AppPaths.isRunningTests ? nil : AppPaths.syncDirectory(for: AppPaths.libraryFile).appendingPathComponent("settings.json")
        let controller = SettingsSyncController(
            availability: availability, stateURL: stateURL, node: node,
            settings: {
                translateSettings() + [.choice(SettingsKey.webSearchEngine, default: WebSearchEngine.default, in: .standard)]
                    + convertSettings(convert.model) + documentSettings(markdownEditor, imagePDF) + hotKeySettings(hotKeys)
            },
            participants: [LLMServiceSync(store: translate.llmServices)],
            keys: keys, makeCloud: makeCloud
        )
        translate.llmServices.onKeyChange = { [weak controller] id, isEmpty in controller?.keyChanged(id.uuidString, isEmpty: isEmpty) }
        return controller
    }

    static func translateSettings(in defaults: UserDefaults = .standard) -> [SyncedSetting] {
        [
            .preference(TranslateSettings.firstLanguageKey, default: "zh-Hans", in: defaults),
            .preference(TranslateSettings.secondLanguageKey, default: "en", in: defaults),
            .preference(TranslateSettings.appleEnabledKey, default: true, in: defaults),
            .preference(TranslateSettings.appleQualityKey, default: true, in: defaults),
            .preference(TranslateSettings.dictionaryEnabledKey, default: true, in: defaults),
            .preference(TranslateSettings.autoCopyKey, default: false, in: defaults),
            .preference(TranslateSettings.autoSpeakKey, default: false, in: defaults),
            .preference(TranslateSettings.historyEnabledKey, default: true, in: defaults),
            .choice(TranslateSettings.llmTriggerKey, default: TranslateLLMTrigger.pause, in: defaults),
            .choice(TranslateSettings.panelPositionKey, default: TranslatePanelPosition.nearMouse, in: defaults),
        ]
    }

    /// 默认格式和参数：图片、视频、音频、文档分开算，改了一类不会盖掉另一台改的另一类。
    static func convertSettings(_ model: ConvertModel) -> [SyncedSetting] {
        func options<Value: Codable & Equatable>(_ name: String, _ path: WritableKeyPath<ConvertOptions, Value>) -> SyncedSetting {
            SyncedSetting(id: "convert.options." + name, default: ConvertOptions()[keyPath: path]) {
                model.options[keyPath: path]
            } set: {
                model.options[keyPath: path] = $0
            }
        }
        let formats = ConvertCategory.allCases.map { category in
            SyncedSetting(id: "convert.format." + category.rawValue, default: OutputFormat.defaultFormat(for: category).id) {
                model.savedFormats[category.rawValue] ?? OutputFormat.defaultFormat(for: category).id
            } set: { id in
                if let format = OutputFormat.named(id) { model.formats[category] = format }
            } isValid: { id in
                // 图片的 PDF 只管手上这一批，不当默认格式。
                id != OutputFormat.imagePDF.id && OutputFormat.choices(for: category).contains { $0.id == id }
            }
        }
        let all = formats + [options("image", \.image), options("video", \.video), options("audio", \.audio), options("document", \.document)]
        return all.map { setting in
            var setting = setting
            // 列表里还有没转完的：别在用户眼前换掉格式和参数。
            setting.isBusy = { model.isRunning || model.pendingCount > 0 }
            return setting
        }
    }

    static func documentSettings(_ markdown: MarkdownEditorController, _ images: ImagePDFController) -> [SyncedSetting] {
        [
            SyncedSetting(id: MarkdownEditorModel.optionsKey, default: DocumentOptions()) { markdown.options } set: { markdown.options = $0 },
            SyncedSetting(id: ImagePDFModel.settingsKey, default: ImagePDFSettings()) { images.settings } set: { images.settings = $0 },
        ]
    }

    static func hotKeySettings(_ manager: HotKeyManager) -> [SyncedSetting] {
        manager.definitions.map { definition in
            // 空字符串表示用户清除了，不用快捷键。
            var setting = SyncedSetting(id: "hotKey." + definition.id, default: definition.defaultCombo?.rawValue ?? "") {
                manager.combo(for: definition.id)?.rawValue ?? ""
            } set: {
                manager.setCombo(KeyCombo(rawValue: $0), for: definition.id)
            } isValid: {
                $0.isEmpty || KeyCombo(rawValue: $0) != nil
            }
            setting.isHotKey = true
            setting.isBusy = { manager.isPaused }
            return setting
        }
    }
}

#if DEBUG
/// 调试用：什么都不传，只用来看同步界面。
final class InertSettingsCloud: SettingsCloud {
    var onEvent: ((SettingsCloudEvent) -> Void)?
    private var stored: [String: Data] = [:]

    init(waiting service: LLMService?) {
        guard let service else { return }
        let stamp = SyncStamp(millis: Int64(Date().timeIntervalSince1970 * 1000), node: "simulated")
        stored[LLMServiceSync.recordID(service)] = SettingRecord(stamp: stamp, value: SettingJSON.encode(service)).encoded(epoch: 0)
        stored[KeyRecord.id(service.id.uuidString)] = SettingRecord(stamp: stamp, value: "true").encoded(epoch: 0)
    }

    func start() {}
    func stop() {}
    func read() -> [String: Data] { stored }
    func write(_ data: Data?, for key: String) { stored[key] = data }
    func flush() {}
    func account() async -> SettingsCloudAccount { .available("simulated") }
}

final class InertKeychain: SyncedKeyStore {
    private var stored: [String: SyncedKey] = [:]
    func read(_ id: String) throws -> SyncedKey? { stored[id] }
    func write(_ key: SyncedKey, for id: String) throws { stored[id] = key }
    func delete(_ id: String) throws { stored[id] = nil }
    func ids() throws -> [String] { Array(stored.keys) }
}
#endif
