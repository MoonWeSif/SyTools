import AppKit
import Observation

enum LauncherMetrics {
    static let width: CGFloat = 680
    static let searchBarHeight: CGFloat = 58
    static let rowHeight: CGFloat = 46
    static let sectionHeaderHeight: CGFloat = 26
    static let rowSpacing: CGFloat = 2
    static let listPadding: CGFloat = 8
    static let footerHeight: CGFloat = 34
    static let maxListHeight: CGFloat = 430
    static let cornerRadius: CGFloat = 24
    /// 面板顶边离屏幕可用区域顶部的距离，占可用高度的比例。照聚焦（Spotlight）的位置：
    /// 2026-12-10 在你的 2560×1440 屏幕上，聚焦窗口顶边在可用区域往下约 350 点（可用高 1319 点），即 26.5%。
    /// 原来是 18%，比聚焦高了约 110 点。
    static let topOffsetRatio: CGFloat = 0.265
    /// 面板窗口固定为结果最多时的高度；玻璃板在窗口里伸缩，下方透明区域的点击会穿透到后面的窗口。
    static var maxPanelHeight: CGFloat { searchBarHeight + 1 + maxListHeight + footerHeight }
}

/// 启动器的状态。三种模式：
/// - 根搜索：所有工具的结果一起排序；
/// - 工具界面（`activeToolID` 不为空）：只显示一个工具的内容，Esc 返回根搜索并恢复原来的输入；
/// - 操作列表（`actionTarget` 不为空，⌘K）：列出选中那一行能做的操作，Esc 返回。
@Observable
final class LauncherModel {
    var query = "" {
        didSet {
            guard oldValue != query, !isBatching else { return }
            userMovedSelection = false
            refresh()
        }
    }
    private(set) var sections: [LauncherSection] = []
    var selectedID: String?
    /// 每次显示时递增，视图据此把焦点放回搜索框。
    private(set) var presentationCount = 0
    /// 只有键盘移动选中项时才需要滚动跟随。
    private(set) var scrollRequest = 0
    /// 玻璃板当前显示的高度。由面板控制器设置：显示中时带动画追随 `panelHeight`，否则直接设置。
    var displayedHeight: CGFloat = LauncherMetrics.searchBarHeight
    /// 面板内容是否处于显示状态（呼出时淡入放大，收起时淡出）。由面板控制器设置。
    var isPresented = false
    /// 当前所在的工具；nil 表示根搜索。
    private(set) var activeToolID: String?
    /// ⌘K 操作列表是为哪一行打开的；nil 表示没有打开。
    private(set) var actionTarget: LauncherItem?
    /// 当前工具正在用自己的界面显示（没有结果列表）。
    private(set) var customViewActive = false
    /// 工具自己的界面内容的高度（由界面上报），面板高度跟着它伸缩。
    var customContentHeight: CGFloat = 0 {
        didSet {
            guard customViewActive, abs(customContentHeight - oldValue) > 0.5 else { return }
            onLayoutChange()
        }
    }

