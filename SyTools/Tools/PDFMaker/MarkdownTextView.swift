import AppKit
import Carbon.HIToolbox
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 着色

/// Markdown 原文着色：标题加粗，标记符号变淡，代码、链接、公式各有颜色。只重算改动的行和受影响的行（代码块开合）。
final class MarkdownHighlighter {
    private enum LineState: UInt8 { case text, code, math, yaml }

    var fontSize: CGFloat {
        didSet { makeFonts() }
    }
    private(set) var font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
    private var bold = NSFont.monospacedSystemFont(ofSize: 14, weight: .bold)
    private var headings: [NSFont] = []
    private(set) var paragraph = NSParagraphStyle()
    private var states: [LineState] = []

    init(fontSize: CGFloat) {
        self.fontSize = fontSize
        makeFonts()
    }

    var baseAttributes: [NSAttributedString.Key: Any] {
        [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]
    }

    private func makeFonts() {
        font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
        bold = .monospacedSystemFont(ofSize: fontSize, weight: .bold)
        headings = [1.3, 1.18, 1.08, 1, 1, 1].map { .monospacedSystemFont(ofSize: (fontSize * $0).rounded(), weight: .bold) }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = (fontSize * 0.35).rounded()
        paragraph = style
        states = []
    }

    /// 全部重新着色（换了一份文字、改了字号）。
    func highlightAll(_ storage: NSTextStorage) {
        states = []
        highlight(storage, edited: NSRange(location: 0, length: storage.length))
    }

    func highlight(_ storage: NSTextStorage, edited: NSRange) {
        let text = storage.string as NSString
        var ranges: [NSRange] = []
        var location = 0
        repeat {
            var end = 0
            text.getLineStart(nil, end: &end, contentsEnd: nil, for: NSRange(location: location, length: 0))
            ranges.append(NSRange(location: location, length: end - location))
            location = end
        } while location < text.length
        let new = lineStates(text, ranges)

        // 没碰到的行里，代码块状态变了的也要重画：前面的行从头对齐比，后面的行从尾对齐比。
        let first = ranges.firstIndex { NSMaxRange($0) > edited.location || NSMaxRange($0) == text.length } ?? 0
        let last = max(first, ranges.lastIndex { $0.location <= NSMaxRange(edited) } ?? ranges.count - 1)
        let fromEnd = states.count - new.count
        storage.beginEditing()
        for (index, range) in ranges.enumerated() where range.length > 0 {
            let old: LineState?
            if index < first { old = states.indices.contains(index) ? states[index] : nil } else if index > last { old = states.indices.contains(index + fromEnd) ? states[index + fromEnd] : nil } else { old = nil }
            if old != new[index] { style(storage, text, range, new[index]) }
        }
        storage.endEditing()
        states = new
    }

    private func lineStates(_ text: NSString, _ ranges: [NSRange]) -> [LineState] {
        let lines = ranges.map { text.substring(with: $0).trimmingCharacters(in: .newlines) }
        let code = MarkdownFormatting.codeLines(lines)
        var mathEnd: String?
        var yamlEnd = -1
        if lines.first == "---", let end = lines.dropFirst().firstIndex(where: { $0 == "---" || $0 == "..." }), end < 40 { yamlEnd = end }
        return lines.enumerated().map { index, line in
            if index <= yamlEnd { return .yaml }
            if code[index] { return .code }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let end = mathEnd {
                // 没写完的公式遇到空行就算结束，不把后面全染成公式。
                if trimmed.hasSuffix(end) || trimmed.isEmpty { mathEnd = nil }
                return trimmed.isEmpty ? .text : .math
            }
            for (start, end) in [("$$", "$$"), ("\\[", "\\]")] where trimmed.hasPrefix(start) {
                // 「\[1\]」是普通方括号的转义。
                if start == "\\[", trimmed.hasSuffix(end), trimmed.range(of: "[\\^_=]|\\\\[A-Za-z]", options: .regularExpression) == nil { break }
                if !(trimmed.count > 3 && trimmed.hasSuffix(end)) { mathEnd = end }
                return .math
            }
            return .text
        }
    }

