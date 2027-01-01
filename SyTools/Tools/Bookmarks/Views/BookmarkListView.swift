import SwiftUI

/// 内容区当前要显示的书签：按侧边栏、搜索、排序和分组算好。
struct BookmarkListing {
    let sections: [BookmarkSection]
    /// 跨文件夹的列表（全部、星标、搜索结果等）在每行显示所在文件夹。
    let showsFolder: Bool

    var bookmarks: [Bookmark] { sections.flatMap(\.bookmarks) }
    var isEmpty: Bool { sections.allSatisfy(\.bookmarks.isEmpty) }
    var isGrouped: Bool { sections.contains { $0.title != nil } }

    init(store: BookmarkStore, ui: BookmarksUIState) {
        let item = ui.sidebarSelection ?? .all
        let query = ui.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        var items: [Bookmark]
        if query.isEmpty {
            items = store.bookmarks(for: item)
        } else {
            let pool = ui.searchScope == .all ? store.bookmarks : store.bookmarks(for: item, includingSubfolders: true)
            items = store.search(query, in: pool).map(\.bookmark)
        }
        if let sort = ui.effectiveSort {
            items = sort.sorted(items)
        }
        let folderOrder = store.flattenedFolders().map(\.folder.id)
        sections = BookmarkGrouper.sections(
            items,
            grouping: ui.effectiveGrouping,
            sort: ui.effectiveSort ?? BookmarkSort(.created),
            folderOrder: folderOrder,
            folderTitle: { store.folderPath($0) }
        )
        if !query.isEmpty {
            showsFolder = true
        } else if case .folder = item {
            showsFolder = false
        } else {
            showsFolder = item != .unfiled && ui.effectiveGrouping != .folder
        }
    }
}

/// 中间的内容区：列表或表格，共用右键菜单、拖放和键盘操作。
struct BookmarkListView: View {
    @Environment(BookmarkStore.self) private var store
    @Environment(BookmarksUIState.self) private var ui
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        let listing = BookmarkListing(store: store, ui: ui)
        let key = ContentKey(item: ui.sidebarSelection ?? .all, mode: ui.viewMode)
        // 切换列表或显示方式时整块内容换成新的一份，旧的淡出、新的淡入。
        // 搜索、排序、分组的变化不改 key，保持瞬时。
        ZStack {
            content(listing)
                .id(key)
                .transition(.opacity)
        }
        .animation(Motion.contentSwitch, value: key)
        .scrollEdgeBar(edge: .top) {
            if ui.isSearching, (ui.sidebarSelection ?? .all) != .all {
                SearchScopeBar()
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            addDroppedLinks(urls)
        }
    }

    /// 决定内容区「是不是另一份」的东西：侧边栏项和显示方式。
    private struct ContentKey: Hashable {
        let item: SidebarItem
        let mode: BookmarkViewMode
    }

    @ViewBuilder
    private func content(_ listing: BookmarkListing) -> some View {
        if listing.isEmpty {
            BookmarkEmptyState()
        } else {
            switch ui.viewMode {
            case .list:
                BookmarkRowsView(listing: listing)
            case .table:
                BookmarkTableView(listing: listing)
            }
        }
    }

    /// 从浏览器拖链接进来：加到当前文件夹，已存在的跳过，标题在后台获取。
    private func addDroppedLinks(_ urls: [URL]) -> Bool {
        var added = false
        for url in urls {
            let string = url.absoluteString
            guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  store.existingBookmark(forURL: string) == nil
            else { continue }
            let bookmark = store.addBookmark(BookmarkDraft(url: string, folderID: ui.currentFolderID), undoManager: undoManager)
            if ui.sidebarSelection == .starred { store.setStarred([bookmark.id], true) }
            added = true
            Task {
                if let title = await PageMetadata.fetchTitle(for: url) {
                    store.updateBookmark(id: bookmark.id) { $0.title = title }
                }
            }
        }
        return added
    }
}

/// 搜索范围：在全部书签里搜，还是只在当前列表里搜（文件夹含子文件夹）。
/// 只在搜索、并且当前不是「全部书签」时显示在内容区上方。默认是最大范围（HIG Search fields）。
private struct SearchScopeBar: View {
    @Environment(BookmarkStore.self) private var store
    @Environment(BookmarksUIState.self) private var ui