    @ObservationIgnored var context = LauncherContext()
    @ObservationIgnored private var userMovedSelection = false
    @ObservationIgnored private var isBatching = false
    /// 进入工具前根搜索里的输入，返回时恢复。
    @ObservationIgnored private var savedRootQuery = ""
    /// 打开操作列表前的输入和选中项，返回时恢复。
    @ObservationIgnored private var savedBeforeActions: (query: String, selectedID: String?)?
    /// 打开操作列表时算好的操作（之后输入只做筛选）。
    @ObservationIgnored private var actionList: [LauncherAction] = []
    @ObservationIgnored var onLayoutChange: () -> Void = {}
    @ObservationIgnored var onDismiss: () -> Void = {}
    @ObservationIgnored var copyText: (String) -> Void = { text in
        let pasteboard = BookmarkActions.pasteboard
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
    @ObservationIgnored let tools: [LauncherTool]

    init(tools: [LauncherTool]) {
        self.tools = tools
    }

    var items: [LauncherItem] { sections.flatMap(\.items) }

    var selectedItem: LauncherItem? {
        guard let selectedID else { return nil }
        return items.first { $0.id == selectedID }
    }

    var activeTool: LauncherTool? {
        guard let activeToolID else { return nil }
        return tools.first { $0.id == activeToolID }
    }

    var placeholder: String {
        if actionTarget != nil { return "搜索操作" }
        return activeTool?.placeholder ?? "搜索书签、命令和工具"
    }

    // MARK: - 显示

    /// 每次呼出时调用：回到根搜索（或直接进入指定的工具），清空输入。
    func prepareForPresentation(context: LauncherContext, entering entry: ToolEntry? = nil) {
        self.context = context
        batch {
            actionTarget = nil
            savedBeforeActions = nil
            savedRootQuery = ""
            if let entry, tool(entry.toolID)?.isEnterable == true {
                activeToolID = entry.toolID
                query = entry.input
            } else {
                activeToolID = nil
                query = ""
            }
        }
        userMovedSelection = false
        presentationCount += 1
        refresh()
    }

    /// 只在根搜索时刷新（兜底项的实时译文到了时用）。
    func refreshIfShowingRoot() {
        guard activeToolID == nil, actionTarget == nil else { return }
        refresh()
    }

    func updateContext(_ update: (inout LauncherContext) -> Void) {
        update(&context)
        refresh()
    }

    func refresh() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var custom = false
        if let actionTarget {
            sections = [actionSection(for: actionTarget, filter: trimmed)].filter { !$0.items.isEmpty }
        } else if let activeTool {
            if activeTool.hasCustomView(for: trimmed) {
                custom = true
                sections = []
            } else {
                sections = activeTool.toolSections(for: trimmed, context: context).filter { !$0.items.isEmpty }
            }
        } else {
            sections = rootSections(rawQuery: query, trimmed: trimmed)
        }
        if custom != customViewActive { customViewActive = custom }

        let ids = items.map(\.id)
        if !userMovedSelection || selectedID.map({ !ids.contains($0) }) ?? true {
            selectedID = ids.first
        }
        onLayoutChange()
    }

    // MARK: - 根搜索

    private func rootSections(rawQuery: String, trimmed: String) -> [LauncherSection] {
        if trimmed.isEmpty {
            return tools.flatMap { $0.rootSections(for: "", context: context) }.filter { !$0.items.isEmpty }
        }

        var ranked = tools.flatMap { $0.rootSections(for: trimmed, context: context) }
        let toolEntries = toolEntryItems(matching: trimmed)
        if !toolEntries.isEmpty {
            ranked.append(LauncherSection(id: "tools", title: "工具", items: toolEntries))
        }
        // 最佳匹配所在的分组排在前面（稳定排序）。
        ranked = ranked.filter { !$0.items.isEmpty }
            .enumerated()
            .sorted { lhs, rhs in
                let l = lhs.element.items.map(\.score).max() ?? 0
                let r = rhs.element.items.map(\.score).max() ?? 0
                return l == r ? lhs.offset < rhs.offset : l > r
            }
            .map(\.element)

        var result: [LauncherSection] = []
        // 「关键词 + 空格」：最上面一行就是「进入工具并带上后面的文字」。
        if let (tool, rest) = Self.keywordPrefix(of: rawQuery, in: tools) {
            result.append(LauncherSection(id: "keyword", title: nil, items: [keywordItem(tool: tool, input: rest)]))
        }
        result += ranked
        // 兜底项永远排在最后。
        let fallbacks = tools.flatMap { $0.fallbackItems(for: trimmed, context: context) }
        if !fallbacks.isEmpty {
            result.append(LauncherSection(id: "fallback", title: "用「\(Self.abbreviated(trimmed))」", items: fallbacks))
        }
        return result
    }

