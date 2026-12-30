import SwiftUI

/// 侧边栏：上面是固定的资料库入口，下面是文件夹树。
/// 图标默认跟随系统强调色（HIG Sidebars）；固定颜色只有星标的黄色和用户给文件夹设的颜色。
struct BookmarkSidebar: View {
    @Environment(BookmarkStore.self) private var store
    @Environment(BookmarksUIState.self) private var ui
    @Environment(\.undoManager) private var undoManager
    @AppStorage(SettingsKey.sidebarShowsCounts) private var showsCounts = true

    var body: some View {
        @Bindable var ui = ui
        List(selection: $ui.sidebarSelection) {
            Section("资料库") {
                LibraryRow(item: .all, title: "全部书签", symbol: "books.vertical", count: showsCounts ? store.bookmarks.count : nil)
                LibraryRow(item: .starred, title: "星标", symbol: "star.fill", tint: .yellow,
                           count: showsCounts ? store.starredBookmarks.count : nil)
                LibraryRow(item: .recent, title: "最近添加", symbol: "clock")
                LibraryRow(item: .frequent, title: "常用", symbol: "flame")
                LibraryRow(item: .unfiled, title: "未归类", symbol: "tray", count: showsCounts ? store.unfiledBookmarks.count : nil)
            }

            Section {
                FolderOutline(parentID: nil, nodes: store.folderTree(), showsCounts: showsCounts)
            } header: {
                FolderSectionHeader()
            }
        }
        .listStyle(.sidebar)
        // safeAreaBar：列表滚到底部栏下面时，系统会加上滚动边缘效果，不会和文字叠在一起。
        .safeAreaBar(edge: .bottom, spacing: 0) {
            HStack {
                Button {
                    ui.createFolder(in: store, undoManager: undoManager)
                } label: {
                    Label("新建文件夹", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("在当前文件夹中新建文件夹（⇧⌘N）")
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }
}

/// 资料库里的一项。「星标」和「未归类」同时是拖放目标：拖到星标上加星标，拖到未归类上移出文件夹。
private struct LibraryRow: View {
    let item: SidebarItem
    let title: String
    let symbol: String
    var tint: Color?
    var count: Int?

    @Environment(BookmarkStore.self) private var store
    @Environment(BookmarksUIState.self) private var ui
    @Environment(\.undoManager) private var undoManager
    @State private var isTargeted = false
    /// 放下成功时图标轻弹一下，确认拖放生效。
    @State private var dropBounce = 0

    var body: some View {
        Label {
            SidebarTitle(title: title, count: count)
        } icon: {
            icon.symbolEffect(.bounce, value: dropBounce)
        }
        .tag(item)
        .modifier(DropTarget(item: item, isTargeted: $isTargeted, dropBounce: $dropBounce))
    }

    @ViewBuilder
    private var icon: some View {
        if let tint {
            Image(systemName: symbol).foregroundStyle(tint)
        } else {
            Image(systemName: symbol)
                .symbolVariant(isTargeted ? .fill : .none)
        }
    }

    private struct DropTarget: ViewModifier {
        let item: SidebarItem
        @Binding var isTargeted: Bool
        @Binding var dropBounce: Int
        @Environment(BookmarkStore.self) private var store
        @Environment(BookmarksUIState.self) private var ui
        @Environment(\.undoManager) private var undoManager

        func body(content: Content) -> some View {
            switch item {
            case .starred:
                content.dropDestination(for: SyDragItem.self) { items, _ in
                    let ids = BookmarkDropHandler.bookmarkIDs(in: items, ui: ui)
                    guard !ids.isEmpty else { return false }
                    store.setStarred(ids, true, undoManager: undoManager)
                    BookmarkDropHandler.confirmDrop(&dropBounce)
                    return true
                } isTargeted: { isTargeted = $0 }
            case .unfiled:
                content.dropDestination(for: SyDragItem.self) { items, _ in
                    let moved = BookmarkDropHandler.drop(items, into: nil, store: store, ui: ui, undoManager: undoManager)
                    if moved { BookmarkDropHandler.confirmDrop(&dropBounce) }
                    return moved
                } isTargeted: { isTargeted = $0 }
            default:
                content
            }
        }
    }
}

private struct FolderOutline: View {
    /// 这一级的父文件夹（nil 为顶层）。
    let parentID: String?
    let nodes: [FolderNode]
    let showsCounts: Bool
    @Environment(BookmarkStore.self) private var store
    @Environment(BookmarksUIState.self) private var ui
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        ForEach(nodes) { node in
            if node.children.isEmpty {
                FolderRow(node: node, showsCounts: showsCounts)
                    .tag(SidebarItem.folder(node.id))
            } else {
                DisclosureGroup(isExpanded: expansion(for: node.id)) {
                    FolderOutline(parentID: node.id, nodes: node.children, showsCounts: showsCounts)
                } label: {
                    FolderRow(node: node, showsCounts: showsCounts)
                        .tag(SidebarItem.folder(node.id))
                }
            }
        }
        // 两行之间的插入由系统处理，插入线也由系统画（见 FolderDragAndDrop.swift）。
        .onInsert(of: [.syFolderDrag]) { index, providers in
            FolderDropTargeting.insert(at: index, among: nodes.map(\.id), parent: parentID, providers: providers,
                                       store: store, ui: ui, undoManager: undoManager)
        }
    }

    private func expansion(for id: String) -> Binding<Bool> {
        Binding(
            get: { ui.expandedFolders.contains(id) },
            set: { expanded in
                if expanded {
                    ui.expandedFolders.insert(id)
                } else {
                    ui.expandedFolders.remove(id)
                }
            }
        )
    }
}

/// 「文件夹」标题，右键可以按名称重新排列。
/// （系统不会把拖放交给列表的分区标题，所以这里不是拖放目标；移到顶层用顶层两行之间的插入线。）
private struct FolderSectionHeader: View {
    @Environment(BookmarkStore.self) private var store
    @Environment(BookmarksUIState.self) private var ui
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        Text("文件夹")
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .contextMenu {
                Button("新建文件夹") {
                    ui.createFolder(in: store, undoManager: undoManager)
                }
                Button("按名称排列") {
                    store.sortAllFoldersByName(undoManager: undoManager)
                }
                .disabled(store.folders.count < 2)
            }
    }
}

private struct FolderRow: View {
    let node: FolderNode
    let showsCounts: Bool
    @Environment(BookmarkStore.self) private var store
    @Environment(BookmarksUIState.self) private var ui
    @Environment(\.undoManager) private var undoManager
    @State private var draftName = ""
    @State private var dropBounce = 0
    @FocusState private var nameFocused: Bool

    /// 正拖着东西停在这一行中间（松手就放进这个文件夹）。
    private var isDropTarget: Bool { ui.folderDropTargetID == node.id }

    var body: some View {
        Group {
            if ui.renamingFolderID == node.id {
                HStack(spacing: 6) {
                    FolderIcon(folder: node.folder)
                    TextField("文件夹名称", text: $draftName)
                        .textFieldStyle(.plain)
                        .focused($nameFocused)
                        .onSubmit(commitRename)
                        .onExitCommand { ui.renamingFolderID = nil }
                }
                .onAppear {
                    draftName = node.folder.name
                    DispatchQueue.main.async { nameFocused = true }
                }
                .onChange(of: nameFocused) { _, focused in
                    if !focused { commitRename() }
                }
            } else {
                Label {
                    SidebarTitle(title: node.folder.name, count: showsCounts ? store.bookmarkCount(inFolder: node.id) : nil)
                } icon: {
                    // 拖放时图标不变实心：变化尽量少，拖着经过时不显眼。
                    FolderIcon(folder: node.folder)
                        .symbolEffect(.bounce, value: dropBounce)
                }
            }
        }
        // 拉满整行宽度，「放进」的高亮才是整行（数量隐藏时名字很短）。
        // 不加 contentShape：让整行都成为 SwiftUI 的点击区域会和列表自己的单击选择抢事件。
        .frame(maxWidth: .infinity, alignment: .leading)
        #if DEBUG
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { DebugGeometry.folderRows[node.id] = $0 }
        #endif
        .background {
            if isDropTarget {
                FolderDropHighlight().padding(.horizontal, -6).padding(.vertical, -2)
                    .transition(.opacity)
            }
        }
        .animation(Motion.animation(Motion.quick), value: isDropTarget)
        // 用 `.draggable` 而不是 `onDrag`：列表里的 `onDrag` 会吃掉第一次单击，要点两次才选中。
        .draggable(folderDragPayload()) {
            Label {
                Text(node.folder.name)
            } icon: {
                FolderIcon(folder: node.folder)
            }
        }
        .onDrop(of: [.syDragItem], delegate: FolderRowDropDelegate(
            node: node, store: store, ui: ui, undoManager: undoManager,
            didMove: { BookmarkDropHandler.confirmDrop(&dropBounce) }
        ))
        .popover(isPresented: appearanceEditing, arrowEdge: .trailing) {
            FolderAppearancePicker(folderID: node.id)
        }
        .contextMenu {
            let contents = store.bookmarks(for: .folder(node.id))
            Button("在浏览器中全部打开（\(contents.count)）") {
                BookmarkActions.open(contents, store: store)
            }
            .disabled(contents.isEmpty)

            Divider()

            Button("新建子文件夹") {
                ui.createFolder(in: store, parentID: node.id, undoManager: undoManager)
            }
            Button("重命名") {
                ui.renamingFolderID = node.id
            }
            Button("图标与颜色…") {
                ui.appearanceEditingFolderID = node.id
            }

            Divider()

            let parent = store.effectiveParentID(of: node.folder)
            let siblings = store.childFolders(of: parent).map(\.id)
            Button("上移") {
                store.moveFolderWithinSiblings(id: node.id, by: -1, undoManager: undoManager)
            }
            .disabled(siblings.first == node.id)
            Button("下移") {
                store.moveFolderWithinSiblings(id: node.id, by: 1, undoManager: undoManager)
            }
            .disabled(siblings.last == node.id)
            Button("移到顶层") {
                store.moveFolder(id: node.id, to: nil, undoManager: undoManager)
            }
            .disabled(parent == nil)

            Divider()

            Button("删除文件夹…", role: .destructive) {
                ui.folderPendingDeletion = node.folder
            }
        }
    }

    /// 拖动开始时系统才取拖动内容（`draggable` 的参数是延迟求值的）：顺便记下正在拖的文件夹，
    /// 悬停时用来判断能不能放。
    private func folderDragPayload() -> SyDragItem {
        #if DEBUG
        if DebugOptions.logDrops { NSLog("SyTools drop: drag started for \(node.folder.name)") }
        #endif
        ui.draggingFolderID = node.id
        return .folder(node.id)
    }

    private var appearanceEditing: Binding<Bool> {
        Binding(
            get: { ui.appearanceEditingFolderID == node.id },
            set: { if !$0, ui.appearanceEditingFolderID == node.id { ui.appearanceEditingFolderID = nil } }
        )
    }

    private func commitRename() {
        guard ui.renamingFolderID == node.id else { return }
        store.renameFolder(id: node.id, to: draftName, undoManager: undoManager)
        ui.renamingFolderID = nil
    }
}

/// 侧边栏一行的标题和右侧的书签数量。
/// 不用 `.badge`：它不支持内容过渡；这里数量变化时数字滚动（修改本身带动画时）。
private struct SidebarTitle: View {
    let title: String
    let count: Int?

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .lineLimit(1)
            if let count {
                Spacer(minLength: 4)
                // 数量为 0 时透明而不是移除：列表单元格里新插入的视图不会播放动画，0 变 1 时也要能滚动淡入。
                Text(String(count))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText(value: Double(count)))
                    .opacity(count > 0 ? 1 : 0)
                    .accessibilityHidden(count == 0)
            }
        }
    }
}