    var body: some View {
        @Bindable var ui = ui
        HStack(spacing: 8) {
            Text("搜索范围")
                .foregroundStyle(.secondary)
            Picker("搜索范围", selection: $ui.searchScope) {
                Text("全部书签").tag(BookmarkSearchScope.all)
                Text(ui.title(in: store)).tag(BookmarkSearchScope.current)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Spacer(minLength: 0)
        }
        .controlSize(.small)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

/// 列表和表格共用的交互：右键菜单、双击打开、删除键、拷贝，以及给菜单栏命令用的焦点值。
private struct BookmarkCollectionBehavior: ViewModifier {
    @Environment(BookmarkStore.self) private var store
    @Environment(BookmarksUIState.self) private var ui
    @Environment(\.undoManager) private var undoManager
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .contextMenu(forSelectionType: Bookmark.ID.self) { ids in
                BookmarkContextMenu(ids: ids)
            } primaryAction: { ids in
                BookmarkActions.open(store.bookmarks(withIDs: ids), store: store)
            }
            .onDeleteCommand {
                store.deleteBookmarks(ui.selection, undoManager: undoManager)
            }
            .copyable(store.bookmarks(withIDs: ui.selection).map(\.url))
            .focused($focused)
            // 放到下一轮主循环再写：焦点变化可能发生在列表（NSTableView）的回调里，
            // 这时同步修改界面状态会触发 AppKit 的「重入」警告（以后会变成断言）。
            .onChange(of: focused) { _, value in
                DispatchQueue.main.async { ui.listHasFocus = value }
            }
            .onDisappear {
                DispatchQueue.main.async { ui.listHasFocus = false }
            }
            .onChange(of: ui.listFocusRequest) { _, request in
                if request != nil { focused = true }
            }
    }
}

// MARK: - 列表

private struct BookmarkRowsView: View {
    let listing: BookmarkListing
    @Environment(BookmarkStore.self) private var store
    @Environment(BookmarksUIState.self) private var ui

    var body: some View {
        @Bindable var ui = ui
        let sortKey = ui.effectiveSort?.key ?? .created
        List(selection: $ui.selection) {
            ForEach(listing.sections) { section in
                if let title = section.title {
                    Section(title) {
                        rows(section.bookmarks, sortKey: sortKey)
                    }
                } else {
                    rows(section.bookmarks, sortKey: sortKey)
                }
            }
        }
        .listStyle(.inset)
        .modifier(BookmarkCollectionBehavior())
    }

    private func rows(_ bookmarks: [Bookmark], sortKey: BookmarkSortKey) -> some View {
        ForEach(bookmarks) { bookmark in
            BookmarkRow(
                bookmark: bookmark,
                folderName: listing.showsFolder ? store.folder(id: bookmark.folderID)?.name : nil,
                sortKey: sortKey
            )
            .draggable(SyDragItem.bookmark(bookmark)) {
                Label(bookmark.displayTitle, systemImage: "bookmark")
            }
        }
    }
}

/// 列表的一行：32 pt 图标块，标题，次要文字「网站 · 时间 · 文件夹」，右侧只放状态标记。
struct BookmarkRow: View {
    let bookmark: Bookmark
    let folderName: String?
    var sortKey: BookmarkSortKey = .created

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 12) {
                FaviconTile(bookmark, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(bookmark.displayTitle)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(AppFont.secondary)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
            }
            // 行尾的状态标记，各自带 12 pt 前间距；没有时不占位置。
            if !bookmark.notes.isEmpty {
                Image(systemName: "note.text")
                    .foregroundStyle(.secondary)
                    .help(bookmark.notes)
                    .padding(.leading, 12)
            }
            StarMarker(isOn: bookmark.starred)
        }
        .padding(.vertical, 6)
        .help(bookmark.url)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var subtitle: String {
        var parts = [bookmark.displayHost]
        switch sortKey {
        case .lastOpened:
            parts.append(bookmark.lastOpenedAt.map { "打开于 " + BookmarkDateText.short($0) } ?? "从未打开")
        case .openCount:
            parts.append("打开 \(bookmark.openCount) 次")
        case .created, .title, .host:
            parts.append(BookmarkDateText.short(bookmark.createdAt))
        }
        if let folderName { parts.append(folderName) }
        return parts.joined(separator: " · ")
    }

    private var accessibilityText: String {
        var parts = [bookmark.displayTitle, bookmark.displayHost]
        if let folderName { parts.append(folderName) }
        if bookmark.starred { parts.append("已加星标") }
        if !bookmark.notes.isEmpty { parts.append("有备注") }
        return parts.joined(separator: "，")
    }
}

/// 行尾的星标。一直留在视图里，只改大小和透明度：
/// 列表单元格里新插入的视图不会播放过渡动画（移除的会），所以不用 if 插入 / 移除。
struct StarMarker: View {
    let isOn: Bool
    /// 列表行里没有星标时不占位置（宽度和 12 pt 前间距一起收起）；表格列里宽度固定，不需要。
    var collapses = true

