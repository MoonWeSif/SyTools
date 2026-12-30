import SwiftUI

@main
struct SyToolsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @AppStorage(SettingsKey.showMenuBarIcon) private var showMenuBarIcon = true

    private var services: AppServices { AppServices.shared }

    var body: some Scene {
        MenuBarExtra(isInserted: $showMenuBarIcon) {
            MenuBarMenu()
                .environment(services.hotKeys)
                .environment(services.sync)
        } label: {
            Image(systemName: "square.stack.3d.up.fill")
        }
        .menuBarExtraStyle(.menu)

        Settings {
            SettingsView()
                .environment(services.bookmarks)
                .environment(services.sync)
                .environment(services.hotKeys)
        }
        .commands { AppCommands() }
    }
}

/// 菜单栏图标里的菜单。
struct MenuBarMenu: View {
    @Environment(HotKeyManager.self) private var hotKeys
    @Environment(CloudSyncController.self) private var sync

    var body: some View {
        Button("打开启动器\t\(hotKeys.launcherCombo?.displayString ?? "")") {
            AppServices.shared.launcher.show()
        }
        Button("书签管理") {
            AppServices.shared.windows.showBookmarks()
        }
        Button("收藏当前网页…") {
            AppServices.shared.windows.quickAddFromFrontmostBrowser()
        }
        Divider()
        Button("翻译窗口…\t\(hotKeys.combo(for: "translate.input")?.displayString ?? "")") {
            AppServices.shared.translate.openWindow()
        }
        Button("截图翻译\t\(hotKeys.combo(for: "translate.screenshot")?.displayString ?? "")") {
            AppServices.shared.translate.translateScreenshot()
        }
        Divider()
        Button("照片信息…\t\(hotKeys.combo(for: "exif.finderSelection")?.displayString ?? "")") {
            AppServices.shared.exif.show()
        }
        Button("格式转换…\t\(hotKeys.combo(for: "convert.finderSelection")?.displayString ?? "")") {
            AppServices.shared.convert.show()
        }
        Button("Markdown 转 PDF…\t\(hotKeys.combo(for: "markdown.clipboard")?.displayString ?? "")") {
            AppServices.shared.markdownEditor.show()
        }
        Button("图片转 PDF…\t\(hotKeys.combo(for: "imagePDF.clipboard")?.displayString ?? "")") {
            AppServices.shared.imagePDF.show()
        }
        if sync.isAvailable && sync.isEnabled {
            Divider()
            Text(sync.summaryText)
            Button("立即同步") {
                Task { await sync.syncNow() }
            }
            .disabled(sync.status == .syncing)
        }
        Divider()
        Button("设置…") {
            AppServices.shared.windows.showSettings()
        }
        .keyboardShortcut(",")
        Divider()
        Button("退出 SyTools") {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}

/// 应用主菜单里的命令。工具栏和右键菜单里的每个命令在这里都能找到（HIG Toolbars）。
/// 针对所选书签的命令只在书签列表有焦点时可用（例如在检查器里输入时 ⌘⌫ 仍是删除文字）；
/// 「显示」菜单里的命令在书签窗口是当前窗口时可用。
/// 书签窗口由 AppKit 承载，焦点状态由窗口代理和列表自己记录在 `BookmarksUIState` 里，不依赖 FocusedValue。
struct AppCommands: Commands {
    private var services: AppServices { AppServices.shared }
    private var windowFocused: Bool { ui.windowIsKey }
    private var ui: BookmarksUIState { services.ui }
    private var store: BookmarkStore { services.bookmarks }
    private var undoManager: UndoManager? { services.windows.bookmarksUndoManager }

    private var selected: [Bookmark] {
        store.bookmarks(withIDs: ui.commandTargetIDs)
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("添加书签…") {
                services.windows.presentAddBookmark()
            }
            .keyboardShortcut("n")
            Button("新建文件夹") {
                ui.createFolder(in: store, undoManager: undoManager)
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
        }
        CommandGroup(replacing: .importExport) {
            Button("导入书签…") {
                DataTransfer.importInteractively(into: store)
            }
            Button("从 D 书签云端导入…") {
                services.windows.showLegacyImport()
            }
            Menu("导出书签") {
                Button("HTML（可导入浏览器）…") {
                    DataTransfer.exportInteractively(store, format: .html)
                }
                Button("JSON（D 书签兼容）…") {
                    DataTransfer.exportInteractively(store, format: .json)
                }
            }
        }

        CommandGroup(after: .textEditing) {
            Button("搜索书签") {
                ui.searchFocusRequest = UUID()
            }
            .keyboardShortcut("f")
            .disabled(!windowFocused)
        }

        CommandGroup(after: .pasteboard) {
            Button("拷贝为 Markdown 链接") {
                BookmarkActions.copy(selected, as: .markdown)
            }
            .keyboardShortcut("c", modifiers: [.command, .option])
            .disabled(selected.isEmpty)
        }

        CommandGroup(before: .toolbar) {
            ForEach(BookmarkViewMode.allCases, id: \.self) { mode in
                Toggle(mode.title, isOn: Binding(
                    get: { windowFocused && ui.viewMode == mode },
                    set: { if $0 { ui.viewMode = mode } }
                ))
                .keyboardShortcut(KeyEquivalent(mode.shortcutKey))
                .disabled(!windowFocused)
            }
            Menu("排序与分组") {
                SortAndGroupItems()
                    .environment(ui)
                    .disabled(!windowFocused)
            }
            Divider()
        }
        CommandGroup(after: .sidebar) {
            Button(ui.showInspector ? "隐藏检查器" : "显示检查器") {
                ui.showInspector.toggle()
            }
            .keyboardShortcut("i", modifiers: [.command, .option])
            .disabled(!windowFocused)
        }

        CommandMenu("书签") {
            Button(selected.count > 1 ? "打开 \(selected.count) 个书签" : "打开") {
                BookmarkActions.open(selected, store: store)
            }
            .keyboardShortcut("o")
            .disabled(selected.isEmpty)
            // 子菜单本身不能变灰，所以把里面的每一项设为不可用。
            Menu("用…打开") {
                ForEach(BookmarkActions.installedBrowsers()) { browser in
                    Button(browser.name) {
                        BookmarkActions.open(selected, store: store, with: browser)
                    }
                    .disabled(selected.isEmpty)
                }
            }
            Menu("拷贝为") {
                ForEach(BookmarkActions.CopyFormat.allCases, id: \.self) { format in
                    Button(format.title) { BookmarkActions.copy(selected, as: format) }
                        .disabled(selected.isEmpty)
                }
            }
            ShareLink(items: selected.compactMap { URL(string: $0.url) }) {
                Text("分享")
            }
            .disabled(selected.isEmpty)

            Divider()

            let allStarred = !selected.isEmpty && selected.allSatisfy(\.starred)
            Button(allStarred ? "取消星标" : "加星标") {
                store.setStarred(Set(selected.map(\.id)), !allStarred, undoManager: undoManager)
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])
            .disabled(selected.isEmpty)
            Menu("移动到") {
                FolderMenuItems { folderID in
                    store.moveBookmarks(Set(selected.map(\.id)), to: folderID, undoManager: undoManager)
                }
                .environment(store)
                .disabled(selected.isEmpty)
            }
            Button("显示简介并编辑") {
                ui.editInInspector()
            }
            .keyboardShortcut("i")
            .disabled(selected.count != 1)
            Button("刷新网站图标") {
                FaviconService.shared.refresh(hosts: selected.map(\.host))
            }
            .disabled(selected.isEmpty)

            Divider()

            Button(selected.count > 1 ? "删除 \(selected.count) 个书签" : "删除书签") {
                store.deleteBookmarks(Set(selected.map(\.id)), undoManager: undoManager)
            }
            .keyboardShortcut(.delete)
            .disabled(selected.isEmpty)
        }

        CommandMenu("工具") {
            Button("打开启动器") {
                services.launcher.show()
            }
            Button("书签管理") {
                services.windows.showBookmarks()
            }
            .keyboardShortcut("1", modifiers: [.command, .option])
            Divider()
            Button("立即同步") {
                Task { await services.sync.syncNow() }
            }
            .keyboardShortcut("s", modifiers: [.command, .option])
        }

        SidebarCommands()
        ToolbarCommands()
    }
}