    /// 「书签 github」「sq github」→（书签工具，"github"）。只认工具名和关键词本身，后面必须跟空白。
    static func keywordPrefix(of rawQuery: String, in tools: [LauncherTool]) -> (LauncherTool, String)? {
        let text = rawQuery.drop { $0.isWhitespace }
        guard let space = text.firstIndex(where: \.isWhitespace) else { return nil }
        let head = text[..<space].lowercased()
        let rest = text[space...].trimmingCharacters(in: .whitespacesAndNewlines)
        let tool = tools.first { tool in
            tool.isEnterable && ([tool.name] + tool.keywords).contains { $0.lowercased() == head }
        }
        return tool.map { ($0, rest) }
    }

    private func keywordItem(tool: LauncherTool, input: String) -> LauncherItem {
        LauncherItem(
            id: "keyword:" + tool.id,
            title: input.isEmpty ? "进入\(tool.name)" : "在\(tool.name)中：\(input)",
            subtitle: tool.summary,
            icon: tool.icon,
            score: 1_000,
            perform: {},
            primaryHint: "进入",
            enters: ToolEntry(toolID: tool.id, input: input)
        )
    }

    /// 名称或关键词匹配输入的工具，显示为「工具」分组里的入口。
    private func toolEntryItems(matching query: String) -> [LauncherItem] {
        let tokens = FuzzyMatcher.tokens(of: query)
        guard !tokens.isEmpty else { return [] }
        let exact = query.lowercased()
        return tools.filter(\.isEnterable).compactMap { tool in
            let names = [tool.name] + tool.keywords
            let keys = names.map(TextKeys.init)
            var total = 0.0
            for token in tokens {
                guard let best = keys.compactMap({ FuzzyMatcher.score(token: token, in: $0) }).max() else { return nil }
                total += best
            }
            // 输入正好是工具名或关键词（「sq」「书签」）：排到最前面，这样直接按 Tab 就能进入。
            let isExact = names.contains { $0.lowercased() == exact }
            return LauncherItem(
                id: "tool:" + tool.id,
                title: tool.name,
                subtitle: tool.summary,
                icon: tool.icon,
                score: isExact ? 1_000 : total / Double(tokens.count),
                perform: {},
                primaryHint: "进入",
                enters: ToolEntry(toolID: tool.id)
            )
        }
        .sorted { $0.score > $1.score }
    }

    private static func abbreviated(_ text: String) -> String {
        text.count > 16 ? String(text.prefix(15)) + "…" : text
    }

    private func tool(_ id: String) -> LauncherTool? {
        tools.first { $0.id == id }
    }

    // MARK: - 工具

    func enterTool(_ entry: ToolEntry) {
        guard tool(entry.toolID)?.isEnterable == true else { return }
        batch {
            if activeToolID == nil { savedRootQuery = query }
            actionTarget = nil
            savedBeforeActions = nil
            activeToolID = entry.toolID
            query = entry.input
        }
        userMovedSelection = false
        refresh()
    }

    func exitTool() {
        guard activeToolID != nil else { return }
        batch {
            actionTarget = nil
            savedBeforeActions = nil
            activeToolID = nil
            query = savedRootQuery
        }
        userMovedSelection = false
        refresh()
    }

    // MARK: - 操作列表（⌘K）

    func toggleActions() {
        actionTarget == nil ? showActions() : hideActions()
    }

    func showActions() {
        guard actionTarget == nil, let item = selectedItem else { return }
        let actions = item.actions
        guard !actions.isEmpty else { return }
        actionList = actions
        batch {
            savedBeforeActions = (query, selectedID)
            actionTarget = item
            query = ""
        }
        userMovedSelection = false
        refresh()
    }

    func hideActions() {
        guard actionTarget != nil else { return }
        let saved = savedBeforeActions
        batch {
            actionTarget = nil
            savedBeforeActions = nil
            query = saved?.query ?? ""
        }
        refresh()
        if let id = saved?.selectedID, items.contains(where: { $0.id == id }) {
            selectedID = id
            userMovedSelection = true
            scrollRequest += 1
        }
    }