    var body: some View {
        Image(systemName: "star.fill")
            .foregroundStyle(.yellow)
            .scaleEffect(isOn ? 1 : 0.4)
            .opacity(isOn ? 1 : 0)
            .frame(width: collapses ? (isOn ? 16 : 0) : nil)
            .padding(.leading, collapses && isOn ? 12 : 0)
            .help(isOn ? "已加星标" : "")
            .accessibilityHidden(!isOn)
            .accessibilityLabel("已加星标")
    }
}

enum BookmarkDateText {
    /// 一周内用「3 天前」，今年内用「3月2日」，更早带年份。
    static func short(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        if now.timeIntervalSince(date) < 7 * 86_400, date <= now {
            return date.formatted(.relative(presentation: .named))
        }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            return date.formatted(.dateTime.month().day())
        }
        return date.formatted(.dateTime.year().month().day())
    }
}

// MARK: - 表格

private struct BookmarkTableView: View {
    let listing: BookmarkListing
    @Environment(BookmarkStore.self) private var store
    @Environment(BookmarksUIState.self) private var ui
    @State private var columnCustomization: TableColumnCustomization<Bookmark> = BookmarkColumnPersistence.load()

    var body: some View {
        @Bindable var ui = ui
        Group {
            // TableRowBuilder 不支持 if，分组和不分组是两张表，共用同一组列。
            if listing.isGrouped {
                Table(of: Bookmark.self, selection: $ui.selection, sortOrder: sortOrder, columnCustomization: $columnCustomization) {
                    columns
                } rows: {
                    ForEach(listing.sections) { section in
                        Section(section.title ?? "") {
                            ForEach(section.bookmarks) { bookmark in
                                TableRow(bookmark).draggable(SyDragItem.bookmark(bookmark))
                            }
                        }
                    }
                }
            } else {
                Table(of: Bookmark.self, selection: $ui.selection, sortOrder: sortOrder, columnCustomization: $columnCustomization) {
                    columns
                } rows: {
                    ForEach(listing.bookmarks) { bookmark in
                        TableRow(bookmark).draggable(SyDragItem.bookmark(bookmark))
                    }
                }
            }
        }
        .modifier(BookmarkCollectionBehavior())
        .onChange(of: columnCustomization) { _, newValue in
            BookmarkColumnPersistence.save(newValue)
        }
    }

    /// 表头排序和工具栏「排序方式」是同一个状态。搜索时默认按相关程度，表头不显示排序。
    private var sortOrder: Binding<[KeyPathComparator<Bookmark>]> {
        Binding(
            get: { ui.effectiveSort.map { [BookmarkSortColumns.comparator(for: $0)] } ?? [] },
            set: { newValue in
                guard let first = newValue.first, let key = BookmarkSortColumns.key(for: first) else { return }
                ui.setSort(BookmarkSort(key, ascending: first.order == .forward))
            }
        )
    }

