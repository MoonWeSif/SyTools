import SwiftUI

/// 书签管理窗口：系统侧边栏 + 内容区（列表 / 表格）+ 系统检查器。
/// 侧边栏、工具栏、检查器的 Liquid Glass 都由系统提供，内容层不加玻璃。
struct BookmarksRootView: View {
    @Environment(BookmarkStore.self) private var store
    @Environment(BookmarksUIState.self) private var ui
    @Environment(\.undoManager) private var undoManager
    @FocusState private var searchFocused: Bool

    var body: some View {
        @Bindable var ui = ui
        NavigationSplitView(columnVisibility: $ui.columnVisibility) {
            BookmarkSidebar()
                .navigationSplitViewColumnWidth(min: 190, ideal: 230, max: 360)
        } detail: {
            BookmarkListView()
                // 内容区最小 380 pt：列表模式自身的最小宽度就是 380（表格和空状态更窄），取最大值，
                // 切换列表或显示方式时窗口最小宽度不变，不会把窗口撑宽。窗口最小尺寸由 SwiftUI 按当前显示的
                // 各栏最小宽度自动算出：侧边栏、检查器收起后，窗口可以相应变窄，但内容区不会再被挤扁。
                .frame(minWidth: 380)
                .inspector(isPresented: $ui.showInspector) {
                    BookmarkInspector()
                        .inspectorColumnWidth(min: 260, ideal: 300, max: 440)
                }
        }
        // 工具栏挂在最外层，不挂在带检查器的内容视图上：挂在里面时，隐藏检查器后 SwiftUI 会把同一个工具栏项
        // 再插入一次，NSToolbar 抛出异常导致崩溃（2026-12-08 复现）。
        .toolbar(id: "SyTools.Bookmarks.Toolbar") { BookmarkToolbar() }
        // 搜索框放在侧边栏顶部（音乐、提醒事项的做法）：工具栏右侧留给检查器，两者不再抢同一块位置。
        .searchable(text: $ui.searchText, placement: .sidebar, prompt: "搜索书签")
        .searchFocused($searchFocused)
        // 不用系统的 searchScopes：搜索框在侧边栏时它会显示两份范围栏。范围选择放在内容区上方（SearchScopeBar）。
        .onChange(of: ui.sidebarSelection) {
            if ui.sidebarSelection == .all { ui.searchScope = .all }
        }
        .onChange(of: ui.searchFocusRequest) { _, request in
            guard request != nil else { return }
            ui.searchFocusRequest = nil
            // 侧边栏收起着：先展开，等它展开完再把焦点放进搜索框。
            let sidebarHidden = ui.columnVisibility == .detailOnly
            if sidebarHidden { withMotion { ui.columnVisibility = .all } }
            DispatchQueue.main.asyncAfter(deadline: .now() + (sidebarHidden ? Motion.seconds(0.3) : 0)) {
                searchFocused = true
            }
        }
        .navigationTitle(ui.title(in: store))
        .navigationSubtitle(subtitle)
        .sheet(item: $ui.editor) { request in
            BookmarkEditorView(request: request) { _ in ui.editor = nil }
        }
        .confirmationDialog(
            deletionTitle,
            isPresented: Binding(
                get: { ui.folderPendingDeletion != nil },
                set: { if !$0 { ui.folderPendingDeletion = nil } }
            ),
            presenting: ui.folderPendingDeletion
        ) { folder in
            Button("删除文件夹，内容移到上一级") {
                delete(folder, keepContents: true)
            }
            Button("连同其中的书签一起删除", role: .destructive) {
                delete(folder, keepContents: false)
            }
            Button("取消", role: .cancel) {}
        } message: { folder in
            Text(deletionMessage(for: folder))
        }
        .safeAreaInset(edge: .top) {
            if let error = store.loadError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.orange.opacity(0.15))
            }
        }
    }

    private var subtitle: String {
        if ui.isSearching {
            return "\(BookmarkListing(store: store, ui: ui).bookmarks.count) 个结果"
        }
        return "\(store.bookmarks(for: ui.sidebarSelection).count) 个书签"
    }

    private var deletionTitle: String {
        "删除文件夹「\(ui.folderPendingDeletion?.name ?? "")」？"
    }

    private func deletionMessage(for folder: BookmarkFolder) -> String {
        let bookmarkCount = store.bookmarks(for: .folder(folder.id), includingSubfolders: true).count
        let folderCount = store.descendantFolderIDs(of: folder.id).count
        var parts: [String] = []
        if bookmarkCount > 0 { parts.append("\(bookmarkCount) 个书签") }
        if folderCount > 0 { parts.append("\(folderCount) 个子文件夹") }
        let contents = parts.isEmpty ? "这个文件夹是空的。" : "里面有 \(parts.joined(separator: "、"))。"
        return contents + "删除后可以用 ⌘Z 撤销。"
    }

    private func delete(_ folder: BookmarkFolder, keepContents: Bool) {
        if ui.currentFolderID == folder.id {
            ui.sidebarSelection = folder.parentID.map(SidebarItem.folder) ?? .all
        }
        store.deleteFolder(id: folder.id, keepContents: keepContents, undoManager: undoManager)
        ui.folderPendingDeletion = nil
    }
}

