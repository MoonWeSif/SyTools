import AppKit
import SwiftUI
import UniformTypeIdentifiers

// 侧边栏拖放（设计文档第 19 节）。
//
// 侧边栏底层是系统的大纲视图，它按指针在一行里的位置决定落点：
// - 行的上下边缘：插到两行之间。由每一级文件夹列表的 `onInsert` 接收，插入线由系统画（按层级缩进）。
//   只接受拖文件夹（`UTType.syFolderDrag`），书签不参与文件夹排序。
// - 行的中间：放进这个文件夹。由每一行的 `FolderRowDropDelegate` 接收，立即接受，高亮由我们画（很淡）。
//
// 2026-12-09 试过两种做法，模拟测试都通过，真实拖动却不行，已经改回：
// - 不用 `onInsert`、插入线全部自己画：文件夹不移动。
// - 行中间先回答「不放进」、停满 0.3 秒再接受（减少闪烁）：放不进文件夹。系统被拒绝之后，大概不会再拿同一行来问。
//   所以行中间一律立即接受；闪烁靠很淡的高亮和拖动期间固定选中行样式来减轻。

extension BookmarkStore {
    /// `rowID` 是 `id` 本身或它的子孙：拖到这里一律禁止。
    func isFolder(_ rowID: String, within id: String) -> Bool {
        rowID == id || descendantFolderIDs(of: id).contains(rowID)
    }

    /// 把文件夹 `id` 放进 `target` 是否允许并且有变化（本来就在里面不算移动，不把它挪到末尾）。
    func canDropFolder(_ id: String, into target: String) -> Bool {
        guard let dragged = folder(id: id), effectiveParentID(of: dragged) != target else { return false }
        return canMoveFolder(id: id, to: target)
    }
}

/// 侧边栏拖放的公共逻辑：高亮、悬停自动展开、拖动期间稳住选中行的样式、松手后执行。
@MainActor
enum FolderDropTargeting {
    /// 拖着在收起的文件夹上停这么久后自动展开（从开始高亮算起）。
    static let springLoadDelay = 0.7
    /// 这么久没收到任何更新，就清掉残留的高亮（拖到了侧边栏外面、或者拖动被取消）。
    static let highlightTimeout = 1.0

    /// 指针在某个文件夹行的中间：更新高亮，返回给系统的拖放操作（决定光标）。
    static func update(target: String, folderDrag: Bool, store: BookmarkStore, ui: BookmarksUIState,
                       now: Date = Date()) -> DropProposal {
        ui.lastDropUpdate = now
        guard folderDrag else { return show(target, store: store, ui: ui, operation: .move) }
        holdSelectionStyle(ui: ui)
        guard let dragged = ui.draggingFolderID else { return show(nil, store: store, ui: ui, operation: .cancel) }
        if store.isFolder(target, within: dragged) {
            // 拖到自己身上不算错，只是没有变化；拖到自己的子孙里才显示禁止。
            return show(nil, store: store, ui: ui, operation: target == dragged ? .cancel : .forbidden)
        }
        let valid = store.canDropFolder(dragged, into: target)
        return show(valid ? target : nil, store: store, ui: ui, operation: valid ? .move : .cancel)
    }

    private static func show(_ target: String?, store: BookmarkStore, ui: BookmarksUIState,
                             operation: DropOperation) -> DropProposal {
        if ui.folderDropTargetID != target { ui.folderDropTargetID = target }
        if let target {
            watchDrag(ui: ui)
            if !store.childFolders(of: target).isEmpty { springLoad(target, ui: ui) } else { cancelSpringLoad(ui: ui) }
        } else {
            cancelSpringLoad(ui: ui)
        }
        return DropProposal(operation: operation)
    }

