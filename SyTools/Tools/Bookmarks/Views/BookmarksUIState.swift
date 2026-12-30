import Foundation
import Observation
import SwiftUI

/// 搜索范围：默认是最大范围「全部书签」（HIG Search fields）。
nonisolated enum BookmarkSearchScope: String, Hashable, Sendable {
    case all
    case current
}

/// 书签管理窗口的界面状态。放在窗口外面，启动器、菜单栏命令可以借此操作窗口里的内容。
@Observable
final class BookmarksUIState {
    var sidebarSelection: SidebarItem? = .all {
        didSet {
            if oldValue != sidebarSelection { selection = [] }
        }
    }
    /// 内容区（列表或表格）里选中的书签 ID。
    var selection: Set<String> = []
    var searchText = "" {
        didSet {
            if searchText.trimmingCharacters(in: .whitespaces).isEmpty { searchSortOverride = nil }
        }
    }
    var searchScope: BookmarkSearchScope = .all
    /// 搜索结果默认按相关程度排；在表格里点表头后改用这个排序，清空搜索时恢复。
    var searchSortOverride: BookmarkSort?
    var editor: EditorRequest?
    var renamingFolderID: String?
    var folderPendingDeletion: BookmarkFolder?
    /// 正在编辑图标和颜色的文件夹（侧边栏里弹出选择框）。
    var appearanceEditingFolderID: String?
    /// 让检查器把焦点放到标题输入框（「显示简介并编辑」）。每次请求换一个值。
    var inspectorFocusRequest: UUID?
    /// 侧边栏是否显示。搜索框在侧边栏顶部，⌘F 时侧边栏收起着就先展开。
    var columnVisibility: NavigationSplitViewVisibility = .all
    /// 让侧边栏顶部的搜索框获得焦点（⌘F）。每次请求换一个值。
    var searchFocusRequest: UUID?
    /// 让书签列表获得焦点（在检查器里按 Esc 退出输入框之后，↑↓ 可以接着选）。每次请求换一个值。
    var listFocusRequest: UUID?
    /// 书签窗口是当前窗口（由窗口代理维护）。「显示」菜单里的命令只在这时可用。
    var windowIsKey = false
    /// 书签列表或表格有键盘焦点。针对所选书签的菜单命令只在这时可用：
    /// 例如在检查器里输入时，⌘⌫ 仍然是删除文字，不会删掉书签。
    var listHasFocus = false

    /// 侧边栏里正在拖的文件夹：开始拖动时记下。悬停时读不到拖动的内容，靠它判断落点是否有效。
    /// 只在拖动带着文件夹标记类型时使用，所以上一次拖动留下的旧值不会被误用。
    @ObservationIgnored var draggingFolderID: String?
    /// 拖动时指针停在中间、松手就会放进去的文件夹（显示整行高亮）。两行之间的插入线由系统画。
    var folderDropTargetID: String?
    /// 拖着悬停在收起的文件夹上一会儿后自动展开（见 `FolderDropTargeting.springLoad`）。
    @ObservationIgnored var springLoad: (folderID: String, task: Task<Void, Never>)?
    /// 最近一次收到侧边栏拖放更新的时间，和拖动期间定时检查的任务。
    @ObservationIgnored var lastDropUpdate = Date.distantPast
    @ObservationIgnored var dropWatchdog: Task<Void, Never>?
    /// 拖文件夹期间侧边栏暂时交出了键盘焦点（稳住选中行的样式），以及拖完要还回去的焦点。
    @ObservationIgnored var dropHoldsFocus = false
    @ObservationIgnored weak var dropSavedResponder: NSResponder?

    /// 菜单栏命令作用的书签：书签窗口在前台、列表有焦点时是所选的书签，否则为空。
    var commandTargetIDs: Set<String> {
        windowIsKey && listHasFocus ? selection : []
    }

    var showInspector: Bool = UserDefaults.standard.object(forKey: SettingsKey.showInspector) as? Bool ?? true {
        didSet { UserDefaults.standard.set(showInspector, forKey: SettingsKey.showInspector) }
    }

    var expandedFolders: Set<String> = Set(UserDefaults.standard.stringArray(forKey: SettingsKey.expandedFolders) ?? []) {
        didSet { UserDefaults.standard.set(Array(expandedFolders), forKey: SettingsKey.expandedFolders) }
    }

    /// 侧边栏每一项各自的显示偏好。
    private(set) var listPreferences: [String: ListPreferences] = BookmarksUIState.loadPreferences()

