import SwiftUI
import Translation

/// 设置 › 翻译。
struct TranslateSettingsView: View {
    @AppStorage(TranslateSettings.firstLanguageKey) private var firstLanguage = "zh-Hans"
    @AppStorage(TranslateSettings.secondLanguageKey) private var secondLanguage = "en"
    @AppStorage(TranslateSettings.dictionaryEnabledKey) private var dictionaryEnabled = true
    @AppStorage(TranslateSettings.autoCopyKey) private var autoCopy = false
    @AppStorage(TranslateSettings.autoSpeakKey) private var autoSpeak = false
    @AppStorage(TranslateSettings.historyEnabledKey) private var historyEnabled = true
    @AppStorage(TranslateSettings.llmTriggerKey) private var llmTrigger: TranslateLLMTrigger = .pause
    @AppStorage(TranslateSettings.panelPositionKey) private var panelPosition: TranslatePanelPosition = .nearMouse

    @State private var editing: EditingService?
    @State private var accessibilityTrusted = AccessibilityPermission.isTrusted
    @State private var screenRecordingGranted = ScreenRecordingPermission.isGranted

    private var service: TranslateService { AppServices.shared.translate }
    private var sync: SettingsSyncController { AppServices.shared.settingsSync }

    private var keyLocation: String {
        if sync.isEnabled, sync.includesKeys { return "API Key 存在这台 Mac 的钥匙串里，并用 iCloud 钥匙串同步到你的其他 Mac。" }
        return "API Key 只存在这台 Mac 的钥匙串里；想在几台 Mac 之间同步，可以在「同步」里打开。"
    }

    private var llmSummary: String {
        let hasSystem = SystemCompatibility.hasSystemTranslation
        return (hasSystem ? "整句整段建议用大模型：译文更通顺，还能润色和讲解。" : "翻译要用大模型，它还能润色和讲解。")
            + "可以加多家，开着并填好 Key 的都会参与翻译，排在前面的先显示。按调用量收费："
            + (hasSystem ? "打字时系统翻译边打边翻，大模型等你停下来" : "打字时等你停下来")
            + "（打拼音、选字不算停）或按 ↩ 才翻，翻过的同一段文字不再请求"
            + (hasSystem ? "；启动器里的实时译文不用它。" : "。")
    }