    /// 拖文件夹经过侧边栏时，系统会在「插到两行之间」和「拖到某一行上」之间切换，
    /// 选中的那一行跟着在蓝色（有焦点）和灰色之间来回变。拖动期间先让侧边栏交出键盘焦点，
    /// 选中行就固定显示成浅灰的非焦点样式，不再闪；松开鼠标后把焦点还回去（见 `watchDrag`）。
    private static func holdSelectionStyle(ui: BookmarksUIState) {
        guard !ui.dropHoldsFocus, let window = AppServices.shared.windows.bookmarksWindowIfLoaded else { return }
        ui.dropSavedResponder = window.firstResponder
        ui.dropHoldsFocus = true
        window.makeFirstResponder(nil)
        watchDrag(ui: ui)
    }

    private static func releaseSelectionStyle(ui: BookmarksUIState) {
        guard ui.dropHoldsFocus else { return }
        ui.dropHoldsFocus = false
        let saved = ui.dropSavedResponder
        ui.dropSavedResponder = nil
        // 拖动期间焦点没有被别处拿走（仍然是空着的）才还回去。
        if let window = AppServices.shared.windows.bookmarksWindowIfLoaded, let saved,
           window.firstResponder == nil || window.firstResponder === window {
            window.makeFirstResponder(saved)
        }
    }

    /// 拖动期间定时检查：
    /// - 松开了鼠标：拖动已经结束，清掉提示、把焦点还回去；
    /// - 太久没收到更新：清掉残留的高亮。系统不一定会通知「离开」（例如拖到了侧边栏外面），不清的话会一直留着。
    private static func watchDrag(ui: BookmarksUIState) {
        guard ui.dropWatchdog == nil else { return }
        ui.dropWatchdog = Task { @MainActor in
            while ui.folderDropTargetID != nil || ui.dropHoldsFocus, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(0.1))
                if dragEnded(ui: ui) {
                    clear(ui: ui)
                } else if ui.folderDropTargetID != nil, Date().timeIntervalSince(ui.lastDropUpdate) >= highlightTimeout {
                    ui.folderDropTargetID = nil
                    cancelSpringLoad(ui: ui)
                }
            }
            ui.dropWatchdog = nil
        }
    }

    private static func dragEnded(ui: BookmarksUIState) -> Bool {
        #if DEBUG
        // 模拟拖动时没有真的按着鼠标：按超时判断。
        if DebugDragSimulation.active { return Date().timeIntervalSince(ui.lastDropUpdate) >= highlightTimeout }
        #endif
        return NSEvent.pressedMouseButtons & 1 == 0
    }

    /// 拖动结束：清掉高亮和自动展开，把焦点还回去。
    static func clear(ui: BookmarksUIState) {
        ui.folderDropTargetID = nil
        cancelSpringLoad(ui: ui)
        releaseSelectionStyle(ui: ui)
    }

    /// 指针离开某一行：只清掉属于它的高亮，不影响已经移到别处的高亮。
    static func exit(_ rowID: String, ui: BookmarksUIState) {
        if ui.folderDropTargetID == rowID { ui.folderDropTargetID = nil }
        if ui.springLoad?.folderID == rowID { cancelSpringLoad(ui: ui) }
    }

    /// 悬停在收起的、有子文件夹的文件夹上：过一会儿自动展开，方便直接放进更深一层。
    private static func springLoad(_ id: String, ui: BookmarksUIState) {
        guard ui.springLoad?.folderID != id else { return }
        cancelSpringLoad(ui: ui)
        guard !ui.expandedFolders.contains(id) else { return }
        let task = Task { @MainActor in
            try? await Task.sleep(for: .seconds(springLoadDelay))
            guard !Task.isCancelled, ui.folderDropTargetID == id else { return }
            withMotion { _ = ui.expandedFolders.insert(id) }
            ui.springLoad = nil
        }
        ui.springLoad = (id, task)
    }

    private static func cancelSpringLoad(ui: BookmarksUIState) {
        ui.springLoad?.task.cancel()
        ui.springLoad = nil
    }

    /// 在行中间松手：读出拖动的内容后放进这个文件夹。返回是否接受这次放下。
    static func dropInto(_ target: String, info: DropInfo, store: BookmarkStore, ui: BookmarksUIState,
                         undoManager: UndoManager?, didMove: @escaping @MainActor () -> Void) -> Bool {
        let shown = ui.folderDropTargetID == target
        clear(ui: ui)
        let providers = info.itemProviders(for: [.syDragItem])
        guard shown, !providers.isEmpty else { return false }
        Task { @MainActor in
            let items = await loadItems(providers)
            if let folder = items.first(where: { $0.kind == .folder }) {
                guard store.canDropFolder(folder.id, into: target),
                      store.moveFolder(id: folder.id, to: target, undoManager: undoManager)
                else { return }
                // 展开它，让刚放进去的文件夹看得见。
                ui.expandedFolders.insert(target)
                didMove()
            } else if BookmarkDropHandler.drop(items, into: target, store: store, ui: ui, undoManager: undoManager) {
                didMove()
            }
        }
        return true
    }

    /// 在两行之间松手（插入线由系统画）：放到这一级的第 `index` 个位置。
    static func insert(at index: Int, among siblings: [String], parent: String?, providers: [NSItemProvider],
                       store: BookmarkStore, ui: BookmarksUIState, undoManager: UndoManager?) {
        #if DEBUG
        if DebugOptions.logDrops {
            NSLog("SyTools drop: insert index=\(index) parent=\(parent.flatMap { store.folder(id: $0)?.name } ?? "root")")
        }
        #endif
        clear(ui: ui)
        Task { @MainActor in
            guard let folderID = await loadItems(providers).first(where: { $0.kind == .folder })?.id else { return }
            // 插入位置是按移动前的顺序算的：正好是被拖的文件夹自己时，换成它后面那个。
            var before = siblings.indices.contains(index) ? siblings[index] : nil
            if before == folderID { before = siblings.indices.contains(index + 1) ? siblings[index + 1] : nil }
            // 插到自己的子孙中间等情况会被拒绝（返回 false），什么也不发生。
            if store.moveFolder(id: folderID, to: parent, before: before, undoManager: undoManager), let parent {
                ui.expandedFolders.insert(parent)
            }
        }
    }

    private static func loadItems(_ providers: [NSItemProvider]) async -> [SyDragItem] {
        var items: [SyDragItem] = []
        for provider in providers {
            let item: SyDragItem? = await withCheckedContinuation { continuation in
                _ = provider.loadTransferable(type: SyDragItem.self) { result in
                    continuation.resume(returning: try? result.get())
                }
            }
            if let item { items.append(item) }
        }
        return items
    }
}

