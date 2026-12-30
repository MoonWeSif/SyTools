import SwiftUI

/// 书签工具接入启动器。
/// - 根搜索：当前网页、最近打开、搜索结果、输入网址时直接添加。
/// - 进入后（「书签」「sq」「bm」）：只搜书签；空输入时显示当前网页、星标和最近打开。
struct BookmarkLauncherTool: LauncherTool {
    let store: BookmarkStore
    let windows: WindowCoordinator

    let id = "bookmarks"
    let name = "书签"
    var icon: LauncherItem.Icon { .symbol("bookmark.fill", .blue) }
    let keywords = ["sq", "shuqian", "bm", "bookmark", "bookmarks"]
    let placeholder = "搜索书签"
    let summary = "只搜索书签"
    let isEnterable = true

    func rootSections(for query: String, context: LauncherContext) -> [LauncherSection] {
        if query.isEmpty {
            var sections: [LauncherSection] = []
            if let page = context.currentPage {
                sections.append(LauncherSection(id: "page", title: "当前网页 · \(page.browserName)", items: [pageItem(page, context: context)]))
            }
            sections.append(recentSection(limit: 7))
            return sections
        }
        return searchSections(query, limit: 40, context: context)
    }

    func toolSections(for query: String, context: LauncherContext) -> [LauncherSection] {
        if query.isEmpty {
            var sections: [LauncherSection] = []
            if let page = context.currentPage {
                sections.append(LauncherSection(id: "page", title: "当前网页 · \(page.browserName)", items: [pageItem(page, context: context)]))
            }
            let starred = store.starredBookmarks
                .sorted { $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending }
                .prefix(9)
            if !starred.isEmpty {
                sections.append(LauncherSection(id: "starred", title: "星标", items: starred.map { item(for: $0) }))
            }
            sections.append(recentSection(limit: 9))
            return sections
        }
        return searchSections(query, limit: 100, context: context)
    }

    // MARK: -

    private func searchSections(_ query: String, limit: Int, context: LauncherContext) -> [LauncherSection] {
        var sections: [LauncherSection] = []
        let matches = store.search(query).prefix(limit).map { item(for: $0.bookmark, score: $0.score) }
        sections.append(LauncherSection(id: "bookmarks", title: "书签", items: Array(matches)))

        if URLHelpers.looksLikeURL(query),
           let url = URLHelpers.normalizedInput(query),
           store.existingBookmark(forURL: url) == nil {
            let draft = BookmarkDraft(url: url, folderID: BookmarkDraft.lastUsedFolderID(in: store))
            sections.append(LauncherSection(id: "add-url", title: "添加", items: [
                LauncherItem(
                    id: "add-url",
                    title: "添加为书签",
                    subtitle: url,
                    icon: .symbol("plus", .blue),
                    score: 1,
                    perform: { [windows] in windows.showQuickAdd(prefill: draft, restoring: context.frontmostApp) },
                    copyText: url,
                    primaryHint: "添加"
                ),
            ]))
        }
        return sections
    }

    private func recentSection(limit: Int) -> LauncherSection {
        let opened = store.bookmarks
            .filter { $0.lastOpenedAt != nil }
            .sorted { $0.lastOpenedSortDate > $1.lastOpenedSortDate }
            .prefix(limit)
        if !opened.isEmpty {
            return LauncherSection(id: "recent", title: "最近打开", items: opened.map { item(for: $0) })
        }
        let added = store.bookmarks.sorted { $0.createdAt > $1.createdAt }.prefix(limit)
        return LauncherSection(id: "recent", title: "最近添加", items: added.map { item(for: $0) })
    }

    private func pageItem(_ page: BrowserPage, context: LauncherContext) -> LauncherItem {
        if let existing = store.existingBookmark(forURL: page.url) {
            let folder = store.folderPath(existing.folderID)
            return LauncherItem(
                id: "page",
                title: "已收藏：\(existing.displayTitle)",
                subtitle: folder.isEmpty ? "未归类" : folder,
                icon: .symbol("checkmark", .green),
                perform: { [windows] in windows.showBookmarks(reveal: existing.id) },
                copyText: page.url,
                primaryHint: "在书签中显示",
                extraActions: { [editAction(existing)] }
            )
        }
        let draft = BookmarkDraft(title: page.title, url: page.url, folderID: BookmarkDraft.lastUsedFolderID(in: store))
        return LauncherItem(
            id: "page",
            title: "收藏「\(page.title)」",
            subtitle: page.url,
            icon: .symbol("plus", .blue),
            perform: { [windows] in windows.showQuickAdd(prefill: draft, restoring: context.frontmostApp) },
            copyText: page.url,
            primaryHint: "收藏"
        )
    }

