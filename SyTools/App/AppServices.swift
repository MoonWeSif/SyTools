import AppKit

/// 全局服务容器。所有工具共享同一套基础设施（快捷键、启动器、窗口）。
/// 注意：这里的初始化过程中不能访问 `AppServices.shared`，依赖都通过参数传入。
final class AppServices {
    static let shared = AppServices()

    let bookmarks: BookmarkStore
    let sync: CloudSyncController
    let ui: BookmarksUIState
    let hotKeys: HotKeyManager
    let windows: WindowCoordinator
    let launcher: LauncherController
    let translate: TranslateService
    /// 本机应用的目录（启动器里搜应用）。
    let apps: AppCatalog
    /// 照片信息（EXIF）查看器。
    let exif = ExifWindowController()
    /// 格式转换。
    let convert = ConvertWindowController()
    /// Markdown 编辑（粘贴文字转 PDF）。
    let markdownEditor = MarkdownEditorController()
    /// 图片转 PDF（粘贴、排序、处理图片）。
    let imagePDF = ImagePDFController()
    /// 设置和 API Key 在几台 Mac 之间同步（和书签同步分开开关）。
    let settingsSync: SettingsSyncController

    private init() {
        var device = DeviceIdentity.current()
        #if DEBUG
        // 调试：同一台 Mac 上开几个实例模拟几台设备（同步实测，见 DebugSyncCheck）。
        let environment = ProcessInfo.processInfo.environment
        if let id = environment["SYTOOLS_DEVICE_ID"], !id.isEmpty {
            device = DeviceIdentity(id: id, name: environment["SYTOOLS_DEVICE_NAME"] ?? id)
        }
        #endif
        let store = BookmarkStore(fileURL: AppPaths.libraryFile, device: device)
        let ui = BookmarksUIState()
        var availability = CloudAvailability.current()
        #if DEBUG
        // 调试：--simulate-cloud 用一个不联网的传输层预览「同步可用」时的界面。
        let simulateCloud = ProcessInfo.processInfo.arguments.contains("--simulate-cloud")
        if simulateCloud { availability = .available }
        #endif
        let containerIdentifier = availability.containerIdentifier ?? ""
        let sync = CloudSyncController(
            store: store,
            stateURL: AppPaths.syncDirectory(for: AppPaths.libraryFile).appendingPathComponent("state.json"),
            availability: availability
        ) {
            #if DEBUG
            if simulateCloud { return InertTransport() }
            #endif
            return CloudKitTransport(containerIdentifier: containerIdentifier)
        }
        let windows = WindowCoordinator(store: store, ui: ui, sync: sync)

        self.bookmarks = store
        self.ui = ui
        self.sync = sync
        self.windows = windows
        self.hotKeys = HotKeyManager()
        let translate = TranslateService(historyURL: AppPaths.isRunningTests ? nil : AppPaths.supportDirectory.appendingPathComponent("translate-history.json"))
        #if DEBUG
        // 调试：--translate-mock 用假引擎（截图检查界面用，不依赖语言包和网络）。
        if ProcessInfo.processInfo.arguments.contains("--translate-mock") { translate.engineOverride = SystemCompatibility.hasSystemTranslation ? [MockTranslateEngine(), MockSystemTranslateEngine()] : [MockTranslateEngine()] }
        #endif
        self.translate = translate
        settingsSync = Self.makeSettingsSync(
            node: device.id, hotKeys: hotKeys, translate: translate, convert: convert, markdownEditor: markdownEditor, imagePDF: imagePDF
        )
        let apps = AppCatalog()
        self.apps = apps
        let launcher = LauncherController(tools: [
            // 应用排第一：分数相同时，应用这一组排在书签前面。
            AppLauncherTool(catalog: apps),
            BookmarkLauncherTool(store: store, windows: windows),
            CommandLauncherTool(windows: windows),
            TranslateLauncherTool(service: translate),
            ExifLauncherTool(controller: exif),
            ConvertLauncherTool(controller: convert),
            PDFMakerLauncherTool(markdown: markdownEditor, images: imagePDF),
            WebSearchLauncherTool(),
        ])
        self.launcher = launcher
        translate.preview.onUpdate = { [weak launcher] in launcher?.model.refreshIfShowingRoot() }
        // 应用列表扫描完（或有变化）时刷新启动器；正在看 ⌘K 操作列表时不打断。
        apps.onUpdate = { [weak launcher] in
            guard let model = launcher?.model, model.actionTarget == nil else { return }
            model.refresh()
        }
        translate.showSettings = { [weak windows] in windows?.showSettings(tab: .translate) }

        store.onChange = { [weak sync] changes in sync?.localChanges(changes) }
        store.onUsageChange = { [weak sync] in sync?.usageDidChange() }
    }
}