/// 可自定义的工具栏，分三组（HIG Toolbars）：① 显示方式、排序与分组 ② 添加、检查器；
/// 同步状态不加玻璃底；搜索框在侧边栏顶部。每一项在菜单栏里都有对应的命令。
private struct BookmarkToolbar: CustomizableToolbarContent {
    @Environment(BookmarkStore.self) private var store
    @Environment(BookmarksUIState.self) private var ui
    @Environment(CloudSyncController.self) private var sync
    @Environment(\.undoManager) private var undoManager

    var body: some CustomizableToolbarContent {
        ToolbarItem(id: "viewMode") {
            ViewModePicker()
        }
        ToolbarItem(id: "sort") {
            SortAndGroupMenu()
        }

        if #available(macOS 26, *) { ToolbarSpacer(.fixed) }

        ToolbarItem(id: "add") {
            Menu {
                Button("添加书签…", systemImage: "bookmark") { addBookmark() }
                Button("新建文件夹", systemImage: "folder.badge.plus") {
                    ui.createFolder(in: store, undoManager: undoManager)
                }
                Divider()
                Button("导入书签…", systemImage: "square.and.arrow.down") {
                    DataTransfer.importInteractively(into: store, undoManager: undoManager)
                }
                Button("从 D 书签云端导入…", systemImage: "icloud.and.arrow.down") {
                    AppServices.shared.windows.showLegacyImport()
                }
            } label: {
                Label("添加", systemImage: "plus")
            } primaryAction: {
                addBookmark()
            }
            .help("添加书签（⌘N）")
        }
        ToolbarItem(id: "inspector") {
            Button {
                ui.showInspector.toggle()
            } label: {
                Label("检查器", systemImage: "sidebar.trailing")
            }
            .help(ui.showInspector ? "隐藏检查器（⌥⌘I）" : "显示检查器（⌥⌘I）")
        }

        // 以下几项默认不显示，可以从「自定义工具栏」里加入。
        ToolbarItem(id: "star", showsByDefault: false) {
            let selected = store.bookmarks(withIDs: ui.selection)
            let allStarred = !selected.isEmpty && selected.allSatisfy(\.starred)
            Button {
                store.setStarred(ui.selection, !allStarred, undoManager: undoManager)
            } label: {
                Label(allStarred ? "取消星标" : "加星标", systemImage: allStarred ? "star.fill" : "star")
            }
            .disabled(selected.isEmpty)
            .help("加星标或取消星标（⇧⌘L）")
        }
        ToolbarItem(id: "move", showsByDefault: false) {
            Menu {
                FolderMenuItems { folderID in
                    store.moveBookmarks(ui.selection, to: folderID, undoManager: undoManager)
                }
            } label: {
                Label("移动到", systemImage: "folder")
            }
            .disabled(ui.selection.isEmpty)
            .help("把所选书签移到文件夹")
        }
        ToolbarItem(id: "openWith", showsByDefault: false) {
            Menu {
                ForEach(BookmarkActions.installedBrowsers()) { browser in
                    Button(browser.name) {
                        BookmarkActions.open(store.bookmarks(withIDs: ui.selection), store: store, with: browser)
                    }
                }
            } label: {
                Label("用…打开", systemImage: "safari")
            }
            .disabled(ui.selection.isEmpty)
            .help("用指定的浏览器打开所选书签")
        }
        ToolbarItem(id: "share", showsByDefault: false) {
            ShareLink(items: store.bookmarks(withIDs: ui.selection).compactMap { URL(string: $0.url) }) {
                Label("分享", systemImage: "square.and.arrow.up")
            }
            .disabled(ui.selection.isEmpty)
            .help("分享所选书签")
        }

        // 状态项：没有玻璃底（WWDC25-310），仅在开启 iCloud 同步时出现。macOS 15 的工具栏本来就没有玻璃底。
        if #available(macOS 26, *) {
            syncItem.sharedBackgroundVisibility(.hidden)
        } else {
            syncItem
        }
    }

    private var syncItem: ToolbarItem<String, some View> {
        ToolbarItem(id: "sync") {
            if sync.isEnabled && sync.isAvailable {
                SyncStatusButton()
            }
        }
    }

    private func addBookmark() {
        let folderID = ui.currentFolderID ?? BookmarkDraft.lastUsedFolderID(in: store)
        ui.editor = EditorRequest(mode: .add(BookmarkDraft(folderID: folderID)))
    }
}