    private func item(for bookmark: Bookmark, score: Double = 0) -> LauncherItem {
        let folder = store.folder(id: bookmark.folderID)?.name
        return LauncherItem(
            id: "bookmark:" + bookmark.id,
            title: bookmark.displayTitle,
            subtitle: bookmark.url,
            icon: .favicon(url: bookmark.url, title: bookmark.title),
            badge: folder,
            score: score,
            perform: { [store] in BookmarkActions.open([bookmark], store: store) },
            copyText: bookmark.url,
            reveal: { [windows] in windows.showBookmarks(reveal: bookmark.id) },
            extraActions: { extraActions(for: bookmark) }
        )
    }

    /// ⌘K 里除了「打开 / 在书签中显示 / 复制链接」之外的操作。「用某个浏览器打开」放最后：能打开网页的 App 可能很多。
    private func extraActions(for bookmark: Bookmark) -> [LauncherAction] {
        var actions: [LauncherAction] = [
            LauncherAction(
                id: "copy-markdown",
                title: "拷贝为 Markdown",
                symbol: "text.badge.plus",
                run: .copy(BookmarkActions.markdown(bookmark))
            ),
            editAction(bookmark),
        ]
        let starred = bookmark.starred
        actions.append(LauncherAction(
            id: "star",
            title: starred ? "取消星标" : "加星标",
            symbol: starred ? "star.slash" : "star",
            run: .perform { [store, windows] in
                store.setStarred([bookmark.id], !starred, undoManager: windows.bookmarksUndoManager)
            }
        ))
        actions += BookmarkActions.installedBrowsers().map { browser in
            LauncherAction(
                id: "open-with:" + browser.bundleID,
                title: "用 \(browser.name) 打开",
                symbol: "safari",
                run: .perform { [store] in BookmarkActions.open([bookmark], store: store, with: browser) }
            )
        }
        return actions
    }

    private func editAction(_ bookmark: Bookmark) -> LauncherAction {
        LauncherAction(
            id: "edit",
            title: "编辑…",
            symbol: "pencil",
            run: .perform { [windows] in windows.editBookmark(bookmark.id) }
        )
    }
}

/// 应用级命令（打开管理窗口、设置、同步、退出）。只出现在根搜索里。
struct CommandLauncherTool: LauncherTool {
    private struct Command {
        let id: String
        let title: String
        let symbol: String
        let color: Color
        let keys: [TextKeys]
        let action: () -> Void
    }

    let id = "commands"
    let name = "命令"
    var icon: LauncherItem.Icon { .symbol("command", .gray) }
    private let commands: [Command]

    init(windows: WindowCoordinator) {
        func command(_ id: String, _ title: String, _ symbol: String, _ color: Color, keywords: [String], action: @escaping () -> Void) -> Command {
            Command(id: id, title: title, symbol: symbol, color: color, keys: ([title] + keywords).map(TextKeys.init), action: action)
        }
        commands = [
            command("cmd.bookmarks", "书签管理", "bookmark.fill", .blue, keywords: ["bookmarks", "manage"]) {
                windows.showBookmarks()
            },
            command("cmd.add", "添加书签", "plus", .blue, keywords: ["add bookmark", "new"]) {
                windows.presentAddBookmark()
            },
            command("cmd.import", "导入书签", "square.and.arrow.down", .indigo, keywords: ["import"]) {
                windows.showBookmarks()
                DataTransfer.importInteractively(into: AppServices.shared.bookmarks)
            },
            command("cmd.sync", "立即同步书签", "arrow.triangle.2.circlepath", .teal, keywords: ["sync", "icloud", "tongbu"]) {
                Task { await AppServices.shared.sync.syncNow() }
            },
            command("cmd.settings", "设置", "gearshape.fill", .gray, keywords: ["settings", "preferences", "偏好"]) {
                windows.showSettings()
            },
            command("cmd.quit", "退出 SyTools", "power", .red, keywords: ["quit", "exit"]) {
                NSApp.terminate(nil)
            },
        ]
    }

    func rootSections(for query: String, context: LauncherContext) -> [LauncherSection] {
        guard !query.isEmpty else { return [] }
        let tokens = FuzzyMatcher.tokens(of: query)
        let matches: [LauncherItem] = commands.compactMap { command in
            var total = 0.0
            for token in tokens {
                guard let best = command.keys.compactMap({ FuzzyMatcher.score(token: token, in: $0) }).max() else { return nil }
                total += best
            }
            return LauncherItem(
                id: command.id,
                title: command.title,
                subtitle: nil,
                icon: .symbol(command.symbol, command.color),
                badge: "命令",
                score: total / Double(tokens.count),
                perform: command.action,
                primaryHint: "执行"
            )
        }
        .sorted { $0.score > $1.score }
        return [LauncherSection(id: "commands", title: "命令", items: matches)]
    }
}