    var body: some View {
        Form {
            Section {
                ForEach(service.llmServices.services) { item in
                    LLMServiceRow(service: item, store: service.llmServices, sync: sync) {
                        editing = EditingService(service: item, isNew: false)
                    }
                }
                Menu("添加大模型服务") {
                    ForEach(LLMProvider.all) { provider in
                        Button(provider.name) {
                            editing = EditingService(service: LLMService(provider: provider), isNew: true)
                        }
                    }
                }
                .fixedSize()
                Picker("打字时", selection: $llmTrigger) {
                    ForEach(TranslateLLMTrigger.allCases) { trigger in
                        Text(trigger.title).tag(trigger)
                    }
                }
            } header: {
                Text("大模型")
            } footer: {
                Text(llmSummary + keyLocation)
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker("第一语言", selection: $firstLanguage) { languageOptions }
                Picker("第二语言", selection: $secondLanguage) { languageOptions }
            } header: {
                Text("语言")
            } footer: {
                Text("原文是第一语言时译成第二语言，否则译成第一语言；翻译窗口里也可以临时换。快捷键在「通用」里设置：翻译窗口 ⌥A、划词翻译 ⌥D、截图翻译 ⌥S。")
                    .foregroundStyle(.secondary)
            }

            if #available(macOS 26, *), SystemCompatibility.hasSystemTranslation {
                SystemTranslationSection(firstLanguage: firstLanguage, secondLanguage: secondLanguage)
            }

            Section {
                Toggle("查单个英文单词时显示词典释义", isOn: $dictionaryEnabled)
            } header: {
                Text("系统词典")
            } footer: {
                Text("用「词典」App 里的词典，优先用牛津英汉汉英词典（在「词典」App 的设置里勾选）。离线，免费。")
                    .foregroundStyle(.secondary)
            }

            Section("翻译窗口") {
                Picker("划词翻译窗出现在", selection: $panelPosition) {
                    ForEach(TranslatePanelPosition.allCases) { position in
                        Text(position.title).tag(position)
                    }
                }
                Toggle("翻译完成后自动复制译文", isOn: $autoCopy)
                Toggle("翻译完成后自动朗读译文", isOn: $autoSpeak)
                Toggle("记录最近翻译", isOn: $historyEnabled)
                LabeledContent("最近翻译") {
                    HStack {
                        Text("\(service.history.entries.count) 条").foregroundStyle(.secondary)
                        Button("清除") { service.history.clear() }
                            .disabled(service.history.entries.isEmpty)
                    }
                }
            }

            Section {
                permissionRow("辅助功能", granted: accessibilityTrusted, use: "划词翻译、贴回译文") {
                    AccessibilityPermission.requestIfNeeded()
                    AccessibilityPermission.openSettings()
                }
                permissionRow("屏幕与系统录音", granted: screenRecordingGranted, use: "截图翻译") {
                    ScreenRecordingPermission.request()
                    ScreenRecordingPermission.openSettings()
                }
            } header: {
                Text("权限")
            } footer: {
                Text("只在用到时需要。打开后回到这里，状态会自动更新。")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(height: 560)
        .sheet(item: $editing) { item in
            LLMServiceEditor(service: item.service, isNew: item.isNew, store: service.llmServices,
                             isShared: sync.isSynced(LLMServiceSync.recordID(item.service)))
        }
        // 开着编辑框时，同步来的改动先等着，免得改到一半服务变了或没了。
        .onChange(of: editing?.id) { _, id in service.llmServices.isEditing = id != nil }
        .onDisappear { service.llmServices.isEditing = false }
        #if DEBUG
        .onAppear {
            // 调试：--edit-llm-service 打开第一个服务的编辑框（截图检查用）。
            if ProcessInfo.processInfo.arguments.contains("--edit-llm-service"), let first = service.llmServices.services.first {
                editing = EditingService(service: first, isNew: false)
            }
        }
        #endif
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            accessibilityTrusted = AccessibilityPermission.isTrusted
            screenRecordingGranted = ScreenRecordingPermission.isGranted
        }
    }

    @ViewBuilder
    private var languageOptions: some View {
        ForEach(TranslateLanguage.common, id: \.self) { id in
            Text(TranslateLanguage.name(id)).tag(id)
        }
    }

