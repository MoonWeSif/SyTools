#if DEBUG
import AppKit

/// Markdown 编辑、图片转 PDF 两个窗口的截图检查。
enum DebugPDFMaker {
    /// --maker-popover：表格大小、版式的弹出框一开始就打开。
    static let opensPopovers = ProcessInfo.processInfo.arguments.contains("--maker-popover")

    /// caret：把光标放到这段文字第一次出现的地方。size：窗口内容大小「宽x高」。
    static func showMarkdown(_ path: String, services: AppServices, caret: String?, size: String?) {
        let controller = services.markdownEditor
        if path.isEmpty {
            controller.show()
        } else if let text = try? String(contentsOfFile: path, encoding: .utf8) {
            controller.show(text: text, base: URL(fileURLWithPath: path).deletingLastPathComponent())
        }
        resize(controller.windowIfLoaded, size)
        if let caret {
            let range = (controller.model.text as NSString).range(of: caret)
            if range.location != NSNotFound {
                controller.model.textView.setSelectedRange(range)
                controller.model.textView.scrollRangeToVisible(range)
            }
        }
    }

    /// spec：「纸张,每页,边距,画质,页码」里要改的几项，例如 paper=a4,perPage=4,numbers。
    static func showImages(_ paths: String, services: AppServices, spec: String?, crops: Bool, size: String?) {
        let controller = services.imagePDF
        for part in (spec ?? "").split(separator: ",").map(String.init) {
            let pair = part.split(separator: "=").map(String.init)
            switch pair[0] {
            case "paper": controller.model.settings.paper = .init(rawValue: pair[1]) ?? .a4
            case "perPage": controller.model.settings.perPage = Int(pair[1]) ?? 1
            case "margin": controller.model.settings.margin = .init(rawValue: pair[1]) ?? .narrow
            case "quality": controller.model.settings.quality = .init(rawValue: pair[1]) ?? .standard
            case "numbers": controller.model.settings.pageNumbers = true
            case "fills": controller.model.settings.fills = true
            default: break
            }
        }
        controller.show(paths.split(separator: "|").map { URL(fileURLWithPath: String($0)) })
        resize(controller.windowIfLoaded, size)
        if crops { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { controller.model.beginCropping(controller.model.images.first?.id) } }
    }

    // MARK: - 行为检查