    @TableColumnBuilder<Bookmark, KeyPathComparator<Bookmark>>
    private var columns: some TableColumnContent<Bookmark, KeyPathComparator<Bookmark>> {
        TableColumn("名称", value: \.displayTitle) { bookmark in
            HStack(spacing: 7) {
                FaviconTile(bookmark, size: 16)
                Text(bookmark.displayTitle)
                    .lineLimit(1)
            }
            .help(bookmark.url)
        }
        .width(min: 160, ideal: 260)
        .customizationID("title")
        .disabledCustomizationBehavior(.visibility)

        TableColumn("星标") { bookmark in
            StarMarker(isOn: bookmark.starred, collapses: false)
        }
        .width(min: 24, ideal: 32, max: 44)
        .alignment(.center)
        .customizationID("starred")
        .defaultVisibility(.hidden)

        TableColumn("网站", value: \.displayHost) { bookmark in
            Text(bookmark.displayHost)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .width(min: 90, ideal: 130)
        .customizationID("host")

        TableColumn("文件夹") { bookmark in
            Text(store.folderPath(bookmark.folderID))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .width(min: 70, ideal: 100)
        .customizationID("folder")

        TableColumn("备注") { bookmark in
            Text(bookmark.notes)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .width(min: 80, ideal: 160)
        .customizationID("notes")
        .defaultVisibility(.hidden)

        TableColumn("添加时间", value: \.createdAt) { bookmark in
            Text(bookmark.createdAt, format: .dateTime.year().month(.twoDigits).day(.twoDigits))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .width(min: 80, ideal: 88)
        .customizationID("created")

        TableColumn("上次打开", value: \.lastOpenedSortDate) { bookmark in
            Text(bookmark.lastOpenedAt.map { $0.formatted(.relative(presentation: .named)) } ?? "—")
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .width(min: 70, ideal: 100)
        .customizationID("lastOpened")
        .defaultVisibility(.hidden)

        TableColumn("打开次数", value: \.openCount) { bookmark in
            Text(bookmark.openCount, format: .number)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .width(min: 50, ideal: 70)
        .alignment(.trailing)
        .customizationID("openCount")
        .defaultVisibility(.hidden)
    }
}

/// 表头的 KeyPath 和排序方式互相转换。
enum BookmarkSortColumns {
    static func comparator(for sort: BookmarkSort) -> KeyPathComparator<Bookmark> {
        let order: SortOrder = sort.ascending ? .forward : .reverse
        switch sort.key {
        case .title: return KeyPathComparator(\Bookmark.displayTitle, order: order)
        case .host: return KeyPathComparator(\Bookmark.displayHost, order: order)
        case .created: return KeyPathComparator(\Bookmark.createdAt, order: order)
        case .lastOpened: return KeyPathComparator(\Bookmark.lastOpenedSortDate, order: order)
        case .openCount: return KeyPathComparator(\Bookmark.openCount, order: order)
        }
    }

    static func key(for comparator: KeyPathComparator<Bookmark>) -> BookmarkSortKey? {
        BookmarkSortKey.allCases.first { comparator.keyPath == self.comparator(for: BookmarkSort($0)).keyPath }
    }
}

enum BookmarkColumnPersistence {
    static func load() -> TableColumnCustomization<Bookmark> {
        guard let data = UserDefaults.standard.data(forKey: SettingsKey.bookmarkColumns),
              let value = try? JSONDecoder().decode(TableColumnCustomization<Bookmark>.self, from: data)
        else { return TableColumnCustomization<Bookmark>() }
        return value
    }

    static func save(_ value: TableColumnCustomization<Bookmark>) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: SettingsKey.bookmarkColumns)
        }
    }
}

// MARK: - 空状态

private struct BookmarkEmptyState: View {
    @Environment(BookmarkStore.self) private var store
    @Environment(BookmarksUIState.self) private var ui
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        if store.bookmarks.isEmpty {
            ContentUnavailableView {
                Label("还没有书签", systemImage: "bookmark")
            } description: {
                Text("导入旧的 D 书签数据或浏览器书签，也可以直接把网页链接拖到这里。开启 iCloud 同步后，其他 Mac 上的书签会自动出现。")
            } actions: {
                Button("导入书签…") {
                    DataTransfer.importInteractively(into: store, undoManager: undoManager)
                }
                .buttonStyle(.borderedProminent)
                Button("从 D 书签云端导入…") {
                    AppServices.shared.windows.showLegacyImport()
                }
            }
        } else if ui.isSearching {
            ContentUnavailableView.search(text: ui.searchText)
        } else {
            switch ui.sidebarSelection ?? .all {
            case .starred:
                ContentUnavailableView("没有星标书签", systemImage: "star", description: Text("给书签加上星标（⇧⌘L），或把书签拖到侧边栏的「星标」上。"))
            case .recent:
                ContentUnavailableView("最近 \(BookmarkStore.recentDays) 天没有添加书签", systemImage: "clock")
            case .frequent:
                ContentUnavailableView("还没有常用书签", systemImage: "flame", description: Text("从启动器或这里打开过的书签会出现在这里。"))
            case .unfiled:
                ContentUnavailableView("没有未归类的书签", systemImage: "tray", description: Text("所有书签都已放进文件夹。"))
            case .folder:
                ContentUnavailableView("文件夹是空的", systemImage: "folder", description: Text("把书签拖到左侧的文件夹上即可移动。"))
            case .all:
                ContentUnavailableView("没有书签", systemImage: "bookmark")
            }
        }
    }
}

// MARK: - 右键菜单

/// 书签的右键菜单（列表、表格共用）。三组；不显示快捷键（快捷键在菜单栏里）。
struct BookmarkContextMenu: View {
    let ids: Set<String>
    @Environment(BookmarkStore.self) private var store
    @Environment(BookmarksUIState.self) private var ui
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        let items = store.bookmarks(withIDs: ids)
        if !items.isEmpty {
            Button(items.count == 1 ? "打开" : "打开 \(items.count) 个书签") {
                BookmarkActions.open(items, store: store)
            }
            OpenWithMenu(bookmarks: items)
            Button(items.count == 1 ? "复制链接" : "复制 \(items.count) 个链接") {
                BookmarkActions.copyLinks(items)
            }
            CopyAsMenu(bookmarks: items)
            ShareLink(items: items.compactMap { URL(string: $0.url) }) {
                Text("分享")
            }

            Divider()

            let allStarred = items.allSatisfy(\.starred)
            Button(allStarred ? "取消星标" : "加星标") {
                store.setStarred(Set(items.map(\.id)), !allStarred, undoManager: undoManager)
            }
            Menu("移动到") {
                FolderMenuItems { folderID in
                    store.moveBookmarks(Set(items.map(\.id)), to: folderID, undoManager: undoManager)
                }
            }
            if items.count == 1 {
                Button("编辑…") {
                    ui.selection = [items[0].id]
                    ui.editInInspector()
                }
            }
            Button("刷新网站图标") {
                FaviconService.shared.refresh(hosts: items.map(\.host))
            }

            Divider()

            Button(items.count == 1 ? "删除" : "删除 \(items.count) 个书签", role: .destructive) {
                store.deleteBookmarks(Set(items.map(\.id)), undoManager: undoManager)
            }
        }
    }
}

struct OpenWithMenu: View {
    let bookmarks: [Bookmark]
    @Environment(BookmarkStore.self) private var store

