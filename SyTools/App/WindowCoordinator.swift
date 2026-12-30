import AppKit
import SwiftUI

/// 负责应用里普通窗口的显示和激活（各工具的窗口都经过 `present`）、书签主窗口、快速添加面板、设置窗口，
/// 以及 Dock 图标的显示策略和点 Dock 图标时打开哪个窗口。
final class WindowCoordinator: NSObject, NSWindowDelegate {
    static let bookmarksIdentifier = NSUserInterfaceItemIdentifier("SyTools.Bookmarks")
    /// 上次用的工具窗口（点 Dock 图标、又没有窗口开着时，打开它）。
    private static let lastMainWindowKey = "lastMainWindow"

    private let store: BookmarkStore
    private let ui: BookmarksUIState
    private let sync: CloudSyncController

    private var bookmarksWindow: NSWindow?
    private var quickAddWindow: NSWindow?
    private var appToRestoreAfterQuickAdd: NSRunningApplication?
    /// 最近一个在前台的别的 App。关掉最后一个窗口后把焦点还给它，不用再点一下就能接着打字。
    private var lastOtherApp: NSRunningApplication?

    init(store: BookmarkStore, ui: BookmarksUIState, sync: CloudSyncController) {
        self.store = store
        self.ui = ui
        self.sync = sync
    }

    var bookmarksUndoManager: UndoManager? { bookmarksWindow?.undoManager }
    /// 书签窗口（还没打开过时为 nil）。侧边栏拖放用它把鼠标位置换算到窗口里。
    var bookmarksWindowIfLoaded: NSWindow? { bookmarksWindow }

    // MARK: - 书签主窗口

    func showBookmarks(reveal bookmarkID: String? = nil) {
        let window = bookmarksWindow ?? makeBookmarksWindow()
        bookmarksWindow = window
        present(window)
        if let bookmarkID {
            ui.reveal(bookmarkID: bookmarkID, in: store)
        }
    }

    // MARK: - 显示和激活窗口（所有工具共用）

    /// 显示一个普通窗口，并让它成为最前面的焦点窗口。书签、翻译、导入等窗口都从这里打开。
    ///
    /// SyTools 平时在后台（菜单栏应用），窗口多半是从启动器、全局快捷键、菜单栏打开的。
    /// 这种情况下 `NSApp.activate()` 只是「请求」，系统常常拒绝：窗口出来了，却不在前台、没有焦点，
    /// 要点一下 Dock 图标才行（2026-12-10 你遇到的问题）。所以这里用 `activateForeground()`，
    /// 并在下一轮主循环再确认一次。
    func present(_ window: NSWindow) {
        rememberFrontmostApp()
        setActivationPolicy(forcingRegular: true)
        #if DEBUG
        if DebugOptions.noFocus {
            window.orderFrontRegardless()
            return
        }
        #endif
        if window.isMiniaturized { window.deminiaturize(nil) }
        Self.activateForeground()
        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async {
            if !NSApp.isActive { Self.activateForeground() }
            if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
        }
    }