    private static let code = NSColor.systemPink
    private static let math = NSColor.systemPurple
    private static let mark = NSColor.tertiaryLabelColor

    private func style(_ storage: NSTextStorage, _ text: NSString, _ range: NSRange, _ state: LineState) {
        storage.setAttributes(baseAttributes, range: range)
        switch state {
        case .code: storage.addAttribute(.foregroundColor, value: Self.code, range: range)
        case .math: storage.addAttribute(.foregroundColor, value: Self.math, range: range)
        case .yaml: storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: range)
        case .text: styleText(storage, text, range)
        }
    }

    private struct Rule {
        let pattern: NSRegularExpression
        let apply: (MarkdownHighlighter, NSTextStorage, NSTextCheckingResult) -> Void

        init(_ pattern: String, _ apply: @escaping (MarkdownHighlighter, NSTextStorage, NSTextCheckingResult) -> Void) {
            self.pattern = try! NSRegularExpression(pattern: pattern)
            self.apply = apply
        }
    }

    /// 行内的规则，靠前的优先：已经被代码、公式占住的文字，后面的规则不再碰。
    private static let exclusive: [Rule] = [
        Rule("(`+)(?!`)(.+?)(?<!`)\\1(?!`)") { _, storage, match in storage.addAttribute(.foregroundColor, value: code, range: match.range) },
        Rule("(?<![\\\\$])\\$(?![\\s$])[^$\\n]+?(?<!\\s)\\$(?!\\d)|\\\\\\(.+?\\\\\\)|\\\\\\[.+?\\\\\\]") { _, storage, match in
            storage.addAttribute(.foregroundColor, value: math, range: match.range)
        },
        Rule("(!?\\[)([^\\[\\]]*)(\\]\\()((?:<[^>]*>|[^\\s()]|\\([^()]*\\))*(?:\\s+\"[^\"]*\")?)(\\))") { _, storage, match in
            storage.addAttribute(.foregroundColor, value: mark, range: match.range)
            storage.addAttribute(.foregroundColor, value: NSColor.linkColor, range: match.range(at: 2))
            storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: match.range(at: 4))
        },
        Rule("https?://[^\\s<>\\u3000-\\u303f\\uff00-\\uffef]+") { _, storage, match in storage.addAttribute(.foregroundColor, value: NSColor.linkColor, range: match.range) },
        Rule("\\[\\^[^\\]\\s]+\\]:?") { _, storage, match in storage.addAttribute(.foregroundColor, value: NSColor.linkColor, range: match.range) },
        Rule("</?[A-Za-z][^>]*>|<!--.*?-->") { _, storage, match in storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: match.range) },
    ]

    private static let emphasis: [Rule] = [
        Rule("(\\*{1,3}|__)(?=[^\\s*_])(.+?)(?<=[^\\s*_])\\1") { highlighter, storage, match in
            let count = match.range(at: 1).length
            if count >= 2 { highlighter.addBold(storage, match.range(at: 2)) }
            if count != 2 { storage.addAttribute(.obliqueness, value: 0.15, range: match.range(at: 2)) }
            dimEnds(storage, match.range, count)
        },
        Rule("(~~)(?=\\S)(.+?)(?<=\\S)~~") { _, storage, match in
            storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: match.range(at: 2))
            dimEnds(storage, match.range, 2)
        },
    ]

    private static func dimEnds(_ storage: NSTextStorage, _ range: NSRange, _ count: Int) {
        storage.addAttribute(.foregroundColor, value: mark, range: NSRange(location: range.location, length: count))
        storage.addAttribute(.foregroundColor, value: mark, range: NSRange(location: NSMaxRange(range) - count, length: count))
    }

    private func addBold(_ storage: NSTextStorage, _ range: NSRange) {
        storage.enumerateAttribute(.font, in: range) { value, part, _ in
            // 标题里已经是粗体、更大的字号，不改小。
            if (value as? NSFont) == font { storage.addAttribute(.font, value: bold, range: part) }
        }
    }

    private static let table = try! NSRegularExpression(pattern: "\\|")
    private static let task = try! NSRegularExpression(pattern: "\\[[ xX]\\]")

    private func styleText(_ storage: NSTextStorage, _ text: NSString, _ range: NSRange) {
        let line = text.substring(with: range).trimmingCharacters(in: .newlines)
        guard !line.isEmpty else { return }
        let start = range.location
        let quote = (MarkdownFormatting.quotePrefix(line) as NSString).length
        if quote > 0 { storage.addAttribute(.foregroundColor, value: Self.mark, range: NSRange(location: start, length: quote)) }
        let body = (line as NSString).substring(from: quote)
        let level = MarkdownFormatting.headingLevel(body)
        if level > 0 {
            storage.addAttribute(.font, value: headings[level - 1], range: range)
            let hashes = (body as NSString).range(of: String(repeating: "#", count: level))
            storage.addAttribute(.foregroundColor, value: Self.mark, range: NSRange(location: start + quote + hashes.location, length: level))
        } else if let item = MarkdownFormatting.ListItem(line) {
            let indent = (item.quote as NSString).length + (item.indent as NSString).length
            storage.addAttribute(.foregroundColor, value: NSColor.controlAccentColor, range: NSRange(location: start + indent, length: (item.marker as NSString).length))
            if !item.task.isEmpty, let box = Self.task.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) {
                storage.addAttribute(.foregroundColor, value: NSColor.controlAccentColor, range: NSRange(location: start + box.range.location, length: box.range.length))
            }
        } else if line.contains("|") {
            Self.table.enumerateMatches(in: line, range: NSRange(location: 0, length: (line as NSString).length)) { match, _, _ in
                if let match { storage.addAttribute(.foregroundColor, value: Self.mark, range: NSRange(location: start + match.range.location, length: 1)) }
            }
        }

        let content = NSRange(location: start, length: (line as NSString).length)
        for rule in Self.emphasis {
            for match in rule.pattern.matches(in: text as String, range: content) { rule.apply(self, storage, match) }
        }
        var taken: [NSRange] = []
        for rule in Self.exclusive {
            for match in rule.pattern.matches(in: text as String, range: content) where !taken.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) {
                taken.append(match.range)
                storage.removeAttribute(.obliqueness, range: match.range)
                rule.apply(self, storage, match)
            }
        }
    }
}