    var body: some View {
        Menu("用…打开") {
            ForEach(BookmarkActions.installedBrowsers()) { browser in
                Button {
                    BookmarkActions.open(bookmarks, store: store, with: browser)
                } label: {
                    Label { Text(browser.name) } icon: { Image(nsImage: browser.icon) }
                }
            }
        }
    }
}

struct CopyAsMenu: View {
    let bookmarks: [Bookmark]

    var body: some View {
        Menu("拷贝为") {
            ForEach(BookmarkActions.CopyFormat.allCases, id: \.self) { format in
                Button(format.title) { BookmarkActions.copy(bookmarks, as: format) }
            }
        }
    }
}

/// 「移动到」菜单：按文件夹层级嵌套。有子文件夹的文件夹，第一项是它自己。
struct FolderMenuItems: View {
    let action: (String?) -> Void
    @Environment(BookmarkStore.self) private var store

    var body: some View {
        Button("未归类") { action(nil) }
        Divider()
        FolderMenuLevel(nodes: store.folderTree(), action: action)
    }
}

private struct FolderMenuLevel: View {
    let nodes: [FolderNode]
    let action: (String?) -> Void

    var body: some View {
        ForEach(nodes) { node in
            if node.children.isEmpty {
                Button(node.folder.name) { action(node.id) }
            } else {
                Menu(node.folder.name) {
                    Button("移到「\(node.folder.name)」") { action(node.id) }
                    Divider()
                    FolderMenuLevel(nodes: node.children, action: action)
                }
            }
        }
    }
}

extension BookmarkStore {
    /// 按 ID 取书签，保持库里的顺序。
    func bookmarks(withIDs ids: Set<String>) -> [Bookmark] {
        guard !ids.isEmpty else { return [] }
        return bookmarks.filter { ids.contains($0.id) }
    }
}