    /// 把应用切到前台。`activate(ignoringOtherApps:)` 从 macOS 14 起标为弃用，但对菜单栏应用从后台打开窗口，
    /// 它仍是唯一可靠的办法（`NSApp.activate()` 会被系统拒绝，见 Apple 开发者论坛 thread 836619；
    /// OpenJDK 在 macOS 15 上也改回了这个调用）。
    static func activateForeground() {
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 记下当前在前台的别的 App（打开窗口之前调用）。
    private func rememberFrontmostApp() {
        if let app = NSWorkspace.shared.frontmostApplication, app != NSRunningApplication.current {
            lastOtherApp = app
        }
    }

    /// 关掉的是最后一个工具窗口、SyTools 还在前台：把焦点还给之前用的 App（Esc、⌘W、红色按钮关窗都一样）。
    /// 不这样做的话，SyTools 没有窗口了却还占着前台，键盘输入没有去处，要点一下别的窗口才行。
    private func returnFocusIfLastWindowClosed(_ closed: NSWindow) {
        guard isAppWindow(closed), !hasVisibleAppWindow, NSApp.isActive else { return }
        // 还有启动器、划词小窗这类面板开着并且有焦点，就不动。
        if let key = NSApp.keyWindow, key !== closed, key.isVisible { return }
        guard let app = lastOtherApp, !app.isTerminated else { return }
        app.activate()
    }

    /// 点 Dock 图标：已经有窗口开着就把最近用的那个放到最前面（不额外打开别的窗口）；
    /// 没有窗口开着就打开上次用的工具窗口（书签或翻译）。
    func reopenFromDock() {
        let candidates = NSApp.orderedWindows.filter(isAppWindow)
        if let window = candidates.first(where: \.isVisible) ?? NSApp.windows.first(where: { isAppWindow($0) && $0.isMiniaturized }) {
            present(window)
            return
        }
        let last = UserDefaults.standard.string(forKey: Self.lastMainWindowKey).map { NSUserInterfaceItemIdentifier(rawValue: $0) }
        if let last, let open = Self.toolWindows[last] {
            open()
        } else {
            showBookmarks()
        }
    }

    /// 各工具的主窗口：标识 → 怎么打开。点 Dock 图标、又没有窗口开着时，打开上次用的那个。
    /// 新工具的窗口在这里登记一行即可。
    static let toolWindows: [NSUserInterfaceItemIdentifier: () -> Void] = [
        bookmarksIdentifier: { AppServices.shared.windows.showBookmarks() },
        TranslateWindowController.identifier: { AppServices.shared.translate.openWindow() },
        ExifWindowController.identifier: { AppServices.shared.exif.show() },
        ConvertWindowController.identifier: { AppServices.shared.convert.show() },
        MarkdownEditorController.identifier: { AppServices.shared.markdownEditor.show() },
        ImagePDFController.identifier: { AppServices.shared.imagePDF.show() },
    ]

    /// 应用自己的普通窗口（不算启动器、划词小窗这些浮动面板）。
    private func isAppWindow(_ window: NSWindow) -> Bool {
        !(window is NSPanel)
            && window.styleMask.contains(.titled)
            && (window.level == .normal || window.identifier == TranslateWindowController.identifier)
            && window !== quickAddWindow
    }

    /// 打开书签窗口，选中这个书签并弹出编辑框（启动器 ⌘K「编辑…」）。
    func editBookmark(_ bookmarkID: String) {
        guard store.bookmark(id: bookmarkID) != nil else { return }
        showBookmarks(reveal: bookmarkID)
        ui.editor = EditorRequest(mode: .edit(bookmarkID))
    }

    func presentAddBookmark(prefill: BookmarkDraft? = nil) {
        if bookmarksWindow?.isVisible == true {
            showBookmarks()
            var draft = prefill ?? BookmarkDraft()
            if prefill == nil { draft.folderID = ui.currentFolderID ?? BookmarkDraft.lastUsedFolderID(in: store) }
            ui.editor = EditorRequest(mode: .add(draft))
        } else {
            showQuickAdd(prefill: prefill ?? BookmarkDraft(folderID: BookmarkDraft.lastUsedFolderID(in: store)), restoring: nil)
        }
    }

    private func makeBookmarksWindow() -> NSWindow {
        let root = BookmarksRootView()
            .environment(store)
            .environment(ui)
            .environment(sync)
        let controller = NSHostingController(rootView: root)
        controller.sceneBridgingOptions = [.all]

        let window = ToolWindow(contentViewController: controller)
        window.identifier = Self.bookmarksIdentifier
        window.title = "书签"
        // Esc：先退出输入框（搜索框有字先清空），再关窗。改名、外观弹窗这两层由书签自己处理。
        window.escapeRule = .leaveTextInputFirst
        window.handleEscape = { [ui] in
            if ui.renamingFolderID != nil {
                ui.renamingFolderID = nil
                return true
            }
            if ui.appearanceEditingFolderID != nil {
                ui.appearanceEditingFolderID = nil
                return true
            }
            return false
        }
        window.focusAfterLeavingTextInput = { [ui] in ui.listFocusRequest = UUID() }
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        // 最小尺寸不在这里设：NSHostingController 会按 SwiftUI 内容的最小尺寸（各栏最小宽度）覆盖它。
        window.setContentSize(NSSize(width: 1120, height: 700))
        window.delegate = self
        if !window.setFrameUsingName("SyTools.Bookmarks") {
            window.center()
        }
        window.setFrameAutosaveName("SyTools.Bookmarks")
        return window
    }

    // MARK: - 快速添加（从启动器或菜单栏收藏当前网页）

    func quickAddFromFrontmostBrowser() {
        let front = NSWorkspace.shared.frontmostApplication
        Task {
            let page = await BrowserBridge.currentPage(of: front)
            var draft = BookmarkDraft(folderID: BookmarkDraft.lastUsedFolderID(in: store))
            if let page {
                draft.title = page.title
                draft.url = page.url
            }
            showQuickAdd(prefill: draft, restoring: front)
        }
    }

    func showQuickAdd(prefill: BookmarkDraft, restoring previousApp: NSRunningApplication?) {
        quickAddWindow?.close()
        if let previousApp, previousApp != NSRunningApplication.current {
            appToRestoreAfterQuickAdd = previousApp
        } else {
            appToRestoreAfterQuickAdd = nil
        }

        let editor = BookmarkEditorView(
            request: EditorRequest(mode: .add(prefill)),
            onFinish: { [weak self] saved in self?.finishQuickAdd(saved: saved) }
        )
        .environment(store)

        let controller = NSHostingController(rootView: editor)
        controller.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: controller)
        window.title = "添加书签"
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.delegate = self
        window.center()
        quickAddWindow = window

        setActivationPolicy(forcingRegular: false)
        Self.activateForeground()
        window.makeKeyAndOrderFront(nil)
    }