    var currentFolderID: String? {
        if case .folder(let id) = sidebarSelection { return id }
        return nil
    }

    var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - 显示偏好

    func preferences(for item: SidebarItem) -> ListPreferences {
        listPreferences[item.preferenceKey] ?? Self.defaultPreferences(for: item)
    }

    var currentPreferences: ListPreferences {
        get { preferences(for: sidebarSelection ?? .all) }
        set {
            let key = (sidebarSelection ?? .all).preferenceKey
            guard listPreferences[key] != newValue else { return }
            listPreferences[key] = newValue
            savePreferences()
        }
    }

    var viewMode: BookmarkViewMode {
        get { currentPreferences.viewMode }
        set { currentPreferences.viewMode = newValue }
    }

    /// 当前生效的排序：搜索时默认按相关程度（nil）。
    var effectiveSort: BookmarkSort? {
        isSearching ? searchSortOverride : currentPreferences.sort
    }

    func setSort(_ sort: BookmarkSort) {
        if isSearching {
            searchSortOverride = sort
        } else {
            currentPreferences.sort = sort
        }
    }

    /// 搜索时不分组。
    var effectiveGrouping: BookmarkGrouping {
        isSearching ? .none : currentPreferences.grouping
    }

    private static func defaultPreferences(for item: SidebarItem) -> ListPreferences {
        var preferences = ListPreferences.defaults(for: item)
        // 沿用旧版本里在表格上选过的排序（以前所有列表共用一个排序）。
        switch item {
        case .all, .starred, .unfiled, .folder:
            if let legacy = legacySort { preferences.sort = legacy }
        case .recent, .frequent:
            break
        }
        return preferences
    }

    private static let legacySort: BookmarkSort? = {
        guard let stored = UserDefaults.standard.string(forKey: SettingsKey.bookmarkSort) else { return nil }
        let parts = stored.split(separator: ":").map(String.init)
        let keys: [String: BookmarkSortKey] = ["title": .title, "host": .host, "created": .created, "lastOpened": .lastOpened, "openCount": .openCount]
        guard parts.count == 2, let key = keys[parts[0]] else { return nil }
        return BookmarkSort(key, ascending: parts[1] == "asc")
    }()

    private static func loadPreferences() -> [String: ListPreferences] {
        guard let data = UserDefaults.standard.data(forKey: SettingsKey.listPreferences),
              let decoded = try? JSONDecoder().decode([String: ListPreferences].self, from: data)
        else { return [:] }
        return decoded
    }

    private func savePreferences() {
        if let data = try? JSONEncoder().encode(listPreferences) {
            UserDefaults.standard.set(data, forKey: SettingsKey.listPreferences)
        }
    }

    // MARK: - 操作

    func reveal(bookmarkID: String, in store: BookmarkStore) {
        guard let bookmark = store.bookmark(id: bookmarkID) else { return }
        searchText = ""
        if let folderID = store.validFolderID(bookmark.folderID) {
            expandedFolders.formUnion(store.ancestorFolderIDs(of: folderID))
            sidebarSelection = .folder(folderID)
        } else {
            sidebarSelection = .unfiled
        }
        selection = [bookmarkID]
        showInspector = true
    }

    /// 「显示简介并编辑」：打开检查器并把焦点放到标题上。
    func editInInspector() {
        guard selection.count == 1 else { return }
        showInspector = true
        inspectorFocusRequest = UUID()
    }

    func createFolder(in store: BookmarkStore, parentID: String? = nil, undoManager: UndoManager?) {
        let parent = parentID ?? currentFolderID
        let folder = store.addFolder(
            name: store.uniqueFolderName("新建文件夹", parentID: parent),
            parentID: parent,
            undoManager: undoManager
        )
        if let parent {
            expandedFolders.formUnion(store.ancestorFolderIDs(of: parent) + [parent])
        }
        sidebarSelection = .folder(folder.id)
        renamingFolderID = folder.id
    }

    func title(in store: BookmarkStore) -> String {
        Self.title(of: sidebarSelection ?? .all, in: store)
    }

    static func title(of item: SidebarItem, in store: BookmarkStore) -> String {
        switch item {
        case .all: "全部书签"
        case .starred: "星标"
        case .recent: "最近添加"
        case .frequent: "常用"
        case .unfiled: "未归类"
        case .folder(let id): store.folder(id: id)?.name ?? "书签"
        }
    }
}