/// 侧边栏里一个文件夹行的拖放目标：指针在行的中间时「放进这个文件夹」。
struct FolderRowDropDelegate: DropDelegate {
    let node: FolderNode
    let store: BookmarkStore
    let ui: BookmarksUIState
    let undoManager: UndoManager?
    let didMove: @MainActor () -> Void

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.syDragItem])
    }

    func dropEntered(info: DropInfo) {
        _ = dropUpdated(info: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let folderDrag = info.hasItemsConforming(to: [.syFolderDrag])
        let proposal = FolderDropTargeting.update(target: node.id, folderDrag: folderDrag, store: store, ui: ui)
        #if DEBUG
        if DebugOptions.logDrops {
            NSLog("SyTools drop: row=\(node.folder.name) folderDrag=\(folderDrag) → \(proposal.operation)")
        }
        #endif
        return proposal
    }

    func dropExited(info: DropInfo) {
        FolderDropTargeting.exit(node.id, ui: ui)
    }

    func performDrop(info: DropInfo) -> Bool {
        FolderDropTargeting.dropInto(node.id, info: info, store: store, ui: ui, undoManager: undoManager, didMove: didMove)
    }
}

/// 「放进这个文件夹」的整行高亮：特意做得很淡，拖着经过时不显眼。
struct FolderDropHighlight: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(.tint.opacity(0.07))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(.tint.opacity(0.25), lineWidth: 1)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