/// 列表 / 表格切换。快捷键 ⌘1 / ⌘3 在「显示」菜单里。
private struct ViewModePicker: View {
    @Environment(BookmarksUIState.self) private var ui

    var body: some View {
        @Bindable var ui = ui
        Picker("显示方式", selection: $ui.viewMode) {
            ForEach(BookmarkViewMode.allCases, id: \.self) { mode in
                Label(mode.title, systemImage: mode.symbol)
                    .help("以\(mode.title)显示（⌘\(String(mode.shortcutKey))）")
                    .tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelStyle(.iconOnly)
        .help("显示方式")
    }
}

/// 排序与分组。表头排序和这里是同一个状态；菜单栏「显示」里有同样的命令。
struct SortAndGroupMenu: View {
    @Environment(BookmarksUIState.self) private var ui

    var body: some View {
        Menu {
            SortAndGroupItems()
        } label: {
            Label("排序与分组", systemImage: "arrow.up.arrow.down")
        }
        .menuIndicator(.hidden)
        .help("排序与分组")
    }
}

/// 排序方式、顺序、分组三组选项（工具栏菜单和菜单栏共用）。
struct SortAndGroupItems: View {
    @Environment(BookmarksUIState.self) private var ui

    var body: some View {
        Picker("排序方式", selection: sortKey) {
            if ui.isSearching {
                Text("相关程度").tag(BookmarkSortKey?.none)
            }
            ForEach(BookmarkSortKey.allCases, id: \.self) { key in
                Text(key.title).tag(Optional(key))
            }
        }
        .pickerStyle(.inline)

        if let sort = ui.effectiveSort {
            Picker("顺序", selection: ascending) {
                Text(Self.orderTitle(sort.key, ascending: false)).tag(false)
                Text(Self.orderTitle(sort.key, ascending: true)).tag(true)
            }
            .pickerStyle(.inline)
        }

        Picker("分组", selection: grouping) {
            ForEach(ListPreferences.groupings(for: ui.sidebarSelection ?? .all), id: \.self) { grouping in
                Text(grouping == .none ? "不分组" : "按\(grouping.title)分组").tag(grouping)
            }
        }
        .pickerStyle(.inline)
        .disabled(ui.isSearching)
    }

    static func orderTitle(_ key: BookmarkSortKey, ascending: Bool) -> String {
        switch key {
        case .created, .lastOpened: ascending ? "从旧到新" : "从新到旧"
        case .openCount: ascending ? "从少到多" : "从多到少"
        case .title, .host: ascending ? "A 到 Z" : "Z 到 A"
        }
    }

    private var sortKey: Binding<BookmarkSortKey?> {
        Binding(
            get: { ui.effectiveSort?.key },
            set: { key in
                if let key {
                    ui.setSort(BookmarkSort(key))
                } else {
                    ui.searchSortOverride = nil
                }
            }
        )
    }

    private var ascending: Binding<Bool> {
        Binding(
            get: { ui.effectiveSort?.ascending ?? false },
            set: { value in
                guard let sort = ui.effectiveSort else { return }
                ui.setSort(BookmarkSort(sort.key, ascending: value))
            }
        )
    }

    private var grouping: Binding<BookmarkGrouping> {
        Binding(
            get: { ui.currentPreferences.grouping },
            set: { ui.currentPreferences.grouping = $0 }
        )
    }
}