    private func actionSection(for target: LauncherItem, filter: String) -> LauncherSection {
        let tokens = FuzzyMatcher.tokens(of: filter)
        let actions = actionList.filter { action in
            tokens.allSatisfy { FuzzyMatcher.score(token: $0, in: TextKeys(action.title)) != nil }
        }
        let items = actions.map { action -> LauncherItem in
            var item = LauncherItem(
                id: "action:" + action.id,
                title: action.title,
                icon: .symbol(action.symbol, .gray),
                badge: action.shortcut,
                perform: {},
                primaryHint: "执行"
            )
            switch action.run {
            case let .perform(run):
                item.perform = run
            case let .copy(text):
                item.perform = { [copyText] in copyText(text) }
            case let .enterTool(entry):
                item.enters = entry
            }
            return item
        }
        // 标题不重复写这一行的名字（搜索框左边已经显示了）。
        return LauncherSection(id: "actions", title: "操作", items: items)
    }

    // MARK: - 高度

    var listHeight: CGFloat {
        let headerCount = sections.filter { $0.title != nil }.count
        let rowCount = items.count
        let children = headerCount + rowCount
        guard children > 0 else { return 0 }
        let content = LauncherMetrics.listPadding * 2
            + CGFloat(headerCount) * LauncherMetrics.sectionHeaderHeight
            + CGFloat(rowCount) * LauncherMetrics.rowHeight
            + CGFloat(children - 1) * LauncherMetrics.rowSpacing
        return min(content, LauncherMetrics.maxListHeight)
    }

    /// 结果区有没有内容（结果列表，或者工具自己的界面）。
    var hasContent: Bool { !sections.isEmpty || customViewActive }

    var panelHeight: CGFloat {
        if customViewActive {
            let content = min(max(customContentHeight, 60), LauncherMetrics.maxListHeight)
            return LauncherMetrics.searchBarHeight + 1 + content + LauncherMetrics.footerHeight
        }
        return sections.isEmpty
            ? LauncherMetrics.searchBarHeight
            : LauncherMetrics.searchBarHeight + 1 + listHeight + LauncherMetrics.footerHeight
    }

    // MARK: - 按键对应的操作

    func moveSelection(by delta: Int) {
        let list = items
        guard !list.isEmpty else { return }
        let current = list.firstIndex { $0.id == selectedID } ?? -1
        let next = max(0, min(list.count - 1, current + delta))
        selectedID = list[next].id
        userMovedSelection = true
        scrollRequest += 1
    }

    /// ↩：进入工具，或者收起面板后执行。
    func activate(_ item: LauncherItem? = nil) {
        guard let item = item ?? selectedItem else { return }
        if let entry = item.enters {
            enterTool(entry)
            return
        }
        onDismiss()
        item.perform()
    }

    func activate(index: Int) {
        let list = items
        guard list.indices.contains(index) else { return }
        activate(list[index])
    }

    /// Tab：选中的那一行能进入工具就进入。返回是否进入了。
    @discardableResult
    func enterSelected() -> Bool {
        guard actionTarget == nil, let entry = selectedItem?.enters ?? selectedItem?.tabEntry else { return false }
        enterTool(entry)
        return true
    }

    /// ⌘↩：操作列表打开时，对打开列表的那一行执行。
    func revealSelected() {
        guard let reveal = (actionTarget ?? selectedItem)?.reveal else { return }
        onDismiss()
        reveal()
    }

    @discardableResult
    func copySelected() -> Bool {
        guard let text = (actionTarget ?? selectedItem)?.copyText else { return false }
        copyText(text)
        onDismiss()
        return true
    }

    // MARK: -

    /// 一次改多个属性，只在最后刷新一次（期间 `query` 的 didSet 不刷新）。
    private func batch(_ changes: () -> Void) {
        isBatching = true
        changes()
        isBatching = false
    }
}
