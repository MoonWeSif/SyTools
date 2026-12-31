import AppKit
import Carbon.HIToolbox

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // 作为单元测试宿主运行时不做任何启动工作（不注册快捷键、不开窗口、不连 iCloud）。
        guard !AppPaths.isRunningTests else { return }
        let services = AppServices.shared

        services.hotKeys.define(Self.hotKeyDefinitions())
        services.windows.startManagingActivationPolicy()

        // 首次启动时打开书签窗口，方便导入数据。
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: SettingsKey.hasLaunchedBefore) {
            defaults.set(true, forKey: SettingsKey.hasLaunchedBefore)
            services.windows.showBookmarks()
        }

        #if DEBUG
        // --sync-offline：不启动同步（模拟离线时的修改）；--sync-step：同步实测，不弹询问窗口。
        let arguments = ProcessInfo.processInfo.arguments
        if !arguments.contains("--sync-offline") {
            services.sync.start()
            services.settingsSync.start()
        }
        if !arguments.contains("--sync-step") { services.windows.startPresentingSyncDecisions() }
        #else
        services.sync.start()
        services.settingsSync.start()
        services.windows.startPresentingSyncDecisions()
        #endif
        if services.sync.isAvailable {
            // CloudKit 通过静默推送通知其他设备的修改。
            NSApplication.shared.registerForRemoteNotifications()
        }
        // 访达右键 › 服务 ›「用 SyTools 查看照片信息」「用 SyTools 转换格式」（Info.plist 里登记的 NSServices）。
        NSApp.servicesProvider = Self.finderServiceProvider
        NSUpdateDynamicServices()
        // 格式转换完成的通知：点通知在访达中显示新文件。
        ConvertNotifier.shared.install()
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                AppServices.shared.sync.fetchIfStale(minimumInterval: 0)
                AppServices.shared.settingsSync.refresh()
            }
        }

        // iCloud 钥匙串里的 Key 变了系统不通知，切到前台时看一眼。
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppServices.shared.settingsSync.refresh() }
        }

        #if DEBUG
        runDebugLaunchActions(services)
        #endif
    }

    /// 服务菜单的提供者（NSApp.servicesProvider 不保留它，这里留一份）。
    private static let finderServiceProvider = FinderServiceProvider()

    /// 所有全局快捷键，按设置里显示的顺序。新工具在这里登记自己的快捷键。
    private static func hotKeyDefinitions() -> [HotKeyDefinition] {
        [
            HotKeyDefinition(id: HotKeyManager.launcherID, group: "启动器", title: "打开启动器", defaultCombo: .defaultLauncher) {
                AppServices.shared.launcher.toggle()
            },
            HotKeyDefinition(id: "bookmarks.search", group: "书签", title: "搜索书签", defaultCombo: nil) {
                AppServices.shared.launcher.toggle(tool: "bookmarks")
            },
            HotKeyDefinition(id: "bookmarks.quickAdd", group: "书签", title: "收藏当前网页", defaultCombo: nil) {
                AppServices.shared.windows.quickAddFromFrontmostBrowser()
            },
            HotKeyDefinition(id: "bookmarks.window", group: "书签", title: "打开书签窗口", defaultCombo: nil) {
                AppServices.shared.windows.showBookmarks()
            },
            HotKeyDefinition(id: "translate.input", group: "翻译", title: "翻译窗口", defaultCombo: KeyCombo(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(optionKey))) {
                AppServices.shared.translate.toggleWindow()
            },
            HotKeyDefinition(id: "translate.selection", group: "翻译", title: "划词翻译", defaultCombo: KeyCombo(keyCode: UInt32(kVK_ANSI_D), modifiers: UInt32(optionKey))) {
                AppServices.shared.translate.translateSelection()
            },
            HotKeyDefinition(id: "translate.screenshot", group: "翻译", title: "截图翻译", defaultCombo: KeyCombo(keyCode: UInt32(kVK_ANSI_S), modifiers: UInt32(optionKey))) {
                AppServices.shared.translate.translateScreenshot()
            },
            HotKeyDefinition(id: "exif.finderSelection", group: "照片信息", title: "查看访达所选照片的信息", defaultCombo: nil) {
                AppServices.shared.exif.showFinderSelection()
            },
            HotKeyDefinition(id: "convert.finderSelection", group: "格式转换", title: "转换访达所选的文件", defaultCombo: nil) {
                Task {
                    if case let .files(urls) = await FinderSelection.read(), !urls.isEmpty {
                        AppServices.shared.convert.show(urls)
                    } else {
                        AppServices.shared.convert.show()
                    }
                }
            },
            HotKeyDefinition(id: "markdown.clipboard", group: "转 PDF", title: "把剪贴板里的文字转成 PDF", defaultCombo: nil) {
                AppServices.shared.markdownEditor.showWithClipboard()
            },
            HotKeyDefinition(id: "imagePDF.clipboard", group: "转 PDF", title: "把剪贴板里的图片转成 PDF", defaultCombo: nil) {
                AppServices.shared.imagePDF.showWithClipboard()
            },
        ]
    }

    #if DEBUG
    /// 调试用启动参数：--import <文件>、--show-bookmarks、--show-launcher、--show-quick-add
    private func runDebugLaunchActions(_ services: AppServices) {
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "--import"), arguments.indices.contains(index + 1) {
            let url = URL(fileURLWithPath: arguments[index + 1])
            if let library = try? BookmarkImporter.parse(fileURL: url) {
                let summary = services.bookmarks.merge(library)
                NSLog("SyTools debug import: +\(summary.addedBookmarks) bookmarks, +\(summary.addedFolders) folders, skipped \(summary.skippedDuplicates)")
            }
        }
        if arguments.contains("--show-bookmarks") {
            services.windows.showBookmarks()
        }
        if arguments.contains("--show-quick-add") {
            services.windows.showQuickAdd(prefill: BookmarkDraft(title: "Apple", url: "https://www.apple.com"), restoring: nil)
        }
        // --legacy-import <服务器>|<用户名>|<密码>|<目录>：不经过界面运行「从 D 书签云端导入」。
        if let index = arguments.firstIndex(of: "--legacy-import"), arguments.indices.contains(index + 1) {
            let parts = arguments[index + 1].split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            if parts.count == 4 {
                let config = WebDAVConfig(serverURL: parts[0], username: parts[1], password: parts[2], folder: parts[3])
                Task {
                    do {
                        let message = try await LegacyImport.run(config: config, into: services.bookmarks, undoManager: nil)
                        NSLog("SyTools legacy import: \(message)")
                    } catch {
                        NSLog("SyTools legacy import failed: \(CloudSyncController.describe(error))")
                    }
                }
            }
        }
        if let index = arguments.firstIndex(of: "--settings-tab"), arguments.indices.contains(index + 1) {
            UserDefaults.standard.set(arguments[index + 1], forKey: SettingsKey.settingsTab)
        }
        if arguments.contains("--show-settings") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { services.windows.showSettings() }
        }
        if arguments.contains("--show-launcher") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { services.launcher.show() }
        }
        if let index = arguments.firstIndex(of: "--launcher-query"), arguments.indices.contains(index + 1) {
            let query = arguments[index + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { services.launcher.model.query = query }
        }
        // --show-translate <文字>：打开划词翻译小窗（不读选中文字）。
        if let index = arguments.firstIndex(of: "--show-translate"), arguments.indices.contains(index + 1) {
            let text = arguments[index + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { services.translate.panel.show(text: text, sourceApp: nil) }
        }
        // --show-translate-window <文字> [--translate-mode translate|polish|explain]：打开翻译窗口。
        if let index = arguments.firstIndex(of: "--show-translate-window"), arguments.indices.contains(index + 1) {
            let text = arguments[index + 1]
            let mode = arguments.firstIndex(of: "--translate-mode").flatMap { arguments.indices.contains($0 + 1) ? TranslateMode(rawValue: arguments[$0 + 1]) : nil }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { services.translate.openWindow(text: text.isEmpty ? nil : text, mode: mode) }
        }
        // --simulate-dock-reopen：两秒后模拟点一次 Dock 图标（检查不会多开书签窗口）。
        if arguments.contains("--simulate-dock-reopen") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                _ = self.applicationShouldHandleReopen(NSApp, hasVisibleWindows: true)
            }
        }
        // --show-translate-notice accessibility|screen：显示缺权限的提示。
        if let index = arguments.firstIndex(of: "--show-translate-notice"), arguments.indices.contains(index + 1) {
            let notice: TranslatePanelState.Notice = arguments[index + 1] == "screen" ? .screenRecording : .accessibility
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { services.translate.panel.showNotice(notice) }
        }
        // --launcher-keys <按键…>：查询填好后，依次模拟面板里的按键：tab、enter（↩）、actions（⌘K）、down、esc、back（空输入时 ⌫）、type:<文字>。
        if let index = arguments.firstIndex(of: "--launcher-keys"), arguments.indices.contains(index + 1) {
            let keys = arguments[index + 1].split(separator: ",").map(String.init)
            for (offset, key) in keys.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2 + Double(offset) * 0.4) {
                    let model = services.launcher.model
                    switch key {
                    case "tab": model.enterSelected()
                    case "enter": model.activate()
                    case "actions": model.toggleActions()
                    case "down": model.moveSelection(by: 1)
                    case "esc": model.actionTarget != nil ? model.hideActions() : (model.query.isEmpty ? model.exitTool() : (model.query = ""))
                    case "back": model.actionTarget != nil ? model.hideActions() : model.exitTool()
                    default:
                        if key.hasPrefix("type:") { model.query = String(key.dropFirst(5)) }
                    }
                }
            }
        }
        if let index = arguments.firstIndex(of: "--select-first"), arguments.indices.contains(index + 1) {
            let count = Int(arguments[index + 1]) ?? 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                // 从当前显示的内容里选前几个。
                let ids = BookmarkListing(store: services.bookmarks, ui: services.ui).bookmarks.prefix(count).map(\.id)
                services.ui.selection = Set(ids)
            }
        }
        // 界面状态（截图检查用）：--view list|table、--sidebar all|starred|recent|frequent|unfiled|folder:<序号>、
        // --group none|folder|site|dateAdded、--search <文字>、--star-first <数量>、--folder-appearance <序号>、
        // --appearance light|dark、--focus-list
        func value(_ flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
            return arguments[index + 1]
        }
        if let appearance = value("--appearance") {
            NSApp.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        }
        if let count = value("--star-first").flatMap(Int.init) {
            let ids = services.bookmarks.bookmarks.sorted { $0.createdAt > $1.createdAt }.prefix(count).map(\.id)
            services.bookmarks.setStarred(Set(ids), true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            let ui = services.ui
            let folders = services.bookmarks.flattenedFolders()
            if let sidebar = value("--sidebar") {
                switch sidebar {
                case "starred": ui.sidebarSelection = .starred
                case "recent": ui.sidebarSelection = .recent
                case "frequent": ui.sidebarSelection = .frequent
                case "unfiled": ui.sidebarSelection = .unfiled
                default:
                    if sidebar.hasPrefix("folder:"), let n = Int(sidebar.dropFirst(7)), folders.indices.contains(n) {
                        ui.sidebarSelection = .folder(folders[n].folder.id)
                    } else {
                        ui.sidebarSelection = .all
                    }
                }
            }
            if let mode = value("--view").flatMap(BookmarkViewMode.init(rawValue:)) { ui.viewMode = mode }
            if let inspector = value("--inspector") { ui.showInspector = inspector == "show" }
            if let grouping = value("--group").flatMap(BookmarkGrouping.init(rawValue:)) { ui.currentPreferences.grouping = grouping }
            if let query = value("--search") { ui.searchText = query }
            // --window-size 宽x高：把书签窗口调到指定大小（检查窄窗口布局）；--collapse-sidebar：收起侧边栏。
            if let window = NSApp.windows.first(where: { $0.isVisible && $0.toolbar != nil }) {
                if let size = value("--window-size")?.split(separator: "x").compactMap({ Double($0) }), size.count == 2 {
                    var frame = window.frame
                    frame.size = NSSize(width: size[0], height: size[1])
                    window.setFrame(frame, display: true)
                    NSLog("SyTools window-size requested \(size) -> \(window.frame.size), minSize=\(window.minSize) contentMinSize=\(window.contentMinSize)")
                }
                if arguments.contains("--collapse-sidebar") {
                    // SwiftUI 的分栏控制器不在子控制器链里，从视图层级找分栏视图，再取它的控制器。
                    func splitControllers(in view: NSView) -> [NSSplitViewController] {
                        var found: [NSSplitViewController] = []
                        if let split = view as? NSSplitView, let controller = split.delegate as? NSSplitViewController {
                            found.append(controller)
                        }
                        return found + view.subviews.flatMap { splitControllers(in: $0) }
                    }
                    let controllers = window.contentView.map { splitControllers(in: $0) } ?? []
                    let sidebar = controllers.lazy.flatMap(\.splitViewItems).first { $0.behavior == .sidebar }
                    sidebar?.isCollapsed = true
                    NSLog("SyTools collapse-sidebar: \(controllers.count) split controllers, sidebar found=\(sidebar != nil)")
                }
                // --focus-search：相当于按 ⌘F（侧边栏收起时先展开，再把焦点放进搜索框）。
                if arguments.contains("--focus-search") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        NSLog("SyTools focus-search: columnVisibility before=\(ui.columnVisibility)")
                        ui.searchFocusRequest = UUID()
                    }
                }
                // --begin-search：展开工具栏里的搜索框（相当于点了搜索按钮）。
                if arguments.contains("--begin-search") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        let item = window.toolbar?.items.compactMap { $0 as? NSSearchToolbarItem }.first
                        item?.beginSearchInteraction()
                        NSLog("SyTools begin-search: item found=\(item != nil)")
                    }
                }
            }
            if let n = value("--folder-appearance").flatMap(Int.init), folders.indices.contains(n) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { ui.appearanceEditingFolderID = folders[n].folder.id }
            }
        }
        // --stress <秒>：反复切换检查器、视图、侧边栏、搜索、窗口大小，用来复现工具栏相关的崩溃。
        if let seconds = value("--stress").flatMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { Self.runStress(until: Date().addingTimeInterval(seconds), step: 0) }
        }
        // --motion-check <目录>：按脚本触发各处动效，在动画过程中连拍几帧（检查有没有中间帧、阴影是否跟随）。
        if let directory = value("--motion-check") {
            Task { @MainActor in await Self.runMotionCheck(output: URL(fileURLWithPath: directory, isDirectory: true)) }
        }
        // --sync-step <步骤>：同步实测的一步（见 DebugSyncCheck），结果写到环境变量 SYTOOLS_SYNC_OUT 指的目录。
        if let step = value("--sync-step") {
            Task { @MainActor in await DebugSyncCheck.run(step: step) }
        }
        // --settings-sync-check：用假 Key 实测 iCloud 钥匙串和键值存储（见 DebugSettingsSyncCheck）。
        if arguments.contains("--settings-sync-check") {
            Task { @MainActor in await DebugSettingsSyncCheck.run() }
        }
        // --settings-sync-on：打开「同步设置」（只配合 --simulate-cloud 看界面，不碰 iCloud）。
        if arguments.contains("--settings-sync-on"), arguments.contains("--simulate-cloud") {
            services.settingsSync.setEnabled(true)
        }
        // --drag-check <目录>：模拟把文件夹 / 书签拖到侧边栏各处，记录落点和结果并截图（不移动鼠标）。
        if let directory = value("--drag-check") {
            Task { @MainActor in await DebugDragCheck.run(output: URL(fileURLWithPath: directory, isDirectory: true)) }
        }
        // --screenshot-check <目录>：拿一张画好的图走截图翻译「截完图之后」的流程，检查小窗的几种样子并截图。
        if let directory = value("--screenshot-check") {
            Task { @MainActor in await DebugScreenshotCheck.run(services, output: URL(fileURLWithPath: directory, isDirectory: true)) }
        }
        // --app-search <输入,输入,…>：用本机真实的应用列表跑根搜索，打出排在前面的结果。
        if let queries = value("--app-search") {
            Task { @MainActor in await DebugAppSearch.run(services, queries: queries.split(separator: ",").map(String.init)) }
        }
        // --show-exif <文件|文件|…>：打开照片信息查看器（截图检查用）。可加 --exif-query <文字>、--exif-raw、
        // --exif-size 宽x高、--exif-expand-all（展开全部分组）、--exif-manifest <序号>（内容凭证卡片看第几份清单）。
        if let paths = value("--show-exif") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                let model = services.exif.model
                model.showsRaw = arguments.contains("--exif-raw")
                services.exif.show(paths.split(separator: "|").map { URL(fileURLWithPath: String($0)) })
                if let query = value("--exif-query") { model.query = query }
                if let size = value("--exif-size")?.split(separator: "x").compactMap({ Double($0) }), size.count == 2,
                   let window = services.exif.windowIfLoaded {
                    window.setContentSize(NSSize(width: size[0], height: size[1]))
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    if arguments.contains("--exif-expand-all"), let sections = model.selected?.presentation?.sections {
                        func expand(_ section: ExifSection) {
                            model.expanded[section.id] = true
                            section.subsections.forEach(expand)
                        }
                        sections.forEach(expand)
                        if let id = model.selected?.id {
                            model.expandedC2PA = ["\(id)/assertions", "\(id)/certificates", "\(id)/history"]
                        }
                    }
                    if let index = value("--exif-manifest").flatMap(Int.init), let document = model.selected,
                       let report = document.metadata?.c2pa, report.manifests.indices.contains(index) {
                        model.shownManifest[document.id] = report.manifests[index].label
                    }
                }
            }
        }
        // --show-convert <文件|文件|…>：打开格式转换（截图检查用）。--convert-start 马上开始，--convert-format <分类=格式编号,…> 先选好格式。
        if let paths = value("--show-convert") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                let model = services.convert.model
                // --convert-doc-options toc,indent|none：Markdown 转 PDF 的两个选项。
                if let spec = value("--convert-doc-options") {
                    let flags = Set(spec.split(separator: ",").map(String.init))
                    model.options.document.pdfTableOfContents = flags.contains("toc")
                    model.options.document.pdfIndent = flags.contains("indent")
                }
                // 预览哪一边：窗口建出来时就定了，要在打开前设好。
                if let side = value("--convert-side").flatMap(ConvertPreviewSide.init(rawValue:)) {
                    DebugConvertPreview.side = side
                }
                DebugConvertPreview.expandOptions = arguments.contains("--convert-expand-options")
                services.convert.show(paths.split(separator: "|").map { URL(fileURLWithPath: String($0)) })
                // --convert-paste <文件|文件>：当成粘贴的截图加进来；转好的放临时文件夹，不碰「下载」。
                if let pasted = value("--convert-paste") {
                    model.downloads = FileManager.default.temporaryDirectory
                    model.add(pasted.split(separator: "|").compactMap { path in
                        let url = URL(fileURLWithPath: String(path))
                        return (try? Data(contentsOf: url)).map { ClipboardContent.Image(data: $0, fileExtension: url.pathExtension) }
                    })
                }
                // 加完文件再选：图片选过的 PDF 不会带到新加的一批。
                if let spec = value("--convert-format") {
                    for pair in spec.split(separator: ",") {
                        let parts = pair.split(separator: "=").map(String.init)
                        if parts.count == 2, let category = ConvertCategory(rawValue: parts[0]), let format = OutputFormat.named(parts[1]) {
                            model.formats[category] = format
                        }
                    }
                }
                if let size = value("--convert-size")?.split(separator: "x").compactMap({ Double($0) }), size.count == 2,
                   let window = services.convert.windowIfLoaded {
                    window.setContentSize(NSSize(width: size[0], height: size[1]))
                }
                if let index = value("--convert-select").flatMap(Int.init), model.items.indices.contains(index) {
                    model.selectedID = model.items[index].id
                }
                if arguments.contains("--convert-start") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { model.start() }
                }
                if arguments.contains("--convert-quicklook-check") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { DebugConvertPreview.checkQuickLook(services.convert) }
                }
            }
        }
        // --show-markdown <文件>：把文件内容当成粘贴的文字，在 Markdown 编辑窗口打开（截图检查用）。空字符串只打开窗口。
        if let path = value("--show-markdown") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                DebugPDFMaker.showMarkdown(path, services: services, caret: value("--markdown-caret"), size: value("--maker-size"))
            }
        }
        // --show-images <文件|文件|…>：在图片转 PDF 窗口打开。空字符串只打开窗口。--image-crop 打开第一张的裁剪。
        if let paths = value("--show-images") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                DebugPDFMaker.showImages(paths, services: services, spec: value("--image-settings"), crops: arguments.contains("--image-crop"), size: value("--maker-size"))
            }
        }
        // --maker-check：在两个 PDF 窗口里模拟按键、粘贴、改动，结果打到日志。
        if arguments.contains("--maker-check") {
            Task { @MainActor in await DebugPDFMaker.check(services) }
        }
        // --c2pa-check <文件|文件|…>：读内容凭证，打出清单和校验结果。
        if let paths = value("--c2pa-check") {
            Task { @MainActor in await DebugC2PACheck.run(paths: paths.split(separator: "|").map(String.init)) }
        }
        // --translate-typing-check <目录>：在翻译窗口里模拟输入法打字，截图并统计翻译请求次数。
        if let directory = value("--translate-typing-check") {
            Task { @MainActor in await DebugTranslateTyping.run(services.translate, snapshots: URL(fileURLWithPath: directory, isDirectory: true)) }
        }
        // --esc-check：在书签、翻译窗口里模拟按 Esc，逐层检查，结果打到日志。
        if arguments.contains("--esc-check") {
            Task { @MainActor in await DebugEscapeCheck.run(services) }
        }
        // --menu-check <文件>：把焦点放到书签列表，记录菜单状态，按一次回车，再把焦点移走后记录一次。
        if let file = value("--menu-check") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { Self.runMenuCheck(output: URL(fileURLWithPath: file)) }
        }
        if let index = arguments.firstIndex(of: "--snapshot"), arguments.indices.contains(index + 1) {
            let directory = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
            // --snapshot-after <秒>：默认 3 秒后截图。
            let delay = value("--snapshot-after").flatMap(Double.init) ?? 3
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { Self.snapshotWindows(to: directory) }
        }
        if let index = arguments.firstIndex(of: "--print-search"), arguments.indices.contains(index + 1) {
            for query in arguments[index + 1].split(separator: ",").map(String.init) {
                let results = services.bookmarks.search(query).prefix(4)
                let summary = results.map { "\($0.bookmark.displayTitle.prefix(24))(\(Int($0.score)))" }.joined(separator: " | ")
                NSLog("SEARCH [\(query)] \(services.bookmarks.search(query).count) hits: \(summary)")
            }
        }
        if let index = arguments.firstIndex(of: "--ax-dump"), arguments.indices.contains(index + 1) {
            let file = URL(fileURLWithPath: arguments[index + 1])
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { Self.dumpAccessibility(to: file) }
        }
    }

    private static let stressUndo = UndoManager()

    private static func runStress(until deadline: Date, step: Int) {
        guard Date() < deadline else {
            NSLog("SyTools stress: finished \(step) steps without crashing")
            return
        }
        let services = AppServices.shared
        let ui = services.ui
        let store = services.bookmarks
        let action = step % 11
        switch action {
        case 0: ui.showInspector.toggle()
        case 1: ui.viewMode = ui.viewMode == .list ? .table : .list
        case 2: ui.sidebarSelection = [.all, .starred, .recent, .unfiled].randomElement()!
        case 3: ui.searchText = ui.searchText.isEmpty ? "git" : ""
        case 4:
            if let window = NSApp.windows.first(where: { $0.title.contains("书") || $0.toolbar != nil }) {
                var frame = window.frame
                frame.size.width = [800, 1000, 1300].randomElement()!
                window.setFrame(frame, display: true)
            }
        case 5: ui.selection = Set(services.bookmarks.bookmarks.prefix(Int.random(in: 0...3)).map(\.id))
        case 6: ui.currentPreferences.grouping = BookmarkGrouping.allCases.randomElement()!
        // 以下是带行动画的修改（只在测试数据目录里跑）：加减星标、删除后撤销、移动后撤销。
        case 7:
            let ids = Set(BookmarkListing(store: store, ui: ui).bookmarks.shuffled().prefix(Int.random(in: 1...3)).map(\.id))
            store.setStarred(ids, Bool.random(), undoManager: stressUndo)
        case 8:
            let ids = Set(BookmarkListing(store: store, ui: ui).bookmarks.shuffled().prefix(Int.random(in: 1...4)).map(\.id))
            store.deleteBookmarks(ids, undoManager: stressUndo)
        case 9:
            let ids = Set(store.bookmarks.shuffled().prefix(Int.random(in: 1...5)).map(\.id))
            store.moveBookmarks(ids, to: store.folders.randomElement()?.id, undoManager: stressUndo)
        default:
            // 撤销或重做上一步（行重新出现 / 再次消失）。
            if stressUndo.canUndo, Bool.random() { stressUndo.undo() } else if stressUndo.canRedo { stressUndo.redo() } else { stressUndo.undo() }
        }
        NSLog("SyTools stress step \(step) action \(action) inspector=\(ui.showInspector) mode=\(ui.viewMode.rawValue)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { runStress(until: deadline, step: step + 1) }
    }

    private static func runMenuCheck(output: URL) {
        NSApp.activate(ignoringOtherApps: true)
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.title.contains("书签") }) else {
            NSLog("SyTools menu check: no window \(NSApp.windows.map(\.title))")
            return
        }
        var lines: [String] = ["app active=\(NSApp.isActive) key=\(NSApp.keyWindow?.title ?? "nil")"]
        func tables(in view: NSView) -> [NSTableView] {
            var result: [NSTableView] = []
            if let table = view as? NSTableView { result.append(table) }
            for subview in view.subviews { result += tables(in: subview) }
            return result
        }
        func dumpMenus(_ label: String) {
            lines.append("== \(label) firstResponder=\(window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil")")
            for item in NSApp.mainMenu?.items ?? [] where ["编辑", "显示", "书签", "工具", "文件"].contains(item.title) {
                // 和打开菜单、匹配快捷键时一样，先让菜单的代理（SwiftUI）刷新菜单项。
                if let submenu = item.submenu { submenu.delegate?.menuNeedsUpdate?(submenu) }
                item.submenu?.update()
                for sub in item.submenu?.items ?? [] where !sub.isSeparatorItem {
                    let key = sub.keyEquivalent.isEmpty ? "" : " [\(sub.keyEquivalentModifierMask.rawValue)+\(sub.keyEquivalent.debugDescription)]"
                    lines.append("\(item.title) › \(sub.title)\(key) \(sub.isEnabled ? "enabled" : "DISABLED")\(sub.state == .on ? " ✓" : "")")
                    if let nested = sub.submenu {
                        nested.delegate?.menuNeedsUpdate?(nested)
                        let states = nested.items.filter { !$0.isSeparatorItem }.prefix(3).map { "\($0.title):\($0.isEnabled ? "on" : "off")" }
                        lines.append("    ↳ \(states.joined(separator: ", "))")
                    }
                }
            }
        }
        guard let list = tables(in: window.contentView?.superview ?? NSView()).max(by: { $0.numberOfRows < $1.numberOfRows }) else {
            NSLog("SyTools menu check: no table")
            return
        }
        window.makeKeyAndOrderFront(nil)
        // 从命令行启动时系统不让本程序成为前台应用，窗口成不了「当前窗口」：这里模拟窗口代理的通知。
        if !NSApp.isActive { AppServices.shared.ui.windowIsKey = true }
        window.makeFirstResponder(list)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            lines.append("listHasFocus=\(AppServices.shared.ui.listHasFocus)")
            dumpMenus("列表有焦点")
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) {
                window.sendEvent(event)
                lines.append("== 已发送回车（看日志里的 DRY OPEN）")
            }
            window.makeFirstResponder(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                lines.append("listHasFocus=\(AppServices.shared.ui.listHasFocus)")
                dumpMenus("列表没有焦点")
                try? lines.joined(separator: "\n").write(to: output, atomically: true, encoding: .utf8)
                NSLog("SyTools menu check -> \(output.path)")
            }
        }
    }

    /// 把自己窗口的辅助功能树写成文本，用来检查界面结构（无需任何系统权限）。
    private static func dumpAccessibility(to file: URL) {
        var lines: [String] = []
        func describe(_ element: Any, depth: Int) {
            guard depth < 40, let object = element as? NSAccessibilityProtocol else { return }
            let role = (object.accessibilityRole()?.rawValue ?? "?").replacingOccurrences(of: "AX", with: "")
            var parts = [role]
            if let label = object.accessibilityLabel(), !label.isEmpty { parts.append("label=\(label)") }
            if let title = object.accessibilityTitle(), !title.isEmpty { parts.append("title=\(title)") }
            if let value = object.accessibilityValue() { parts.append("value=\(String(describing: value).prefix(60))") }
            if object.isAccessibilitySelected() { parts.append("[selected]") }
            if object.isAccessibilityExpanded() { parts.append("[expanded]") }
            let frame = object.accessibilityFrame()
            parts.append("@\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height))")
            lines.append(String(repeating: "  ", count: depth) + parts.joined(separator: " "))
            var children = object.accessibilityChildren() ?? []
            if children.count <= 1, let rows = object.accessibilityRows(), !rows.isEmpty {
                children = Array(rows.prefix(30))
            }
            for child in children {
                describe(child, depth: depth + 1)
            }
        }
        func describeViews(_ view: NSView, depth: Int) {
            guard depth < 30 else { return }
            var line = String(repeating: "  ", count: depth) + "\(type(of: view)) \(view.frame.integral)"
            if view.isHidden { line += " [hidden]" }
            if let table = view as? NSTableView { line += " rows=\(table.numberOfRows)" }
            lines.append(line)
            for subview in view.subviews { describeViews(subview, depth: depth + 1) }
        }
        for window in NSApp.windows where window.isVisible {
            lines.append("=== WINDOW \(window.title) \(type(of: window)) frame=\(window.frame)")
            describe(window, depth: 0)
            lines.append("--- VIEWS")
            if let root = window.contentView?.superview { describeViews(root, depth: 0) }
        }
        try? lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        NSLog("SyTools ax dump: \(lines.count) lines -> \(file.path)")
    }

    /// 动效检查：每一步触发一次带动画的修改，随后按时间点连拍窗口，保存成「序号-步骤-t毫秒.png」。
    /// 中间帧和最后一帧不同，说明动画在跑；减弱动态效果（--reduce-motion）时第一帧就应该是最终状态。
    @MainActor
    private static func runMotionCheck(output: URL) async {
        let services = AppServices.shared
        let store = services.bookmarks
        let ui = services.ui
        let undo = UndoManager()
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        var index = 0
        var log: [String] = ["reduceMotion=\(Motion.reduceMotion) timeScale=\(Motion.timeScale)"]

        func sleep(_ seconds: Double) async { try? await Task.sleep(for: .seconds(Motion.seconds(seconds))) }
        var mainWindow: NSWindow? { NSApp.windows.first { $0.isVisible && $0.toolbar != nil } }
        var launcherWindow: NSWindow? { NSApp.windows.first { $0 is LauncherPanel && $0.isVisible } }
        var popoverWindow: NSWindow? { NSApp.windows.first { $0.isVisible && $0.className.contains("Popover") } }

        /// 窗口里所有表格（列表、侧边栏）当前有多少行视图正在播放 Core Animation 动画。
        func tableAnimations(in window: NSWindow?) -> String {
            var tables: [NSTableView] = []
            func collect(_ view: NSView) {
                if let table = view as? NSTableView { tables.append(table) }
                view.subviews.forEach(collect)
            }
            if let root = window?.contentView { collect(root) }
            return tables.map { table in
                var animating = 0
                for row in 0..<table.numberOfRows {
                    guard let rowView = table.rowView(atRow: row, makeIfNecessary: false) else { continue }
                    let layers = [rowView.layer] + (rowView.subviews.map(\.layer))
                    if layers.contains(where: { !($0?.animationKeys() ?? []).isEmpty }) { animating += 1 }
                }
                return "rows=\(table.numberOfRows) animating=\(animating)"
            }.joined(separator: "; ")
        }

        /// 正常速度下快速连拍窗口的一部分（只截小块区域，几毫秒一张），同时记录表格行动画。
        func quickBurst(_ name: String, window: NSWindow?, region: CGRect, offsets: [Double], _ action: () -> Void) async {
            index += 1
            guard let window, let screen = NSScreen.screens.first else { return }
            typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
            guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage"),
                  let windowID = UInt32(exactly: window.windowNumber) else { return }
            let capture = unsafeBitCast(symbol, to: Capture.self)
            // 窗口坐标（左上角为原点）换成全局屏幕坐标（主屏左上角为原点）。
            let frame = window.frame
            let rect = CGRect(x: frame.minX + region.minX, y: screen.frame.maxY - frame.maxY + region.minY,
                              width: region.width, height: region.height)
            let start = CACurrentMediaTime()
            action()
            for offset in offsets {
                let wait = start + offset - CACurrentMediaTime()
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                let elapsed = Int((CACurrentMediaTime() - start) * 1000)
                let animations = tableAnimations(in: window)
                // kCGWindowImageBoundsIgnoreFraming = 1，NominalResolution = 16（像素少，截得快）。
                if let image = capture(rect, 8, windowID, 1 | 16)?.takeRetainedValue() {
                    let url = output.appendingPathComponent(String(format: "%02d-%@-w0-t%03d.png", index, name, elapsed))
                    try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: url)
                }
                log.append("\(index) \(name) t=\(elapsed)ms \(animations)")
            }
        }

        /// 立即执行 action，然后在各个时间点截取 windows() 给出的窗口。
        func burst(_ name: String, offsets: [Double], shadow: Bool = false, windows: () -> [NSWindow?], _ action: () -> Void) async {
            index += 1
            let start = CACurrentMediaTime()
            action()
            for offset in offsets.map(Motion.seconds) {
                let wait = start + offset - CACurrentMediaTime()
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                let elapsed = Int((CACurrentMediaTime() - start) * 1000)
                for (n, window) in windows().enumerated() {
                    guard let window, let image = compositedImage(of: window, includingShadow: shadow) else { continue }
                    let url = output.appendingPathComponent(String(format: "%02d-%@-w%d-t%03d.png", index, name, n, elapsed))
                    try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: url)
                }
            }
            log.append("\(index) \(name) done")
        }

        await sleep(2.5)
        let frames = [0.0, 0.05, 0.1, 0.16, 0.6]
        ui.sidebarSelection = .all
        ui.showInspector = true
        let listing = BookmarkListing(store: store, ui: ui).bookmarks
        guard listing.count > 3 else { log.append("not enough bookmarks"); return }
        ui.selection = [listing[0].id]
        await sleep(1.0)

        await burst("star", offsets: frames, windows: { [mainWindow] }) {
            store.setStarred([listing[0].id], !listing[0].starred, undoManager: undo)
        }
        await sleep(0.8)
        // 切换列表（侧边栏项）和显示方式：内容区淡出淡入。
        let firstFolder = store.flattenedFolders().first.map { SidebarItem.folder($0.folder.id) } ?? .starred
        await burst("switch-sidebar", offsets: frames, windows: { [mainWindow] }) { ui.sidebarSelection = firstFolder }
        await sleep(0.8)
        await burst("switch-view", offsets: frames, windows: { [mainWindow] }) {
            ui.viewMode = ui.viewMode == .list ? .table : .list
        }
        await sleep(0.8)
        ui.viewMode = .list
        ui.sidebarSelection = .all
        ui.selection = [listing[0].id]
        await sleep(0.8)
        // 正常速度的行动画（AppKit 表格自己的动画不受 --slow-motion 影响）：只截列表区域。
        let listRegion = CGRect(x: 230, y: 52, width: 270, height: 330)
        let quickFrames = [0.0, 0.03, 0.06, 0.09, 0.12, 0.16, 0.22, 0.4]
        await quickBurst("quick-delete", window: mainWindow, region: listRegion, offsets: quickFrames) {
            store.deleteBookmarks([listing[2].id], undoManager: undo)
        }
        await sleep(0.8)
        undo.removeAllActions()
        await quickBurst("quick-unstar", window: mainWindow, region: listRegion, offsets: quickFrames) {
            store.setStarred([listing[0].id], listing[0].starred, undoManager: nil)
        }
        await sleep(0.8)
        await quickBurst("quick-restar", window: mainWindow, region: listRegion, offsets: quickFrames) {
            store.setStarred([listing[0].id], !listing[0].starred, undoManager: nil)
        }
        await sleep(0.8)
        await burst("delete", offsets: frames, windows: { [mainWindow] }) {
            store.deleteBookmarks([listing[1].id], undoManager: undo)
        }
        await sleep(0.8)
        await burst("undo-delete", offsets: frames, windows: { [mainWindow] }) { undo.undo() }
        await sleep(0.8)
        await burst("copy", offsets: [0.0, 0.05, 0.1, 0.2, 1.0, 2.2], windows: { [mainWindow] }) {
            NotificationCenter.default.post(name: .debugPressCopyLinks, object: nil)
        }
        await sleep(0.5)

        if let folder = store.flattenedFolders().first?.folder {
            ui.appearanceEditingFolderID = folder.id
            await sleep(1.0)
            let nextColor = FolderColor.allCases.first { $0.rawValue != folder.color }?.rawValue
            let nextSymbol = FolderSymbols.all.first { $0 != folder.displaySymbol && $0 != FolderSymbols.defaultSymbol }
            await burst("folder-appearance", offsets: frames, windows: { [mainWindow, popoverWindow] }) {
                store.setFolderAppearance(id: folder.id, symbol: nextSymbol, color: nextColor, undoManager: undo)
            }
            await sleep(0.5)
            ui.appearanceEditingFolderID = nil
            undo.undo()
            await sleep(0.8)
        }

        let launcher = services.launcher
        let launcherFrames = [0.0, 0.04, 0.08, 0.14, 0.5]
        await burst("launcher-show", offsets: launcherFrames, shadow: true, windows: { [launcherWindow] }) { launcher.show() }
        await sleep(0.5)
        await burst("launcher-collapse", offsets: launcherFrames, shadow: true, windows: { [launcherWindow] }) {
            launcher.model.query = "zzqqxxjj"
        }
        // 没有结果时玻璃板只有搜索栏高，窗口下方是透明的：那里的点击应该落到后面的窗口上。
        if let panel = launcherWindow {
            let frame = panel.frame
            func hitsPanel(_ y: CGFloat) -> Bool {
                NSWindow.windowNumber(at: NSPoint(x: frame.midX, y: y), belowWindowWithWindowNumber: 0) == panel.windowNumber
            }
            log.append("click-through: search bar hits panel=\(hitsPanel(frame.maxY - 25)), transparent area hits panel=\(hitsPanel(frame.maxY - 250))")
        }
        await sleep(0.5)
        await burst("launcher-expand", offsets: launcherFrames, shadow: true, windows: { [launcherWindow] }) {
            launcher.model.query = "a"
        }
        await sleep(0.5)
        await burst("launcher-hide", offsets: [0.0, 0.04, 0.08, 0.3], shadow: true, windows: { [launcherWindow] }) {
            launcher.hide()
        }
        log.append("launcher visible after hide: \(launcherWindow != nil)")
        try? log.joined(separator: "\n").write(to: output.appendingPathComponent("log.txt"), atomically: true, encoding: .utf8)
        NSLog("SyTools motion check -> \(output.path)")
    }

    /// 用窗口服务器合成后的画面截取自己的窗口（包括 Liquid Glass、侧边栏和检查器）。
    /// 截自己的窗口不需要屏幕录制权限。这个函数在新 SDK 里不再公开，按名字动态取用；取不到时返回 nil。
    static func compositedImage(of window: NSWindow, includingShadow: Bool = false) -> CGImage? {
        typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        // 菜单栏图标的窗口编号不是普通的窗口 ID（例如 2^32），跳过。
        guard window.windowNumber > 0, let windowID = UInt32(exactly: window.windowNumber),
              let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")
        else { return nil }
        let capture = unsafeBitCast(symbol, to: Capture.self)
        // 只截这个窗口（kCGWindowListOptionIncludingWindow = 8；kCGWindowImageBoundsIgnoreFraming = 1 | BestResolution = 8）。
        // 注意：侧边栏里跟随强调色的图标是和窗口背后画面混合显示的（vibrancy），窗口不在前台时这里截不出来。
        return capture(.null, 8, windowID, includingShadow ? 8 : 1 | 8)?.takeRetainedValue()
    }

    /// 把应用自己的窗口画成 PNG。优先用窗口服务器合成的画面，取不到时退回图层渲染（画不出玻璃效果）。
    static func snapshotWindows(to directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (index, window) in NSApp.windows.enumerated() where window.isVisible && !(window.className.contains("StatusBar")) {
            let name = (window.title.isEmpty ? String(describing: type(of: window)) : window.title)
                .replacingOccurrences(of: "/", with: "-")
            if let image = compositedImage(of: window), image.width > 1 {
                let url = directory.appendingPathComponent("\(index)-\(name).png")
                let rep = NSBitmapImageRep(cgImage: image)
                try? rep.representation(using: .png, properties: [:])?.write(to: url)
                NSLog("SyTools snapshot (composited): \(url.path) \(image.width)x\(image.height) frame=\(window.frame.size) contentMinSize=\(window.contentMinSize)")
                continue
            }
            guard let view = window.contentView?.superview ?? window.contentView else { continue }
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            if let layer = view.layer, let context = NSGraphicsContext(bitmapImageRep: rep) {
                // 直接渲染图层树，能画出 cacheDisplay 漏掉的侧边栏和检查器内容。
                let cg = context.cgContext
                cg.setFillColor(NSColor.windowBackgroundColor.cgColor)
                cg.fill(CGRect(origin: .zero, size: CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)))
                cg.scaleBy(x: CGFloat(rep.pixelsWide) / view.bounds.width, y: CGFloat(rep.pixelsHigh) / view.bounds.height)
                layer.render(in: cg)
            } else {
                view.cacheDisplay(in: view.bounds, to: rep)
            }
            let url = directory.appendingPathComponent("\(index)-\(name).png")
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
            NSLog("SyTools snapshot: \(url.path) \(Int(view.bounds.width))x\(Int(view.bounds.height)) windowNumber=\(window.windowNumber)")
        }
    }
    #endif

    /// 点 Dock 图标（或在访达里再次打开）：把正在用的窗口放到前面；没有窗口时打开上次用的工具窗口。
    /// 以前这里总是打开书签窗口，所以开着翻译窗口时点 Dock 会多出一个书签窗口。
    /// 访达「打开方式 › SyTools」、把文件拖到 Dock 图标上：图片在照片信息里打开，视频、音频、文档在格式转换里打开。
    func application(_ application: NSApplication, open urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        let images = files.filter { InputClassifier.category(of: $0) == .image }
        let others = files.filter { InputClassifier.category(of: $0) != .image }
        if !images.isEmpty { AppServices.shared.exif.show(images) }
        if !others.isEmpty { AppServices.shared.convert.show(others) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        AppServices.shared.windows.reopenFromDock()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard !AppPaths.isRunningTests else { return }
        AppServices.shared.bookmarks.saveNow()
        AppServices.shared.markdownEditor.saveBeforeTermination()
        AppServices.shared.sync.prepareForTermination()
        AppServices.shared.settingsSync.prepareForTermination()
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        // CKSyncEngine 会自己处理推送；这里再保险地拉取一次。
        AppServices.shared.sync.fetchIfStale(minimumInterval: 5)
    }
}