    private static func log(_ message: String) { NSLog("SyTools maker-check: \(message.replacingOccurrences(of: "\n", with: "⏎"))") }
    private static func check(_ name: String, _ passed: Bool, _ detail: String = "") { log("\(passed ? "PASS" : "FAIL") \(name)\(passed ? "" : " \(detail)")") }
    private static func pause(_ seconds: Double) async {
        // 顺便投递一个事件：系统按事件给撤销分组，真实按键每次都有，模拟的没有。
        if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
            NSApp.postEvent(event, atStart: false)
        }
        try? await Task.sleep(for: .seconds(seconds))
    }

    private static func press(_ window: NSWindow, _ key: Int, _ characters: String, _ flags: NSEvent.ModifierFlags = .command) -> Bool {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                           isARepeat: false, keyCode: UInt16(key)) else { return false }
        return window.performKeyEquivalent(with: event)
    }

    private static func picture(_ color: NSColor, _ size: NSSize = NSSize(width: 300, height: 200)) -> Data {
        let image = NSImage(size: size, flipped: false) { color.setFill(); $0.fill(); return true }
        return image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:]) ?? Data()
    }

    /// 剪贴板用调试专用的那个（SYTOOLS_DRY_OPEN=1），不碰用户的。
    static func check(_ services: AppServices) async {
        guard ProcessInfo.processInfo.environment["SYTOOLS_DRY_OPEN"] == "1" else { log("要设 SYTOOLS_DRY_OPEN=1"); return }
        let clipboard = BookmarkActions.pasteboard
        func copy(_ text: String) { clipboard.clearContents(); clipboard.setString(text, forType: .string) }
        func copy(_ colors: [NSColor]) {
            clipboard.clearContents()
            clipboard.writeObjects(colors.map { let item = NSPasteboardItem(); item.setData(picture($0), forType: .png); return item })
        }
        await pause(1)

        // 1. 格式转换窗口里 ⌘V 文字：打开 Markdown 编辑。
        services.convert.show()
        await pause(0.5)
        copy("```markdown\n# 标题\n\n正文**“加粗”**内容\n```")
        guard let convertWindow = services.convert.windowIfLoaded else { log("FAIL 没有格式转换窗口"); return }
        check("1a 格式转换窗口接住 ⌘V", press(convertWindow, 9, "v"))
        await pause(2.5)
        let editor = services.markdownEditor.model, view = editor.textView
        guard let window = services.markdownEditor.windowIfLoaded else { log("FAIL 没有打开 Markdown 编辑"); return }
        check("1b 文字带过来，外层代码框去掉", editor.text == "# 标题\n\n正文**“加粗”**内容", editor.text)
        check("1c 预览排好了", editor.preview?.pageCount == 1)
        window.makeFirstResponder(view)

        // 2. 输入法组字时不排版、不着色、不改动；上屏后正常。
        view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
        view.insertNewline(nil)
        view.insertText("- 一", replacementRange: NSRange(location: NSNotFound, length: 0))
        view.insertNewline(nil)
        view.setMarkedText("er", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        check("2a 组字时原文不变", editor.text.hasSuffix("- 一\n- "), editor.text)
        check("2b 组字时 ⌘B 不动", { _ = press(window, 11, "b"); return view.hasMarkedText() }())
        view.insertText("二", replacementRange: NSRange(location: NSNotFound, length: 0))
        check("2c 上屏后接着写", editor.text.hasSuffix("- 一\n- 二"), editor.text)

        // 3. 快捷键和撤销。
        view.setSelectedRange((view.string as NSString).range(of: "二"))
        await pause(0.05)
        check("3a ⌘B 加粗", press(window, 11, "b") && editor.text.hasSuffix("- **二**"), editor.text)
        await pause(0.05)
        check("3b ⌘Z 撤销", press(window, 6, "z") && editor.text.hasSuffix("- 二"), editor.text)
        check("3c ⇧⌘Z 重做", press(window, 6, "z", [.command, .shift]) && editor.text.hasSuffix("- **二**"), editor.text)
        copy([.systemRed])
        await pause(0.05)
        let before = editor.text
        view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
        view.paste(nil)
        check("3d 粘贴图片插入引用", editor.text.contains("](图片-1.png)"), editor.text)
        await pause(1.5)
        check("3e 图片找得到", editor.missingImages.isEmpty && editor.preview != nil, "\(editor.missingImages)")
        _ = press(window, 6, "z")
        check("3f 撤销粘贴的图片", editor.text == before, editor.text)

        // 4. 连着打字：预览更新时不丢滚动位置，也不会空一下。
        copy((1...30).map { "## 第 \($0) 节\n\n" + String(repeating: "这是一段用来占地方的文字。", count: 30) }.joined(separator: "\n\n"))
        editor.followsCaret = false
        editor.newDraft()
        view.paste(nil)
        await pause(2.5)
        if let container = find(LivePDFContainer.self, in: window.contentView) {
            let top = { () -> CGFloat in
                guard let content = container.visibleView.documentView, let clip = content.enclosingScrollView?.contentView else { return -1 }
                return clip.isFlipped ? clip.bounds.minY : content.frame.height - clip.bounds.maxY
            }
            if let page = container.visibleView.document?.page(at: 3) { container.visibleView.go(to: page) }
            await pause(0.3)
            let old = top(), oldURL = editor.preview?.url
            var blank = 0
            view.setSelectedRange(NSRange(location: 8, length: 0))
            for character in ["甲", "乙", "丙"] {
                view.insertText(character, replacementRange: NSRange(location: NSNotFound, length: 0))
                for _ in 0..<12 { await pause(0.1); if container.visibleView.document == nil || container.visibleView.isHidden { blank += 1 } }
            }
            await pause(0.5)
            check("4a 预览更新了", editor.preview?.url != oldURL)
            check("4b 滚动位置没变", abs(top() - old) < 2, "\(old) → \(top())")
            check("4c 更新时没有空白", blank == 0, "\(blank) 次")
            // 跟随光标：移到最后，预览滚到最后几页。
            editor.followsCaret = true
            view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
            await pause(0.5)
            check("4d 跟随光标", top() > old + 1000, "\(top())")
        } else { log("FAIL 找不到预览") }

        // 5. 草稿：旧的留在「最近的草稿」里。
        check("5 旧草稿还在", editor.otherDrafts.contains { $0.title == "标题" }, "\(editor.store.drafts.map(\.title))")

        // Esc 一层层退：查找栏 → 编辑区 → 关窗；重新打开内容还在。
        func escape() {
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) { window.sendEvent(event) }
        }
        window.makeFirstResponder(view)
        check("5a ⌥⌘F 打开查找替换", press(window, 3, "f", [.command, .option]) && editor.scrollView.isFindBarVisible)
        await pause(0.4)
        escape()
        await pause(0.4)
        check("5b Esc 只关查找栏", !editor.scrollView.isFindBarVisible && window.isVisible && window.firstResponder === view)
        escape()
        check("5c 再按退出编辑区", window.isVisible && window.firstResponder !== view)
        let kept = editor.text
        escape()
        await pause(0.4)
        check("5d 再按关窗", !window.isVisible)
        services.markdownEditor.show()
        await pause(0.8)
        check("5e 重新打开内容还在", window.isVisible && editor.text == kept && editor.preview != nil)

        // 6. 截图：在格式转换里 ⌘V 进列表，选格式；选 PDF 再去图片窗口排版。
        let converter = services.convert.model
        converter.clearAll()
        converter.outputFolder = nil
        converter.formats[.image] = .jpeg
        let downloads = FileManager.default.temporaryDirectory.appendingPathComponent("SyTools-maker-check-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: downloads) }
        converter.downloads = downloads
        copy([.systemRed, .systemGreen])
        check("6a 格式转换窗口接住截图，留在列表里", press(convertWindow, 9, "v") && converter.items.count == 2 && services.imagePDF.windowIfLoaded == nil, "\(converter.items.map(\.name))")
        check("6b 保存到「下载」", converter.defaultFolderTitle == "「下载」" && converter.items.allSatisfy { converter.folder(for: $0) == downloads }, converter.defaultFolderTitle)
        converter.start()
        for _ in 0..<50 where converter.isRunning { await pause(0.1) }
        let saved = converter.items.compactMap { item -> URL? in if case let .done(url, _) = item.state { url } else { nil } }
        check("6c 转成 JPEG 存好", saved.count == 2 && saved.allSatisfy { $0.pathExtension == "jpg" && $0.deletingLastPathComponent().path == downloads.path }, "\(saved)")
        copy([.systemOrange, .systemPurple])
        _ = press(convertWindow, 9, "v")
        converter.clearFinished()
        converter.formats[.image] = .imagePDF
        services.convert.arrangeImages(converter.items)
        await pause(1)
        let images = services.imagePDF.model
        images.settings = ImagePDFSettings()
        guard let imageWindow = services.imagePDF.windowIfLoaded else { log("FAIL 没有打开图片转 PDF"); return }
        check("6d 「排序和版式…」带过去两张", images.images.count == 2)
        copy([.systemBlue])
        guard images.images.count == 2 else { return }
        images.selection = [images.images[0].id]
        check("6e ⌘V 插在选中的后面", press(imageWindow, 9, "v") && images.images.count == 3 && images.images[1].name == "粘贴的图片 1.png", "\(images.images.map(\.name))")
        await pause(0.05)
        check("6f ⌥⌘→ 往后移", press(imageWindow, 124, "\u{F703}", [.command, .option]) && images.images[2].name == "粘贴的图片 1.png", "\(images.images.map(\.name))")
        await pause(0.05)
        check("6g ⌘Z 撤销移动", press(imageWindow, 6, "z") && images.images[1].name == "粘贴的图片 1.png", "\(images.images.map(\.name))")
        await pause(1.5)
        check("6h 预览三页、标好页码", images.preview?.pageCount == 3 && images.pageNumbers.count == 3, "\(String(describing: images.preview?.pageCount))")
        if let grid = find(ImageCollectionView.self, in: imageWindow.contentView), let coordinator = grid.delegate as? ImageGridView.Coordinator {
            check("6i 列表显示三张", grid.numberOfItems(inSection: 0) == 3 && grid.visibleItems().count == 3, "\(grid.visibleItems().count)")
            let board = NSPasteboard(name: .init("SyTools.maker-check"))
            board.clearContents()
            guard images.images.count == 3, let writer = coordinator.collectionView(grid, pasteboardWriterForItemAt: IndexPath(item: 2, section: 0)) else { log("FAIL 图片不是三张"); return }
            board.writeObjects([writer])
            let name = images.images[2].name
            check("6j 拖到最前面", coordinator.accept(board, at: 0) && images.images[0].name == name, "\(images.images.map(\.name))")
            await pause(0.5)
            grid.selectItems(at: [IndexPath(item: 1, section: 0)], scrollPosition: [])
        } else { log("FAIL 找不到图片列表") }
        images.selection = [images.images[1].id]
        images.rotate(clockwise: true)
        images.setFilter(.gray)
        check("6k 旋转、灰度", images.images[1].edit.rotation == 1 && images.commonFilter == .gray)
        copy("只是文字")
        _ = press(imageWindow, 9, "v")
        check("6l 粘贴文字时提示", images.notice?.text.contains("文字") == true)
        images.copyPDF()
        await pause(1.5)
        let copied = (clipboard.readObjects(forClasses: [NSURL.self]) as? [URL])?.first
        check("6m 拷贝 PDF", copied.map { $0.pathExtension == "pdf" && FileManager.default.fileExists(atPath: $0.path) } == true, "\(String(describing: copied))")

        // 7. 不要 PDF 了：「转成图片格式…」带回格式转换，处理过的按处理后的样子，格式回到图片格式。
        let turned = images.images[1]
        images.convertToImages(images.images)
        await pause(1.5)
        check("7a 三张都带过去，没有重复", converter.items.count == 3, "\(converter.items.map(\.name))")
        check("7b 格式回到图片格式", converter.formats[.image] == .jpeg, converter.formats[.image]?.title ?? "")
        let item = converter.items.first { $0.origin == turned.file.standardizedFileURL }
        let size = item.flatMap { ImagePDFModel.load($0.source)?.pixels }
        check("7c 旋转的效果带过去了", item?.source != item?.origin && size == turned.editedSize, "\(String(describing: size)) \(turned.editedSize)")
        converter.clearAll()
        clipboard.clearContents()
        services.convert.showWithClipboardImages()
        check("7d 剪贴板是空的时候有提示", converter.items.isEmpty && converter.notice == "剪贴板里没有图片。", converter.notice ?? "")
        log("结束")
    }

    private static func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
        guard let view else { return nil }
        if let view = view as? T { return view }
        for child in view.subviews { if let found = find(type, in: child) { return found } }
        return nil
    }

    static func resize(_ window: NSWindow?, _ size: String?) {
        guard let parts = size?.split(separator: "x").compactMap({ Double($0) }), parts.count == 2 else { return }
        window?.setContentSize(NSSize(width: parts[0], height: parts[1]))
    }
}
#endif