enum BookmarkDropHandler {
    /// 放下成功：让目标行的图标轻弹一下（减弱动态效果时不弹）。
    static func confirmDrop(_ trigger: inout Int) {
        if !Motion.reduceMotion { trigger += 1 }
    }

    /// 拖动的书签如果属于当前多选，就算作整个选区。
    static func bookmarkIDs(in items: [SyDragItem], ui: BookmarksUIState) -> Set<String> {
        let ids = Set(items.filter { $0.kind == .bookmark }.map(\.id))
        if !ids.isEmpty, ids.isSubset(of: ui.selection) { return ui.selection }
        return ids
    }

    /// 处理拖到文件夹上的内容。
    @discardableResult
    static func drop(
        _ items: [SyDragItem],
        into folderID: String?,
        store: BookmarkStore,
        ui: BookmarksUIState,
        undoManager: UndoManager?
    ) -> Bool {
        let bookmarkIDs = bookmarkIDs(in: items, ui: ui)
        var changed = false
        if !bookmarkIDs.isEmpty {
            store.moveBookmarks(bookmarkIDs, to: folderID, undoManager: undoManager)
            RecentFolders.note(folderID)
            changed = true
        }
        for item in items where item.kind == .folder {
            changed = store.moveFolder(id: item.id, to: folderID, undoManager: undoManager) || changed
        }
        return changed
    }
}
