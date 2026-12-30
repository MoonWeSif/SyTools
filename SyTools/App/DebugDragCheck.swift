#if DEBUG
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 调试用：正在模拟拖动（没有真的按着鼠标，拖动是否结束改按超时判断）。
@MainActor
enum DebugDragSimulation {
    static var active = false
}

/// 调试用：侧边栏里各文件夹行在窗口里的位置（SwiftUI 全局坐标，左上角为原点）。
@MainActor
enum DebugGeometry {
    static var folderRows: [String: CGRect] = [:]
}

/// 调试用的「拖放信息」：照系统拖放的方式把拖动交给目标视图，不需要真的移动鼠标。
/// 只模拟放下的一方（落点判定、提示、松手执行）；拖起的一方是系统的 `onDrag`，这里直接写好拖动板。
@MainActor
final class DebugDraggingInfo: NSObject, NSDraggingInfo {
    let draggingDestinationWindow: NSWindow?
    let draggingPasteboard: NSPasteboard
    var draggingLocation: NSPoint
    let draggingSequenceNumber = Int.random(in: 10_000...99_999)
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1

    init(window: NSWindow, pasteboard: NSPasteboard) {
        draggingDestinationWindow = window
        draggingPasteboard = pasteboard
        draggingLocation = .zero
    }

    var draggingSourceOperationMask: NSDragOperation { [.move, .copy, .generic] }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { NSApp }
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}

    /// 和系统一样：拖动板上的每一项包成一个拖动项交给调用方（SwiftUI 用它读取拖动的内容）。
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {
        var stop: ObjCBool = false
        let origin = view.map { $0.convert(draggingLocation, from: nil) } ?? draggingLocation
        for (index, item) in (draggingPasteboard.pasteboardItems ?? []).enumerated() {
            let dragging = NSDraggingItem(pasteboardWriter: item)
            dragging.draggingFrame = NSRect(origin: origin, size: NSSize(width: 32, height: 32))
            block(dragging, index, &stop)
            if stop.boolValue { break }
        }
    }
}

/// --drag-check <目录>：按脚本把文件夹 / 书签拖到侧边栏各处，记录系统给的操作、高亮和松手后的结果，并截图。
///
/// 注意：系统对完全相同的指针位置会沿用上一次的判定，界面一刷新就会变成「不接受」。真实拖动时鼠标总在
/// 细微移动，所以这里每次悬停都把指针水平挪一点（否则会测出实际不存在的「过一会儿就不能放」）。
@MainActor
enum DebugDragCheck {
    private static var log: [String] = []

