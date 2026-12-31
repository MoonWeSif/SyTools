import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @AppStorage(SettingsKey.settingsTab) private var selection: SettingsTab = .general

    var body: some View {
        TabView(selection: $selection) {
            Tab("通用", systemImage: "gearshape", value: SettingsTab.general) {
                GeneralSettingsView()
            }
            Tab("书签", systemImage: "bookmark", value: SettingsTab.bookmarks) {
                BookmarkSettingsView()
            }
            Tab("翻译", systemImage: "translate", value: SettingsTab.translate) {
                TranslateSettingsView()
            }
            Tab("格式转换", systemImage: "arrow.triangle.2.circlepath", value: SettingsTab.convert) {
                ConvertSettingsView(model: AppServices.shared.convert.model)
            }
            Tab("同步", systemImage: "icloud", value: SettingsTab.sync) {
                SyncSettingsView()
            }
        }
        .frame(width: 560)
    }
}

// MARK: - 通用

private struct GeneralSettingsView: View {
    @Environment(HotKeyManager.self) private var hotKeys
    @AppStorage(SettingsKey.showMenuBarIcon) private var showMenuBarIcon = true
    @AppStorage(SettingsKey.dockIconMode) private var dockIconMode: DockIconMode = .whenWindowOpen
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginItemError: String?

    @AppStorage(SettingsKey.webSearchEngine) private var webSearchEngine: WebSearchEngine = .default

