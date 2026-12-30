#if DEBUG
import AppKit
import Carbon.HIToolbox

/// --esc-check：在真的书签窗口、翻译窗口里模拟按 Esc，逐层检查（列表、搜索框、检查器、改名、外观弹窗、
/// 输入法组字、按住不放、⌥Esc），再检查翻译窗口关了再开会接着翻。结果打到日志（PASS / FAIL）。
/// 配合 --no-focus 使用：窗口不会成为前台，焦点检查靠窗口自己的第一响应者。
@MainActor
enum DebugEscapeCheck {
    private static var failures = 0

    static func run(_ services: AppServices) async {
        let ui = services.ui
        let windows = services.windows

        await pause(1.5)
        windows.showBookmarks()
        await pause(1.5)
        guard let bookmarks = windows.bookmarksWindowIfLoaded else {
            log("FAIL 没有书签窗口")
            return
        }
        log("开始：\(describe(bookmarks)) 子窗口=\(bookmarks.childWindows?.map { String(describing: type(of: $0)) } ?? [])")

        // 1. 焦点在列表：直接关窗。
        ui.listFocusRequest = UUID()
        await pause()
        log("列表有焦点=\(ui.listHasFocus) \(describe(bookmarks))")
        press(bookmarks)
        await pause()
        check("1 列表 → 关窗", !bookmarks.isVisible)

        // 2. 搜索框有字：先清空，不关；再按才关。
        windows.showBookmarks()
        await pause(1)
        ui.searchFocusRequest = UUID()
        await pause(0.8)
        if let field = bookmarks.firstResponder as? NSTextView, field.isFieldEditor {
            field.insertText("git", replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        await pause()
        log("搜索：文字=\(ui.searchText) \(describe(bookmarks))")
        press(bookmarks)
        await pause()
        check("2a 搜索框有字 → 清空，不关窗", bookmarks.isVisible && ui.searchText.isEmpty)
        log("清空后：\(describe(bookmarks))")
        press(bookmarks)
        await pause()
        check("2b 搜索框空 → 关窗", !bookmarks.isVisible)

        // 3. 检查器里的标题：先退出输入框（内容保存）并回到列表；再按才关。
        windows.showBookmarks()
        await pause(1)
        let first = BookmarkListing(store: services.bookmarks, ui: ui).bookmarks.first
        if let first { ui.selection = [first.id] }
        ui.showInspector = true
        await pause(0.5)
        ui.inspectorFocusRequest = UUID()
        await pause(0.8)
        let inspectorField = bookmarks.firstResponder as? NSTextView
        log("检查器：在输入=\(inspectorField?.isEditable == true) \(describe(bookmarks))")
        // 在标题末尾打几个字，按 Esc 后应该已经存进书签。
        inspectorField?.moveToEndOfDocument(nil)
        inspectorField?.insertText(" ESC", replacementRange: NSRange(location: NSNotFound, length: 0))
        await pause(0.3)
        press(bookmarks)
        await pause(0.8)
        check("3a 检查器输入框 → 退出输入框，不关窗", bookmarks.isVisible && !(bookmarks.firstResponder is NSTextView))
        let saved = first.flatMap { services.bookmarks.bookmark(id: $0.id)?.title }
        check("3a' 改的标题已经保存", saved?.hasSuffix(" ESC") == true)
        log("保存的标题：\(saved ?? "nil")")
        log("退出后：列表有焦点=\(ui.listHasFocus) \(describe(bookmarks))")
        press(bookmarks)
        await pause()
        check("3b 再按 → 关窗", !bookmarks.isVisible)

        // 4. 正在给文件夹改名：取消改名，不关窗。
        windows.showBookmarks()
        await pause(1)
        let folder = services.bookmarks.flattenedFolders().first?.folder
        ui.renamingFolderID = folder?.id
        await pause()
        log("改名：\(describe(bookmarks))")
        press(bookmarks)
        await pause()
        check("4 改名 → 取消改名，不关窗", bookmarks.isVisible && ui.renamingFolderID == nil)

        // 5. 外观弹窗开着：关弹窗，不关窗。
        ui.appearanceEditingFolderID = folder?.id
        await pause(1)
        log("外观弹窗：子窗口=\(bookmarks.childWindows?.filter(\.isVisible).count ?? 0) \(describe(bookmarks))")
        press(bookmarks)
        await pause(1)
        check("5 外观弹窗 → 关弹窗，不关窗", bookmarks.isVisible && ui.appearanceEditingFolderID == nil)
        log("弹窗关后：子窗口=\(bookmarks.childWindows?.filter(\.isVisible).count ?? 0)")

        // 6. 输入法正在组字：不关窗（Esc 归输入法）。
        ui.searchFocusRequest = UUID()
        await pause(0.8)
        if let field = bookmarks.firstResponder as? NSTextView {
            field.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            log("组字：hasMarkedText=\(field.hasMarkedText())")
            press(bookmarks)
            await pause()
            check("6 输入法组字 → 不关窗", bookmarks.isVisible)
            field.unmarkText()
            field.string = ""
        } else {
            log("FAIL 6 搜索框没拿到焦点：\(describe(bookmarks))")
            failures += 1
        }

        // 7. 按住 Esc 的自动重复、⌥Esc：都不关窗；松开后再按一下才关。
        ui.listFocusRequest = UUID()
        await pause()
        press(bookmarks, isRepeat: true)
        await pause(0.3)
        check("7a 自动重复 → 不关窗", bookmarks.isVisible)
        press(bookmarks, modifiers: .option)
        await pause(0.3)
        check("7b ⌥Esc → 不关窗", bookmarks.isVisible)
        log("按一下之前：\(describe(bookmarks))")
        press(bookmarks)
        await pause()
        check("7c 再按一下 → 关窗", !bookmarks.isVisible)

        // 8. 翻译窗口：原文框有焦点也直接关；打完字没等翻译就关，再打开会接着翻。
        let translate = services.translate.window
        services.translate.openWindow(text: "hello world")
        await pause(1.5)
        guard let window = translate.windowIfLoaded else {
            log("FAIL 没有翻译窗口")
            return
        }
        log("翻译窗口：完成=\(translate.model.isComplete) \(describe(window))")
        translate.model.input = "esc closes the translate window"
        press(window)
        await pause()
        check("8a 翻译窗口 → 直接关窗", !window.isVisible)
        log("关窗后：完成=\(translate.model.isComplete) 结果=\(translate.model.results.map(\.state))")
        services.translate.openWindow()
        await pause(2)
        check("8b 重新打开 → 接着翻完", translate.model.isComplete && translate.model.bestResult?.contains("esc closes") == true)
        log("译文：\(translate.model.bestResult ?? "nil")")

        if let editor = window.firstResponder as? NSTextView {
            editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            press(window)
            await pause()
            check("8c 翻译窗口里输入法组字 → 不关窗", window.isVisible)
            editor.unmarkText()
        } else {
            log("8c 跳过：原文框没拿到焦点（\(describe(window))）")
        }
        press(window)
        await pause()
        check("8d 再按 → 关窗", !window.isVisible)

        log("结束：\(failures == 0 ? "全部通过" : "\(failures) 项没通过")")
    }

    private static func press(_ window: NSWindow, isRepeat: Bool = false, modifiers: NSEvent.ModifierFlags = []) {
        guard let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: isRepeat, keyCode: UInt16(kVK_Escape)
        ) else { return }
        window.sendEvent(event)
    }

    private static func describe(_ window: NSWindow) -> String {
        let responder = window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        return "visible=\(window.isVisible) 第一响应者=\(responder)"
    }

    private static func check(_ name: String, _ passed: Bool) {
        if !passed { failures += 1 }
        log("\(passed ? "PASS" : "FAIL") \(name)")
    }

    private static func log(_ message: String) {
        NSLog("SyTools esc-check: \(message)")
    }

    private static func pause(_ seconds: Double = 0.5) async {
        try? await Task.sleep(for: .seconds(seconds))
    }
}
#endif