    private func permissionRow(_ title: String, granted: Bool, use: String, open: @escaping () -> Void) -> some View {
        LabeledContent {
            HStack(spacing: 8) {
                Text(granted ? "已允许" : "未允许")
                    .foregroundStyle(granted ? Color.secondary : Color.orange)
                if !granted {
                    Button("去允许…", action: open)
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(use).font(AppFont.secondary).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - 系统翻译

@available(macOS 26, *)
private struct SystemTranslationSection: View {
    let firstLanguage: String
    let secondLanguage: String
    @AppStorage(TranslateSettings.appleEnabledKey) private var isEnabled = true
    @AppStorage(TranslateSettings.appleQualityKey) private var highFidelity = true
    @State private var packStatus: LanguageAvailability.Status?
    @State private var downloadConfiguration: TranslationSession.Configuration?
    @State private var downloadMessage: String?

    private var canChooseModel: Bool { SystemCompatibility.hasHighFidelityTranslation }

    var body: some View {
        Section {
            Toggle("使用系统翻译", isOn: $isEnabled)
            languagePackRow
            if let downloadMessage {
                Text(downloadMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if canChooseModel {
                Toggle("优先用高质量模型", isOn: $highFidelity)
            }
        } header: {
            Text("系统翻译")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("苹果自带的离线翻译：免费，不联网，文字不离开这台 Mac。第一次要下载语言包，也可以在系统设置 › 通用 › 语言与地区 › 翻译语言 里管理。"
                    + (canChooseModel ? "高质量模型更准、稍慢，这台 Mac 不支持时自动改用快速模型。" : ""))
                Button("打开「语言与地区」设置") { openLanguageSettings() }
                    .buttonStyle(.link)
            }
            .foregroundStyle(.secondary)
        }
    }

    private var languagePackRow: some View {
        LabeledContent("\(TranslateLanguage.name(secondLanguage)) ↔ \(TranslateLanguage.name(firstLanguage)) 语言包") {
            HStack(spacing: 8) {
                Text(packStatusText)
                    .foregroundStyle(packStatus == .installed ? Color.secondary : Color.orange)
                if packStatus == .supported {
                    Button("下载…") { requestDownload() }
                }
            }
        }
        .translationTask(downloadConfiguration) { session in
            do {
                try await session.prepareTranslation()
                downloadMessage = nil
            } catch {
                downloadMessage = "没有完成下载：\(error.localizedDescription)"
            }
            await refreshPackStatus()
        }
        .task(id: firstLanguage + secondLanguage) { await refreshPackStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshPackStatus() }
        }
    }

    private var packStatusText: String {
        switch packStatus {
        case .installed: "已下载"
        case .supported: "未下载"
        case .unsupported: "不支持这两种语言"
        case nil: "检查中…"
        @unknown default: "未知"
        }
    }

    private func refreshPackStatus() async {
        let forward = await AppleTranslateEngine.status(source: secondLanguage, target: firstLanguage)
        let backward = await AppleTranslateEngine.status(source: firstLanguage, target: secondLanguage)
        // 两个方向都下载好才算已下载。
        if forward == .installed, backward == .installed {
            packStatus = .installed
        } else if forward == .unsupported || backward == .unsupported {
            packStatus = .unsupported
        } else {
            packStatus = .supported
        }
    }

    /// 系统会弹出下载语言包的确认框。
    private func requestDownload() {
        downloadMessage = "请在弹出的系统窗口里确认下载。"
        let configuration = TranslationSession.Configuration(
            source: Locale.Language(identifier: secondLanguage),
            target: Locale.Language(identifier: firstLanguage)
        )
        if downloadConfiguration == configuration {
            downloadConfiguration?.invalidate()
        } else {
            downloadConfiguration = configuration
        }
    }

    private func openLanguageSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - 大模型服务

private struct EditingService: Identifiable {
    let service: LLMService
    let isNew: Bool
    var id: UUID { service.id }
}

/// 列表里的一行：开关、名称、模型和状态、调整顺序、编辑。
private struct LLMServiceRow: View {
    let service: LLMService
    let store: LLMServiceStore
    let sync: SettingsSyncController
    let edit: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Toggle(service.name, isOn: Binding(
                get: { service.isEnabled },
                set: { enabled in
                    var updated = service
                    updated.isEnabled = enabled
                    store.update(updated)
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text(service.name)
                Text(status.text)
                    .font(AppFont.secondary)
                    .foregroundStyle(status.ok ? Color.secondary : Color.orange)
            }
            Spacer()
            if store.services.count > 1 {
                Button {
                    store.move(service.id, by: -1)
                } label: {
                    Image(systemName: "chevron.up")
                }
                .buttonStyle(.borderless)
                .disabled(store.services.first?.id == service.id)
                .help("上移：排在前面的先显示")
                .accessibilityLabel("上移")
            }
            Button("编辑…", action: edit)
        }
    }

    private var status: (ok: Bool, text: String) {
        _ = store.keyRevision
        if service.model.trimmingCharacters(in: .whitespaces).isEmpty { return (false, "还没填模型") }
        if store.isConfigured(service) {
            return (true, sync.isEnabled && !LLMServiceSync.isShareable(service) ? "\(service.model) · 只在这台 Mac" : service.model)
        }
        if LLMAPI.endpoint(service.baseURL, protocolKind: service.protocolKind) == nil { return (false, "接口地址不对") }
        if sync.waitingKeys.contains(service.id.uuidString) { return (false, "等 API Key 从 iCloud 钥匙串传过来") }
        return (false, "还没填 API Key")
    }
}

/// 编辑一个大模型服务：地址、Key、模型（可以从厂商拉取列表）、测试。
private struct LLMServiceEditor: View {
    let isNew: Bool
    let store: LLMServiceStore
    /// 已经和其他 Mac 共用。
    let isShared: Bool
    @State private var draft: LLMService
    @State private var apiKey: String
    @State private var fetchedModels: [String] = []
    @State private var isFetchingModels = false
    @State private var isTesting = false
    @State private var result: (ok: Bool, text: String)?
    @State private var confirmingDelete = false
    @Environment(\.dismiss) private var dismiss

    init(service: LLMService, isNew: Bool, store: LLMServiceStore, isShared: Bool) {
        self.isNew = isNew
        self.isShared = isShared
        self.store = store
        _draft = State(initialValue: service)
        _apiKey = State(initialValue: isNew ? "" : store.apiKey(for: service))
    }

    private var provider: LLMProvider { draft.provider }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    LabeledContent("厂商", value: provider.name)
                    TextField("名称", text: $draft.name)
                    TextField("接口地址", text: $draft.baseURL, prompt: Text(provider.baseURL.isEmpty ? "https://example.com/v1" : provider.baseURL))
                    SecureField("API Key", text: $apiKey, prompt: Text(provider.requiresKey ? "必填" : "可以不填"))
                    HStack {
                        TextField("模型", text: $draft.model, prompt: Text(provider.defaultModel.isEmpty ? "模型名" : provider.defaultModel))
                        Menu {
                            let models = fetchedModels.isEmpty ? provider.suggestedModels : fetchedModels
                            if models.isEmpty {
                                Text("先点「获取列表」")
                            }
                            ForEach(models, id: \.self) { model in
                                Button(model) { draft.model = model }
                            }
                        } label: {
                            Image(systemName: "list.bullet")
                        }
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help(fetchedModels.isEmpty ? "推荐的模型" : "从厂商拉取到的模型")
                        Button(isFetchingModels ? "获取中…" : "获取列表") { fetchModels() }
                            .disabled(isFetchingModels)
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if let note = provider.note { Text(note) }
                        if let page = provider.keyPage, let url = URL(string: page) {
                            Link("去获取 API Key", destination: url)
                        }
                    }
                    .foregroundStyle(.secondary)
                }

                Section {
                    HStack {
                        Button(isTesting ? "测试中…" : "测试") { test() }
                            .disabled(isTesting)
                        if let result {
                            Label(result.text, systemImage: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(result.ok ? Color.green : Color.orange)
                                .lineLimit(3)
                                .textSelection(.enabled)
                        }
                    }
                } footer: {
                    Text("用「Hello, world!」试翻一次，会产生一次很小的调用费用。")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            HStack {
                if !isNew {
                    Button("删除服务", role: .destructive) { confirmingDelete = true }
                }
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "添加" : "保存") { save() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 520, height: 480)
        .confirmationDialog("删除「\(draft.name)」？", isPresented: $confirmingDelete) {
            Button("删除", role: .destructive) {
                store.remove(draft.id)
                dismiss()
            }
        } message: {
            Text(isShared ? "它的 API Key 也会从钥匙串里删掉。你其他 Mac 上的这个服务和 Key 会一起删除。" : "它的 API Key 也会从钥匙串里删掉。")
        }
    }

    private var trimmedKey: String { apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func save() {
        draft.name = draft.name.trimmingCharacters(in: .whitespaces).isEmpty ? provider.name : draft.name
        draft.baseURL = draft.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.model = draft.model.trimmingCharacters(in: .whitespacesAndNewlines)
        if isNew {
            store.insert(draft)
        } else {
            store.update(draft)
        }
        store.setAPIKey(trimmedKey, for: draft)
        dismiss()
    }

    private func test() {
        isTesting = true
        result = nil
        let engine = LLMTranslateEngine(service: draft, apiKey: trimmedKey)
        Task {
            do {
                let text = try await engine.translate(TranslateRequest(text: "Hello, world!", source: "en", target: "zh-Hans"))
                result = (true, "可以用：Hello, world! → \(text)")
            } catch {
                result = (false, error.localizedDescription)
            }
            isTesting = false
        }
    }

    private func fetchModels() {
        isFetchingModels = true
        result = nil
        Task {
            do {
                let models = try await LLMTranslateEngine.fetchModels(service: draft, apiKey: trimmedKey)
                fetchedModels = models
                result = models.isEmpty ? (false, "厂商没有返回模型列表，直接填模型名就行。") : (true, "拉取到 \(models.count) 个模型，点模型旁边的按钮选择。")
            } catch {
                result = (false, "拉取模型列表失败：\(error.localizedDescription)")
            }
            isFetchingModels = false
        }
    }
}