    var body: some View {
        Form {
            ForEach(hotKeyGroups, id: \.self) { group in
                Section {
                    ForEach(hotKeys.definitions.filter { $0.group == group }) { definition in
                        HotKeyRow(definition: definition)
                    }
                    if group == "启动器" {
                        Picker("没找到时用这个搜索", selection: $webSearchEngine) {
                            ForEach(WebSearchEngine.allCases) { engine in
                                Text(engine.name).tag(engine)
                            }
                        }
                    }
                } header: {
                    Text(group)
                } footer: {
                    if group == "启动器" {
                        Text("在任何应用里按下快捷键，搜索书签、命令和工具。输入工具名或关键词（如「书签」「sq」）后按 Tab 进入工具，⌘K 查看选中项的更多操作。没有快捷键的项目可以点一下录制。")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("系统") {
                Toggle("登录时自动启动", isOn: Binding(
                    get: { launchAtLogin },
                    set: { setLaunchAtLogin($0) }
                ))
                if let loginItemError {
                    Text(loginItemError)
                        .font(.callout)
                        .foregroundStyle(.red)
                }
                Toggle("在菜单栏显示图标", isOn: $showMenuBarIcon)
                Picker("Dock 图标", selection: $dockIconMode) {
                    ForEach(DockIconMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                if !showMenuBarIcon && dockIconMode == .never {
                    Text("菜单栏和 Dock 都不显示时，可以用快捷键，或在「应用程序」里再次打开 SyTools 来访问。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(height: 520)
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            loginItemError = nil
        } catch {
            loginItemError = "设置失败：\(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
}

// MARK: - 书签

private struct BookmarkSettingsView: View {
    @Environment(BookmarkStore.self) private var store
    @AppStorage(SettingsKey.openWithBundleID) private var openWith = ""
    @AppStorage(SettingsKey.fetchFavicons) private var fetchFavicons = true
    @AppStorage(SettingsKey.sidebarShowsCounts) private var sidebarShowsCounts = true
    @State private var browsers: [BrowserApp] = []

    var body: some View {
        Form {
            Section("打开方式") {
                Picker("用这个浏览器打开书签", selection: $openWith) {
                    Text("系统默认浏览器").tag("")
                    Divider()
                    ForEach(browsers) { browser in
                        Label {
                            Text(browser.name)
                        } icon: {
                            Image(nsImage: browser.icon)
                        }
                        .tag(browser.bundleID)
                    }
                }
            }

            Section("书签窗口") {
                Toggle("在侧边栏显示书签数量", isOn: $sidebarShowsCounts)
            }

            Section("网站图标") {
                Toggle("自动获取网站图标", isOn: $fetchFavicons)
                LabeledContent("缓存") {
                    Button("清除图标缓存") { FaviconService.shared.clearCache() }
                }
            }

            Section {
                LabeledContent("当前数据", value: "\(store.bookmarks.count) 个书签 · \(store.folders.count) 个文件夹")
                LabeledContent("导入与导出") {
                    HStack {
                        Menu("导入") {
                            Button("从文件导入…") { DataTransfer.importInteractively(into: store) }
                            Button("从 D 书签云端导入…") { AppServices.shared.windows.showLegacyImport() }
                        }
                        .fixedSize()
                        Menu("导出") {
                            Button("HTML（可导入浏览器）…") { DataTransfer.exportInteractively(store, format: .html) }
                            Button("JSON（D 书签兼容）…") { DataTransfer.exportInteractively(store, format: .json) }
                        }
                        .fixedSize()
                    }
                }
                LabeledContent("本地备份") {
                    HStack {
                        Button("从备份恢复…") { DataTransfer.restoreFromBackup(into: store) }
                        Button("在访达中显示") {
                            NSWorkspace.shared.activateFileViewerSelecting([store.fileURL])
                        }
                    }
                }
            } header: {
                Text("数据")
            } footer: {
                Text("数据保存在本机，每天自动备份一次，保留最近 14 天。")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(height: 440)
        .onAppear { browsers = BookmarkActions.installedBrowsers() }
    }
}

// MARK: - 同步

private struct SyncSettingsView: View {
    @Environment(CloudSyncController.self) private var sync
    @State private var deviceToRemove: DeviceSummary?
    @State private var confirmDeleteCloud = false
    @State private var isDeletingCloud = false

    var body: some View {
        Form {
            Section {
                Toggle("使用 iCloud 同步书签", isOn: Binding(
                    get: { sync.isEnabled && sync.isAvailable },
                    set: { sync.setEnabled($0) }
                ))
                .disabled(!sync.isAvailable)
                if case .unavailable(let reason) = sync.status {
                    Label(reason, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
            } footer: {
                Text("在登录同一个 Apple 账户的 Mac 之间自动同步书签、文件夹和打开记录。书签内容端到端加密，只有你自己的设备能读取。")
                    .foregroundStyle(.secondary)
            }

            SettingsSyncSection(sync: AppServices.shared.settingsSync, services: AppServices.shared.translate.llmServices)

            if sync.isAvailable && sync.isEnabled {
                Section("书签同步状态") {
                    LabeledContent("iCloud") {
                        Label(sync.status.title, systemImage: sync.status.symbol)
                            .foregroundStyle(sync.status.tint == .secondary ? Color.primary : sync.status.tint)
                    }
                    if let detail = sync.status.detail {
                        Text(detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if case .noAccount = sync.status {
                        Button("打开「Apple 账户」设置…") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.systempreferences.AppleIDSettings") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                    LabeledContent("上次同步", value: sync.lastSyncDate?.formatted(.relative(presentation: .named)) ?? "尚未同步")
                    if sync.pendingCount > 0 {
                        LabeledContent("等待上传", value: "\(sync.pendingCount) 项")
                    }
                    if let notice = sync.notice {
                        HStack(alignment: .firstTextBaseline) {
                            Label(notice, systemImage: "info.circle")
                                .font(.callout)
                            Spacer()
                            Button("好") { sync.dismissNotice() }
                                .controlSize(.small)
                        }
                    }
                    if sync.decision != nil {
                        SyncDecisionButtons()
                    }
                    HStack {
                        Spacer()
                        if sync.status == .syncing {
                            ProgressView().controlSize(.small)
                        }
                        Button("立即同步") { Task { await sync.syncNow() } }
                            .disabled(sync.status == .syncing || sync.decision != nil)
                    }
                }

                Section("设备") {
                    ForEach(sync.devices) { device in
                        HStack {
                            Image(systemName: "laptopcomputer")
                                .foregroundStyle(.secondary)
                                .frame(width: 22)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(device.id == sync.currentDeviceID ? "\(device.name)（本机）" : device.name)
                                Text(device.id == sync.currentDeviceID
                                     ? "这台 Mac"
                                     : "最后同步 \(device.lastSeen.formatted(.relative(presentation: .named)))")
                                    .font(AppFont.secondary)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if device.id != sync.currentDeviceID {
                                Button("移除…") { deviceToRemove = device }
                                    .controlSize(.small)
                            }
                        }
                    }
                }

                Section {
                    LabeledContent("重新上传") {
                        Button("重新上传本机数据") { sync.reuploadAll() }
                            .disabled(sync.status == .syncing)
                    }
                    LabeledContent("云端数据") {
                        Button("删除 iCloud 中的书签…", role: .destructive) { confirmDeleteCloud = true }
                            .disabled(isDeletingCloud)
                    }
                } header: {
                    Text("书签高级选项")
                } footer: {
                    Text("云端缺少数据时可以重新上传。删除 iCloud 中的书签后会关闭书签同步，本机的书签不受影响；其他设备会收到提示。")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(height: 560)
        .confirmationDialog(
            "移除「\(deviceToRemove?.name ?? "")」？",
            isPresented: Binding(get: { deviceToRemove != nil }, set: { if !$0 { deviceToRemove = nil } }),
            presenting: deviceToRemove
        ) { device in
            Button("移除", role: .destructive) { sync.removeDevice(id: device.id) }
        } message: { _ in
            Text("这台设备的打开记录会一并移除。如果它之后再同步，会重新出现在列表里。")
        }
        .confirmationDialog("删除 iCloud 中的所有书签？", isPresented: $confirmDeleteCloud) {
            Button("删除并关闭同步", role: .destructive) {
                isDeletingCloud = true
                Task {
                    await sync.deleteAllCloudData()
                    isDeletingCloud = false
                }
            }
        } message: {
            Text("云端的书签会被删除，书签同步随之关闭。本机的书签不受影响。其他设备会提示云端数据已被删除。")
        }
    }
}

// MARK: - 快捷键

private extension GeneralSettingsView {
    /// 设置里的分组顺序跟登记顺序一致。
    var hotKeyGroups: [String] {
        var seen = Set<String>()
        return hotKeys.definitions.map(\.group).filter { seen.insert($0).inserted }
    }
}

/// 一个快捷键：录制按钮、清除按钮，以及注册失败的提示。
private struct HotKeyRow: View {
    @Environment(HotKeyManager.self) private var hotKeys
    let definition: HotKeyDefinition

    var body: some View {
        LabeledContent(definition.title) {
            HStack(spacing: 6) {
                HotKeyRecorder(combo: Binding(
                    get: { hotKeys.combo(for: definition.id) },
                    set: { hotKeys.setCombo($0, for: definition.id) }
                )) { recording in
                    recording ? hotKeys.pause() : hotKeys.resume()
                }
                Button {
                    hotKeys.setCombo(nil, for: definition.id)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("清除")
                .opacity(hotKeys.combo(for: definition.id) == nil ? 0 : 1)
                .disabled(hotKeys.combo(for: definition.id) == nil)
            }
        }
        if hotKeys.failedIDs.contains(definition.id) {
            Label(failureText, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
        }
    }

    private var failureText: String {
        if let other = hotKeys.duplicate(of: definition.id) {
            return "和「\(other.title)」用了同一个快捷键，请换一个。"
        }
        if definition.id == HotKeyManager.launcherID {
            return "这个快捷键已被其他应用占用（uTools 默认也用 ⌥Space），请换一个，或先退出占用它的应用。"
        }
        return "这个快捷键已被其他应用占用，请换一个，或先退出占用它的应用。"
    }
}