    private func finishQuickAdd(saved: Bool) {
        quickAddWindow?.close()
        quickAddWindow = nil
        if let app = appToRestoreAfterQuickAdd {
            app.activate()
        }
        appToRestoreAfterQuickAdd = nil
    }

    // MARK: - 设置窗口

    /// SwiftUI 的 Settings 场景只能通过菜单项打开，这里找到「设置…」菜单项并触发它。
    func showSettings(tab: SettingsTab? = nil) {
        if let tab { UserDefaults.standard.set(tab.rawValue, forKey: SettingsKey.settingsTab) }
        setActivationPolicy(forcingRegular: true)
        Self.activateForeground()
        DispatchQueue.main.async {
            if let (menu, index) = Self.findMenuItem(keyEquivalent: ",", in: NSApp.mainMenu) {
                menu.performActionForItem(at: index)
            } else {
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            }
        }
    }

    private static func findMenuItem(keyEquivalent: String, in menu: NSMenu?) -> (NSMenu, Int)? {
        guard let menu else { return nil }
        for (index, item) in menu.items.enumerated() {
            if item.keyEquivalent == keyEquivalent,
               item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask) == .command {
                return (menu, index)
            }
            if let found = findMenuItem(keyEquivalent: keyEquivalent, in: item.submenu) {
                return found
            }
        }
        return nil
    }

    // MARK: - Dock 图标策略

    func startManagingActivationPolicy() {
        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { notification in
            MainActor.assumeIsolated {
                AppServices.shared.windows.setActivationPolicy(forcingRegular: false)
                // 记下最近用的工具窗口，点 Dock 图标时打开它。
                if let identifier = (notification.object as? NSWindow)?.identifier, Self.toolWindows[identifier] != nil {
                    UserDefaults.standard.set(identifier.rawValue, forKey: Self.lastMainWindowKey)
                }
            }
        }
        center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { notification in
            let closed = notification.object as? NSWindow
            DispatchQueue.main.async {
                let windows = AppServices.shared.windows
                windows.setActivationPolicy(forcingRegular: false)
                if let closed { windows.returnFocusIfLastWindowClosed(closed) }
            }
        }
        // 记下最近在前台的别的 App（从 Dock、⌘Tab 切过来时 present 不一定被调用）。
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app != NSRunningApplication.current else { return }
            MainActor.assumeIsolated { AppServices.shared.windows.lastOtherApp = app }
        }
        rememberFrontmostApp()
        center.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppServices.shared.windows.setActivationPolicy(forcingRegular: false) }
        }
        setActivationPolicy(forcingRegular: false)
    }

    func setActivationPolicy(forcingRegular: Bool) {
        let mode = DockIconMode(rawValue: UserDefaults.standard.string(forKey: SettingsKey.dockIconMode) ?? "") ?? .whenWindowOpen
        let wantsRegular: Bool
        switch mode {
        case .always: wantsRegular = true
        case .never: wantsRegular = false
        case .whenWindowOpen: wantsRegular = forcingRegular || hasVisibleAppWindow
        }
        let policy: NSApplication.ActivationPolicy = wantsRegular ? .regular : .accessory
        if NSApp.activationPolicy() != policy {
            NSApp.setActivationPolicy(policy)
        }
    }

    private var hasVisibleAppWindow: Bool {
        NSApp.windows.contains { $0.isVisible && isAppWindow($0) }
    }

    // MARK: - 从 D 书签云端导入

    private var legacyImportWindow: NSWindow?

    func showLegacyImport() {
        if let window = legacyImportWindow {
            present(window)
            return
        }
        let view = LegacyImportView { [weak self] in self?.legacyImportWindow?.close() }
            .environment(store)
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = "从 D 书签云端导入"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        legacyImportWindow = window
        present(window)
    }

    // MARK: - 同步提示

    private var syncDecisionPresenter: SyncDecisionPresenter?

    /// 启动完成后调用：同步需要用户决定时弹出提示。
    func startPresentingSyncDecisions() {
        guard syncDecisionPresenter == nil else { return }
        syncDecisionPresenter = SyncDecisionPresenter(sync: sync) { [weak self] in self?.bookmarksWindow }
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) {
        // 书签窗口切到前台时拉取一次（最多每分钟一次），防止推送延迟。
        if (notification.object as? NSWindow) === bookmarksWindow {
            ui.windowIsKey = true
            sync.fetchIfStale(minimumInterval: 60)
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        if (notification.object as? NSWindow) === bookmarksWindow {
            ui.windowIsKey = false
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === bookmarksWindow { ui.windowIsKey = false }
        if window === quickAddWindow {
            quickAddWindow = nil
        }
        if window === legacyImportWindow {
            legacyImportWindow = nil
        }
        if window === bookmarksWindow {
            store.saveNow()
        }
    }
}