// MARK: - 编辑区

/// 编辑区要通知、要请别人做的事。
struct MarkdownTextActions {
    var textChanged: () -> Void = {}
    var selectionChanged: () -> Void = {}
    /// 把图片存进草稿，返回在原文里引用的名字。
    var addImages: ([MarkdownTextView.ImageSource]) -> [String] = { _ in [] }
    var pasted: (_ removedOuterFence: Bool) -> Void = { _ in }
    var export: () -> Void = {}
    var chooseImages: () -> Void = {}
}

/// Markdown 原文的编辑区：系统的文本视图（中文输入法、撤销、查找替换都用系统的），加上着色、格式快捷键、
/// 列表续行、表格跳格、粘贴图片。
final class MarkdownTextView: NSTextView {
    enum ImageSource {
        case file(URL)
        case data(Data, fileExtension: String)
    }

    var actions = MarkdownTextActions()
    let highlighter = MarkdownHighlighter(fontSize: 14)
    private let history = UndoManager()
    private var pendingHighlight: NSRange?
    private var selectionNoticeScheduled = false

    static let fontSizeKey = "markdownEditor.fontSize"

    /// 建一套带滚动的编辑区。用传统的文本布局：长文档里着色、滚动更稳。
    static func make() -> (NSScrollView, MarkdownTextView) {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        layout.allowsNonContiguousLayout = true
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)
        let view = MarkdownTextView(frame: .zero, textContainer: container)
        view.configure()
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = view
        return (scroll, view)
    }

    private func configure() {
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textContainerInset = NSSize(width: 14, height: 14)
        drawsBackground = false
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        // 直引号、连字符会出现在代码和 YAML 里，不能自动替换。
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        smartInsertDeleteEnabled = false
        setAccessibilityLabel("Markdown 原文")
        textStorage?.delegate = self
        let size = UserDefaults.standard.double(forKey: Self.fontSizeKey)
        if size >= 11 { highlighter.fontSize = size }
        applyBaseStyle()
        registerForDraggedTypes([.fileURL, .png, .tiff])
    }

    private func applyBaseStyle() {
        font = highlighter.font
        defaultParagraphStyle = highlighter.paragraph
        typingAttributes = highlighter.baseAttributes
    }

    override var undoManager: UndoManager? { history }

    // MARK: 内容

    /// 换成另一份文字：不能撤销回上一份。
    func load(_ text: String) {
        string = text
        history.removeAllActions()
        pendingHighlight = nil
        if let textStorage { highlighter.highlightAll(textStorage) }
        typingAttributes = highlighter.baseAttributes
        setSelectedRange(NSRange(location: 0, length: 0))
        scrollToBeginningOfDocument(nil)
        actions.textChanged()
    }

    /// 执行一次格式操作，单独算一步撤销。
    func apply(_ edit: TextEdit?) {
        guard let edit, isEditable else { return }
        if edit.range.length > 0 || !edit.replacement.isEmpty {
            breakUndoCoalescing()
            guard shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }
            textStorage?.replaceCharacters(in: edit.range, with: NSAttributedString(string: edit.replacement, attributes: highlighter.baseAttributes))
            didChangeText()
            breakUndoCoalescing()
        }
        setSelectedRange(edit.selection)
        scrollRangeToVisible(edit.selection)
    }

    /// 格式栏、快捷键共用：正在用输入法组字时不动。
    func perform(_ operation: (String, NSRange) -> TextEdit?) {
        guard !hasMarkedText() else { return }
        apply(operation(string, selectedRange()))
    }

    override func didChangeText() {
        super.didChangeText()
        guard !hasMarkedText() else { return }
        if let range = pendingHighlight, let textStorage {
            pendingHighlight = nil
            highlighter.highlight(textStorage, edited: range)
            typingAttributes = highlighter.baseAttributes
        }
        actions.textChanged()
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        guard !stillSelecting, !selectionNoticeScheduled else { return }
        selectionNoticeScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.selectionNoticeScheduled = false
            self?.actions.selectionChanged()
        }
    }

    // MARK: 按键

    override func insertNewline(_ sender: Any?) {
        if let edit = MarkdownFormatting.newline(in: string, selection: selectedRange()) { apply(edit) } else { super.insertNewline(sender) }
    }

    override func insertTab(_ sender: Any?) { handleTab(backwards: false) }
    override func insertBacktab(_ sender: Any?) { handleTab(backwards: true) }

    private func handleTab(backwards: Bool) {
        let text = string, selection = selectedRange()
        if let edit = MarkdownFormatting.moveCell(in: text, selection: selection, backwards: backwards)
            ?? MarkdownFormatting.indent(in: text, selection: selection, outdent: backwards) {
            apply(edit)
        } else if !backwards {
            // 正文里的制表符、四个空格会变成代码块，只插两个空格。
            insertText("  ", replacementRange: selection)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, !hasMarkedText(), handle(event) else { return super.performKeyEquivalent(with: event) }
        return true
    }

    private func handle(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = Int(event.keyCode)
        switch (flags, key) {
        case (.command, kVK_ANSI_B): perform { MarkdownFormatting.toggle(.bold, in: $0, selection: $1) }
        case (.command, kVK_ANSI_I): perform { MarkdownFormatting.toggle(.italic, in: $0, selection: $1) }
        case ([.command, .shift], kVK_ANSI_X): perform { MarkdownFormatting.toggle(.strikethrough, in: $0, selection: $1) }
        case (.command, kVK_ANSI_E): perform { MarkdownFormatting.toggle(.code, in: $0, selection: $1) }
        case (.command, kVK_ANSI_K): insertLink()
        case (.command, kVK_ANSI_0): perform { MarkdownFormatting.setHeading(0, in: $0, selection: $1) }
        case (.command, kVK_ANSI_1): perform { MarkdownFormatting.setHeading(1, in: $0, selection: $1) }
        case (.command, kVK_ANSI_2): perform { MarkdownFormatting.setHeading(2, in: $0, selection: $1) }
        case (.command, kVK_ANSI_3): perform { MarkdownFormatting.setHeading(3, in: $0, selection: $1) }
        case (.command, kVK_ANSI_4): perform { MarkdownFormatting.setHeading(4, in: $0, selection: $1) }
        case ([.command, .shift], kVK_ANSI_7): perform { MarkdownFormatting.toggleList(.ordered, in: $0, selection: $1) }
        case ([.command, .shift], kVK_ANSI_8): perform { MarkdownFormatting.toggleList(.bullet, in: $0, selection: $1) }
        case ([.command, .shift], kVK_ANSI_9): perform { MarkdownFormatting.toggleList(.task, in: $0, selection: $1) }
        case ([.command, .shift], kVK_ANSI_Period): perform { MarkdownFormatting.toggleQuote(in: $0, selection: $1) }
        case (.command, kVK_ANSI_S): actions.export()
        case (.command, kVK_ANSI_Z): history.undo()
        case ([.command, .shift], kVK_ANSI_Z): history.redo()
        case (.command, kVK_ANSI_F): find(.showFindInterface)
        case ([.command, .option], kVK_ANSI_F): find(.showReplaceInterface)
        case (.command, kVK_ANSI_G): find(.nextMatch)
        case ([.command, .shift], kVK_ANSI_G): find(.previousMatch)
        case (.command, kVK_ANSI_Equal), ([.command, .shift], kVK_ANSI_Equal), (.command, kVK_ANSI_KeypadPlus): zoom(by: 1)
        case (.command, kVK_ANSI_Minus), (.command, kVK_ANSI_KeypadMinus): zoom(by: -1)
        default: return false
        }
        return true
    }

    func insertLink() {
        let copied = BookmarkActions.pasteboard.string(forType: .string) ?? ""
        let address = MarkdownFormatting.isWebAddress(copied) ? copied.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        perform { MarkdownFormatting.insertLink(in: $0, selection: $1, address: address) }
    }

    func alignTable() {
        let space = (" " as NSString).size(withAttributes: [.font: highlighter.font]).width
        let font = highlighter.font
        perform { text, selection in
            MarkdownFormatting.alignTable(in: text, selection: selection) { ($0 as NSString).size(withAttributes: [.font: font]).width / space }
        }
    }

    func find(_ action: NSTextFinder.Action) {
        let item = NSMenuItem()
        item.tag = action.rawValue
        performTextFinderAction(item)
    }

    /// 查找栏开着就关掉（Esc）。
    func closeFindBar() -> Bool {
        guard let scroll = enclosingScrollView, scroll.isFindBarVisible else { return false }
        find(.hideFindInterface)
        window?.makeFirstResponder(self)
        return true
    }

    func zoom(by step: CGFloat) {
        let size = min(24, max(11, highlighter.fontSize + step))
        guard size != highlighter.fontSize else { return }
        highlighter.fontSize = size
        UserDefaults.standard.set(size, forKey: Self.fontSizeKey)
        applyBaseStyle()
        if let textStorage { highlighter.highlightAll(textStorage) }
    }

    // MARK: 粘贴、拖放

    override func paste(_ sender: Any?) {
        paste(from: BookmarkActions.pasteboard)
    }

    override func pasteAsPlainText(_ sender: Any?) { paste(sender) }

    func paste(from pasteboard: NSPasteboard) {
        switch ClipboardContent.read(pasteboard) {
        case let .files(urls): insertFiles(urls)
        case let .images(images): insertImages(images.map { .data($0.data, fileExtension: $0.fileExtension) })
        case let .text(text): insertPasted(text)
        case .empty: break
        }
    }

    func insertPasted(_ raw: String) {
        let text = Self.normalized(raw)
        let selection = selectedRange()
        if let edit = MarkdownFormatting.pasteAddress(text, in: string, selection: selection) {
            apply(edit)
            return
        }
        let replacesAll = selection.length == (string as NSString).length
        let unwrapped = replacesAll ? MarkdownFormatting.unwrapOuterFence(text) : nil
        let content = unwrapped ?? text
        let end = NSRange(location: selection.location + (content as NSString).length, length: 0)
        apply(TextEdit(range: selection, replacement: content, selection: replacesAll ? NSRange(location: 0, length: 0) : end))
        actions.pasted(unwrapped != nil)
    }

    static func normalized(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n").replacingOccurrences(of: "\u{2029}", with: "\n\n")
    }

    /// 图片存进草稿并插入引用；文本文件插入内容；其他文件插入名字。
    func insertFiles(_ urls: [URL]) {
        let images = urls.filter { InputClassifier.category(of: $0) == .image }
        if !images.isEmpty { insertImages(images.map { .file($0) }) }
        for url in urls where !images.contains(url) {
            if InputClassifier.isMarkdown(url) || UTType(filenameExtension: url.pathExtension)?.conforms(to: .text) == true,
               let text = try? DocumentConverter.readText(url) {
                insertPasted(text)
            } else {
                insertText(url.lastPathComponent, replacementRange: selectedRange())
            }
        }
    }

    func insertImages(_ sources: [ImageSource]) {
        let names = actions.addImages(sources)
        guard !names.isEmpty else { return }
        perform { MarkdownFormatting.insertImages(names, in: $0, selection: $1) }
    }

    private func droppable(_ info: NSDraggingInfo) -> Bool {
        info.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { droppable(sender) ? .copy : super.draggingEntered(sender) }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        // 让系统照常画插入点的光标。
        let operation = super.draggingUpdated(sender)
        return droppable(sender) ? .copy : operation
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard droppable(sender) else { return super.performDragOperation(sender) }
        let urls = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        setSelectedRange(NSRange(location: characterIndexForInsertion(at: convert(sender.draggingLocation, from: nil)), length: 0))
        window?.makeFirstResponder(self)
        insertFiles(urls)
        return true
    }
}

extension MarkdownTextView: NSTextStorageDelegate {
    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions, range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        // 记下改过的范围，等这次输入结束（输入法上屏后）一起着色。
        if var pending = pendingHighlight {
            if pending.location > editedRange.location { pending.location = max(editedRange.location, pending.location + delta) }
            pending.length = max(0, pending.length + max(0, delta))
            pendingHighlight = NSUnionRange(NSIntersectionRange(pending, NSRange(location: 0, length: textStorage.length)), editedRange)
        } else {
            pendingHighlight = editedRange
        }
    }
}

/// 把编辑区放进 SwiftUI。编辑区由控制器一直留着，收起再打开时撤销记录、光标都还在。
struct MarkdownTextHost: NSViewRepresentable {
    let scrollView: NSScrollView

    func makeNSView(context: Context) -> NSScrollView { scrollView }
    func updateNSView(_ view: NSScrollView, context: Context) {}
}