    static func run(output: URL) async {
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let store = AppServices.shared.bookmarks
        let ui = AppServices.shared.ui
        try? await Task.sleep(for: .seconds(2))
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.toolbar != nil }) else {
            NSLog("SyTools drag-check: no bookmarks window")
            return
        }
        ui.sidebarSelection = .all
        ui.expandedFolders = []
        await settle()

        func id(_ name: String) -> String { store.folders.first { $0.name == name }?.id ?? "missing:\(name)" }
        func order(_ parent: String?) -> String { store.childFolders(of: parent).map(\.name).joined(separator: " | ") }
        func parentName(_ name: String) -> String {
            store.folder(id: id(name)).flatMap { store.effectiveParentID(of: $0) }.flatMap { store.folder(id: $0)?.name } ?? "顶层"
        }
        var shot = 0
        func snapshot(_ name: String) {
            shot += 1
            guard let image = AppDelegate.compositedImage(of: window) else { return }
            let url = output.appendingPathComponent(String(format: "%02d-%@.png", shot, name))
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: url)
        }
        record("root before: \(order(nil))")

        // 0. 层级缩进：父文件夹和子文件夹的行内容左边相差多少（插入线「放进并排最前」按它缩进）。
        let importedID = id("已导入2025/4/1")
        ui.expandedFolders.insert(importedID)
        await settle()
        if let child = store.childFolders(of: importedID).first,
           let parentFrame = DebugGeometry.folderRows[importedID], let childFrame = DebugGeometry.folderRows[child.id] {
            record("0 indent: parent minX=\(parentFrame.minX) child minX=\(childFrame.minX) → \(childFrame.minX - parentFrame.minX); row pitch=\(childFrame.minY - parentFrame.minY) content height=\(parentFrame.height)")
        }
        ui.expandedFolders.remove(importedID)
        await settle()

        // 1. 行的上沿（系统插入线）：「学习」拖到「发卡购买」上面 → 排到最前。
        var drag = Drag(window: window, folder: id("学习"), ui: ui)
        await drag.hover(row: id("发卡购买"), fraction: 0.1)
        record("1 top edge of 发卡购买: \(drag.status(ui))")
        snapshot("insertion-line")
        await drag.drop()
        record("1 result: \(order(nil))")

        // 2. 行的中间：「机场」放进「工具」→ 成为子文件夹，「工具」展开。
        drag = Drag(window: window, folder: id("机场"), ui: ui)
        await drag.hover(row: id("工具"), fraction: 0.5)
        record("2 middle of 工具, just arrived: \(drag.status(ui))")
        await drag.hover(row: id("工具"), fraction: 0.5)
        record("2 middle of 工具, after 0.35s: \(drag.status(ui))")
        snapshot("into-highlight")
        await drag.drop()
        record("2 result: 工具 > \(order(id("工具"))) expanded=\(ui.expandedFolders.contains(id("工具")))")

        // 3. 跨层级：「机场」（在「工具」里）拖到「云服务」下沿 → 回到顶层、排在「云服务」后面。
        drag = Drag(window: window, folder: id("机场"), ui: ui)
        await drag.hover(row: id("云服务"), fraction: 0.9)
        record("3 bottom edge of 云服务: \(drag.status(ui))")
        await drag.drop()
        record("3 result: \(order(nil)) | 工具 > \(order(id("工具")))")

        // 4. 禁止：「已导入 2025/4/1」拖到自己的子文件夹中间 → 显示禁止，松手没有变化。
        let imported = id("已导入2025/4/1")
        ui.expandedFolders.insert(imported)
        await settle()
        if let child = store.childFolders(of: imported).first {
            drag = Drag(window: window, folder: imported, ui: ui)
            await drag.hover(row: child.id, fraction: 0.5)
            record("4 middle of own child \(child.name): \(drag.status(ui))")
            await drag.drop()
            record("4 result: \(child.name) parent=\(parentName(child.name))")
            // 拖到自己子文件夹之间：系统会画插入线，但松手不会移动。
            drag = Drag(window: window, folder: imported, ui: ui)
            await drag.hover(row: child.id, fraction: 0.1)
            record("4b top edge of own child: \(drag.status(ui))")
            await drag.drop()
            record("4b result: 已导入 parent=\(parentName("已导入2025/4/1"))")
        }
        ui.expandedFolders.remove(imported)
        await settle()

        // 5. 子文件夹移回顶层末尾：「方便跳转」拖到最后一个顶层文件夹的下沿。
        let panel = id("服务器控制面板")
        ui.expandedFolders.insert(panel)
        await settle()
        if let last = store.childFolders(of: nil).last {
            drag = Drag(window: window, folder: id("方便跳转"), ui: ui)
            await drag.hover(row: last.id, fraction: 0.9)
            record("5 bottom edge of \(last.name): \(drag.status(ui))")
            await drag.drop()
            record("5 result: \(order(nil))")
        }

        // 6. 展开的文件夹下沿：放进去、排在最前（系统插入线缩进一级）。
        store.moveFolder(id: id("方便跳转"), to: panel)
        ui.expandedFolders.insert(panel)
        await settle()
        drag = Drag(window: window, folder: id("前端"), ui: ui)
        await drag.hover(row: panel, fraction: 0.9)
        record("6 bottom edge of expanded 服务器控制面板: \(drag.status(ui))")
        snapshot("first-child-line")
        await drag.drop()
        record("6 result: 服务器控制面板 > \(order(panel))")

        // 7. 悬停自动展开，再放进它的子文件夹。
        let chatGPT = id("ChatGPT")
        ui.expandedFolders.remove(chatGPT)
        await settle()
        if let firstChild = store.childFolders(of: chatGPT).first {
            drag = Drag(window: window, folder: id("学习"), ui: ui)
            var ops: [String] = []
            for _ in 0..<4 {
                await drag.hover(row: chatGPT, fraction: 0.5)
                ops.append("\(drag.lastOperation.rawValue)")
            }
            let expanded = ui.expandedFolders.contains(chatGPT)
            for _ in 0..<3 {
                await drag.hover(row: firstChild.id, fraction: 0.5)
                ops.append("\(drag.lastOperation.rawValue)")
            }
            record("7 spring load ChatGPT: expanded=\(expanded) ops=\(ops.joined(separator: ","))")
            await drag.drop()
            record("7 result: 学习 parent=\(parentName("学习"))")
            store.moveFolder(id: id("学习"), to: nil)
            await settle()
        }

        // 8. 拖到自己身上：没有高亮，松手没有变化。
        let before8 = order(nil)
        drag = Drag(window: window, folder: id("工具"), ui: ui)
        await drag.hover(row: id("工具"), fraction: 0.5)
        record("8 middle of itself: \(drag.status(ui))")
        await drag.drop()
        record("8 unchanged=\(order(nil) == before8)")

        // 9. 书签：行的上沿、中间、下沿都是「放进」，连续停一会儿也稳定。
        if let bookmark = store.bookmarks.first(where: { $0.folderID != id("工具") }) {
            for fraction in [0.05, 0.5, 0.95] {
                drag = Drag(window: window, bookmark: bookmark, ui: ui)
                var ops: [String] = []
                for _ in 0..<5 {
                    await drag.hover(row: id("工具"), fraction: fraction)
                    ops.append("\(drag.lastOperation.rawValue)")
                }
                record("9 bookmark 工具 f=\(fraction): ops=\(ops.joined(separator: ",")) highlight=\(name(ui.folderDropTargetID))")
                await drag.cancel()
            }
            drag = Drag(window: window, bookmark: bookmark, ui: ui)
            await drag.hover(row: id("工具"), fraction: 0.1)
            await drag.drop()
            record("9 result: bookmark folder = \(store.folder(id: store.bookmark(id: bookmark.id)?.folderID)?.name ?? "nil")")
        }

        // 10. 从中间移到边缘（文件夹）：高亮消失、改成插入线，连续停一会儿也稳定。
        drag = Drag(window: window, folder: id("前端"), ui: ui)
        await drag.hover(row: id("云服务"), fraction: 0.5)
        await drag.hover(row: id("云服务"), fraction: 0.5)
        let middle = name(ui.folderDropTargetID)
        var ops10: [String] = []
        for _ in 0..<5 {
            await drag.hover(row: id("云服务"), fraction: 0.08)
            ops10.append("\(drag.lastOperation.rawValue)")
        }
        record("10 middle→edge: middle highlight=\(middle) edge ops=\(ops10.joined(separator: ",")) highlight=\(name(ui.folderDropTargetID))")
        await drag.cancel()

        // 11. 整行从上到下逐点扫一遍：看系统在每个位置给的操作（1=插入，16=放进）。
        drag = Drag(window: window, folder: id("学习"), ui: ui)
        var sweep: [String] = []
        for step in 0...10 {
            await drag.hover(row: id("机场"), fraction: CGFloat(step) / 10)
            sweep.append("\(step)=\(drag.lastOperation.rawValue)")
        }
        record("11 sweep 机场: \(sweep.joined(separator: " "))")
        await drag.cancel()

        // 15. 拖文件夹期间侧边栏交出焦点（稳住选中行样式），拖完还回去。
        do {
            ui.sidebarSelection = .folder(id("工具"))
            await settle()
            var outline: NSView? = window.contentView
            func findOutline(_ v: NSView) -> NSOutlineView? { (v as? NSOutlineView) ?? v.subviews.lazy.compactMap(findOutline).first }
            outline = window.contentView.flatMap(findOutline)
            if let outline { window.makeFirstResponder(outline) }
            let before = window.firstResponder === outline
            var probe = Drag(window: window, folder: id("学习"), ui: ui)
            await probe.hover(row: id("云服务"), fraction: 0.5)
            let during = window.firstResponder === outline
            let held = ui.dropHoldsFocus
            await probe.cancel()
            try? await Task.sleep(for: .seconds(FolderDropTargeting.highlightTimeout + 0.4))
            record("15 focus: outline before=\(before) during=\(during) held=\(held) after=\(window.firstResponder === outline) held after=\(ui.dropHoldsFocus)")
            ui.sidebarSelection = .all
            await settle()
        }

        // 13. 拖着文件夹快速经过一串文件夹（每行中间只停 0.08 秒）：一直是插入线，不出现高亮。
        drag = Drag(window: window, folder: id("学习"), ui: ui)
        var sweepOps: [String] = []
        var highlights = Set<String>()
        for name in ["发卡购买", "服务器控制面板", "工具", "机场", "教程帖-有空折腾", "前端"] {
            for fraction in [0.2, 0.5, 0.8] {
                await drag.hover(row: id(name), fraction: fraction, settle: 0.08)
                sweepOps.append("\(drag.lastOperation.rawValue)")
                if let shown = ui.folderDropTargetID { highlights.insert(DebugDragCheck.name(shown)) }
            }
        }
        record("13 quick pass: ops=\(sweepOps.joined(separator: ",")) highlights=\(highlights.sorted())")
        // 然后在「工具」中间停下：0.3 秒后高亮、可以放进。
        var dwellOps: [String] = []
        for _ in 0..<5 {
            await drag.hover(row: id("工具"), fraction: 0.5, settle: 0.1)
            dwellOps.append("\(drag.lastOperation.rawValue)@\(DebugDragCheck.name(ui.folderDropTargetID))")
        }
        record("13 dwell on 工具: \(dwellOps.joined(separator: " "))")
        // 离开侧边栏（取消）后，高亮自己消失。
        await drag.cancel()
        let afterCancel = DebugDragCheck.name(ui.folderDropTargetID)
        try? await Task.sleep(for: .seconds(1))
        record("13 after cancel: immediately=\(afterCancel) after 1s=\(DebugDragCheck.name(ui.folderDropTargetID))")

        // 14. 在文件夹中间快速松手（没停够）：插到旁边，不放进。
        drag = Drag(window: window, folder: id("学习"), ui: ui)
        await drag.hover(row: id("云服务"), fraction: 0.5, settle: 0.08)
        await drag.drop()
        record("14 quick drop on 云服务: 学习 parent=\(parentName("学习")) root=\(order(nil))")

        // 12. 列表滚动之后：中间仍然是放进，边缘仍然是插入。
        ui.expandedFolders = Set(store.folders.map(\.id))
        await settle()
        if let scroll = drag.sidebarScrollView(near: id("工具")) {
            let origin = scroll.contentView.bounds.origin
            scroll.contentView.scroll(to: NSPoint(x: origin.x, y: origin.y + 120))
            scroll.reflectScrolledClipView(scroll.contentView)
            await settle()
            drag = Drag(window: window, folder: id("学习"), ui: ui)
            await drag.hover(row: id("云服务"), fraction: 0.5)
            await drag.hover(row: id("云服务"), fraction: 0.5)
            let middleStatus = drag.status(ui)
            await drag.hover(row: id("云服务"), fraction: 0.1)
            record("12 scrolled \(origin.y)→\(scroll.contentView.bounds.origin.y): middle \(middleStatus) | edge \(drag.status(ui))")
            await drag.cancel()
            scroll.contentView.scroll(to: origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }

        DebugDragSimulation.active = false
        try? log.joined(separator: "\n").write(to: output.appendingPathComponent("drag-check.log"), atomically: true, encoding: .utf8)
        NSLog("SyTools drag-check finished: \(output.path)")
    }

    private static func record(_ line: String) {
        log.append(line)
        NSLog("SyTools drag-check: \(line)")
    }

    static func name(_ id: String?) -> String {
        guard let id else { return "nil" }
        return AppServices.shared.bookmarks.folder(id: id)?.name ?? id
    }

    static func settle() async {
        try? await Task.sleep(for: .milliseconds(350))
    }

    /// 一次模拟拖动。
    struct Drag {
        let window: NSWindow
        let info: DebugDraggingInfo
        var destination: NSView?
        var lastOperation: NSDragOperation = []
        /// 每次悬停把指针水平挪一点，模拟真实拖动时鼠标的细微移动。
        private var jitter: CGFloat = 0

        init(window: NSWindow, folder id: String, ui: BookmarksUIState) {
            ui.draggingFolderID = id
            let item = NSPasteboardItem()
            item.setData((try? JSONEncoder().encode(SyDragItem.folder(id))) ?? Data(), forType: .init(UTType.syDragItem.identifier))
            item.setData(Data(id.utf8), forType: .init(UTType.syFolderDrag.identifier))
            self.init(window: window, item: item)
        }

        init(window: NSWindow, bookmark: Bookmark, ui: BookmarksUIState) {
            let item = NSPasteboardItem()
            item.setData((try? JSONEncoder().encode(SyDragItem.bookmark(bookmark))) ?? Data(), forType: .init(UTType.syDragItem.identifier))
            item.setString(bookmark.url, forType: .URL)
            self.init(window: window, item: item)
        }

        private init(window: NSWindow, item: NSPasteboardItem) {
            let pasteboard = NSPasteboard(name: .init("SyTools.debugDrag.\(UUID().uuidString)"))
            pasteboard.clearContents()
            pasteboard.writeObjects([item])
            self.window = window
            info = DebugDraggingInfo(window: window, pasteboard: pasteboard)
        }

        /// SwiftUI 全局坐标（左上角原点）换成窗口坐标（左下角原点）。
        private func windowPoint(_ point: CGPoint) -> NSPoint {
            NSPoint(x: point.x, y: (window.contentView?.frame.height ?? 0) - point.y)
        }

        /// 指针放在某个文件夹那一行的 `fraction` 高度处（按大纲视图里整行的高度算，包括行上下的留白）。
        mutating func hover(row id: String, fraction: CGFloat, settle: Double = 0.35) async {
            guard let rect = outlineRowRect(id) else {
                DebugDragCheck.record("   no row for \(DebugDragCheck.name(id))")
                return
            }
            jitter = jitter >= 3 ? 0 : jitter + 0.5
            // 窗口坐标原点在左下：行的上沿是 maxY。
            await hover(windowPoint: NSPoint(x: rect.minX + 60 + jitter, y: rect.maxY - rect.height * fraction), settle: settle)
        }

        /// 大纲视图里这个文件夹那一行（窗口坐标）。用 SwiftUI 报的行位置找到是哪一行。
        func outlineRowRect(_ id: String) -> NSRect? {
            guard let frame = DebugGeometry.folderRows[id] else { return nil }
            let point = windowPoint(CGPoint(x: frame.midX, y: frame.midY))
            var view = window.contentView?.hitTest(point)
            while let current = view, !(current is NSOutlineView) { view = current.superview }
            guard let outline = view as? NSOutlineView else { return nil }
            let row = outline.row(at: outline.convert(point, from: nil))
            return row >= 0 ? outline.convert(outline.rect(ofRow: row), to: nil) : nil
        }

        mutating func hover(windowPoint: NSPoint, settle: Double = 0.35) async {
            info.draggingLocation = windowPoint
            DebugDragSimulation.active = true
            let target = Self.dragDestination(in: window, at: windowPoint, types: info.draggingPasteboard.types ?? [])
            if target !== destination {
                if let destination { Self.call(destination, "draggingExited:", info) }
                destination = target
                lastOperation = target.map { NSDragOperation(rawValue: Self.call($0, "draggingEntered:", info)) } ?? []
            } else if let target {
                lastOperation = NSDragOperation(rawValue: Self.call(target, "draggingUpdated:", info))
            }
            try? await Task.sleep(for: .seconds(settle))
        }

        mutating func drop() async {
            guard let destination else { return }
            // 系统在松手前会再发一次 draggingUpdated（指针也会有细微移动）。
            info.draggingLocation.x += 0.25
            lastOperation = NSDragOperation(rawValue: Self.call(destination, "draggingUpdated:", info))
            let prepared = Self.call(destination, "prepareForDragOperation:", info) != 0
            let performed = prepared && Self.call(destination, "performDragOperation:", info) != 0
            Self.call(destination, "concludeDragOperation:", info)
            self.destination = nil
            DebugDragCheck.record("   drop performed=\(performed) operation=\(lastOperation.rawValue)")
            await DebugDragCheck.settle()
        }

        mutating func cancel() async {
            if let destination { Self.call(destination, "draggingExited:", info) }
            destination = nil
            await DebugDragCheck.settle()
        }

        func status(_ ui: BookmarksUIState) -> String {
            "operation=\(lastOperation.rawValue) (\(Self.describe(lastOperation))) highlight=\(DebugDragCheck.name(ui.folderDropTargetID))"
        }

        func sidebarScrollView(near rowID: String) -> NSScrollView? {
            guard let frame = DebugGeometry.folderRows[rowID] else { return nil }
            var view = window.contentView?.hitTest(windowPoint(CGPoint(x: frame.midX, y: frame.midY)))
            while let current = view {
                if let scroll = current as? NSScrollView { return scroll }
                view = current.superview
            }
            return nil
        }

        private static func describe(_ operation: NSDragOperation) -> String {
            if operation.isEmpty { return "none" }
            if operation.contains(.move) { return "move" }
            if operation.contains(.copy) { return "copy" }
            return "\(operation.rawValue)"
        }

        /// 系统找拖放目标的方式：指针下最深的、登记了拖动板里某种类型的视图。
        private static func dragDestination(in window: NSWindow, at point: NSPoint, types: [NSPasteboard.PasteboardType]) -> NSView? {
            var view = window.contentView?.hitTest(point)
            while let current = view {
                if !Set(current.registeredDraggedTypes).isDisjoint(with: types) { return current }
                view = current.superview
            }
            return nil
        }

        /// 调用 NSDraggingDestination 的方法（SwiftUI 的视图不一定在 Swift 里声明了遵循这个协议）。
        @discardableResult
        private static func call(_ view: NSView, _ selectorName: String, _ info: DebugDraggingInfo) -> UInt {
            let selector = NSSelectorFromString(selectorName)
            guard view.responds(to: selector), let method = view.method(for: selector) else { return 0 }
            switch selectorName {
            case "draggingExited:", "concludeDragOperation:":
                typealias Function = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
                unsafeBitCast(method, to: Function.self)(view, selector, info)
                return 0
            case "prepareForDragOperation:", "performDragOperation:":
                typealias Function = @convention(c) (AnyObject, Selector, AnyObject?) -> ObjCBool
                return unsafeBitCast(method, to: Function.self)(view, selector, info).boolValue ? 1 : 0
            default:
                typealias Function = @convention(c) (AnyObject, Selector, AnyObject?) -> UInt
                return unsafeBitCast(method, to: Function.self)(view, selector, info)
            }
        }
    }
}
#endif