nonisolated enum SettingsKey {
    static let launcherHotKey = "launcherHotKey"
    /// 其他全局快捷键：`hotKey.<id>`，值是 `KeyCombo.rawValue`，空字符串表示用户清除了。
    static func hotKey(_ id: String) -> String { "hotKey." + id }
    static let webSearchEngine = "webSearchEngine"
    static let showMenuBarIcon = "showMenuBarIcon"
    static let dockIconMode = "dockIconMode"
    static let openWithBundleID = "openWithBundleID"
    static let fetchFavicons = "fetchFavicons"
    static let showInspector = "showInspector"
    static let expandedFolders = "expandedFolders"
    static let lastAddFolderID = "lastAddFolderID"
    static let bookmarkSort = "bookmarkSort"
    static let bookmarkColumns = "bookmarkColumns"
    /// 每个侧边栏项的视图、排序、分组（JSON）。
    static let listPreferences = "bookmarkListPreferences"
    static let sidebarShowsCounts = "sidebarShowsCounts"
    /// 文件夹选择器里「最近使用」的文件夹。
    static let recentFolderIDs = "recentFolderIDs"
    static let hasLaunchedBefore = "hasLaunchedBefore"
    static let settingsTab = "settingsTab"

    /// 「从 D 书签云端导入」记住的 WebDAV 地址、用户名和目录（密码在钥匙串里）。
    static let legacyWebDAVURL = "legacyImport.webdavURL"
    static let legacyWebDAVUsername = "legacyImport.webdavUsername"
    static let legacyWebDAVFolder = "legacyImport.webdavFolder"
}

#if DEBUG
/// 调试用的传输层：什么都不上传，只用来预览同步界面。
final class InertTransport: SyncTransport {
    weak var delegate: SyncTransportDelegate?
    func start(stateData: Data?) {}
    func stop() {}
    func addPending(saves: [RecordRef], deletes: [RecordRef]) {}
    func removePending(saves: [RecordRef], deletes: [RecordRef]) {}
    func addPendingZoneSave() {}
    func addPendingZoneDelete() {}
    func fetchChanges() async throws {
        delegate?.transportWillFetch()
        delegate?.transportDidFetch(succeeded: true)
    }
    func sendChanges() async throws {}
    func accountStatus() async -> CloudAccountStatus { .available }
}
#endif

nonisolated enum SettingsTab: String {
    case general
    case bookmarks
    case translate
    case convert
    case sync
}

nonisolated enum DockIconMode: String, CaseIterable, Identifiable {
    case whenWindowOpen
    case always
    case never

    var id: String { rawValue }

    var title: String {
        switch self {
        case .whenWindowOpen: "仅在窗口打开时"
        case .always: "始终显示"
        case .never: "从不显示"
        }
    }
}

nonisolated enum AppPaths {
    static let bundleID = Bundle.main.bundleIdentifier ?? "com.syferie.SyTools"

    /// 是否作为单元测试的宿主运行（这时不注册快捷键、不打开窗口、不启动同步）。
    static let isRunningTests: Bool = {
        let environment = ProcessInfo.processInfo.environment
        return environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }()

    static var supportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #if DEBUG
        // 调试版默认用单独的目录，也可以用环境变量指向临时目录，避免动到真实数据。
        if let override = ProcessInfo.processInfo.environment["SYTOOLS_DATA_DIR"], !override.isEmpty {
            return ensure(URL(fileURLWithPath: override, isDirectory: true))
        }
        return ensure(base.appendingPathComponent("SyTools Debug", isDirectory: true))
        #else
        return ensure(base.appendingPathComponent("SyTools", isDirectory: true))
        #endif
    }

    static var libraryFile: URL {
        supportDirectory.appendingPathComponent("bookmarks.json")
    }

    static var backupsDirectory: URL {
        backupsDirectory(for: libraryFile)
    }

    /// 备份放在数据文件旁边的 Backups 目录里。
    static func backupsDirectory(for libraryFile: URL) -> URL {
        ensure(libraryFile.deletingLastPathComponent().appendingPathComponent("Backups", isDirectory: true))
    }

    /// 同步状态（引擎进度、记录元数据、待上传列表）。
    static func syncDirectory(for libraryFile: URL) -> URL {
        ensure(libraryFile.deletingLastPathComponent().appendingPathComponent("Sync", isDirectory: true))
    }

    static var faviconDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return ensure(base.appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent("Favicons", isDirectory: true))
    }

    private static func ensure(_ url: URL) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
