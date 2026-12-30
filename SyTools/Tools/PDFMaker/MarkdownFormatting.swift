import Foundation

/// 一次编辑：把 range 换成 replacement，光标或选区变成 selection。位置都按 UTF-16 算，和 NSTextView 一致。
nonisolated struct TextEdit: Equatable {
    var range: NSRange
    var replacement: String
    var selection: NSRange

    /// 从旧文字到新文字只换中间不同的那一段（撤销时只动这一段，屏幕也不会整个重排）。
    static func between(_ old: String, _ new: String, selection: NSRange) -> TextEdit {
        let a = old as NSString, b = new as NSString
        let shorter = min(a.length, b.length)
        var prefix = 0
        while prefix < shorter, a.character(at: prefix) == b.character(at: prefix) { prefix += 1 }
        var suffix = 0
        while suffix < shorter - prefix, a.character(at: a.length - 1 - suffix) == b.character(at: b.length - 1 - suffix) { suffix += 1 }
        // 别从表情符号这类两个单元组成的字中间切开。
        if prefix > 0, UTF16.isLeadSurrogate(a.character(at: prefix - 1)) { prefix -= 1 }
        if suffix > 0, UTF16.isTrailSurrogate(a.character(at: a.length - suffix)) { suffix -= 1 }
        return TextEdit(range: NSRange(location: prefix, length: a.length - prefix - suffix),
                        replacement: b.substring(with: NSRange(location: prefix, length: b.length - prefix - suffix)),
                        selection: selection)
    }

    func applied(to text: String) -> String {
        (text as NSString).replacingCharacters(in: range, with: replacement)
    }
}

/// Markdown 编辑窗口的格式操作：每个都是「原文 + 选区 → 新原文 + 新选区」，不碰界面。返回 nil 表示不处理，按系统默认的来。
nonisolated enum MarkdownFormatting {
    enum Inline: String, CaseIterable, Sendable {
        case bold, italic, strikethrough, code
    }

    enum ListKind: Equatable, Sendable {
        case bullet, ordered, task
    }

    /// 光标所在位置有哪些格式（格式栏上点亮对应的按钮）。
    struct State: Equatable {
        var inline: Set<Inline> = []
        var heading = 0
        var list: ListKind?
        var isQuote = false
        var isInTable = false
        var isInCodeBlock = false
    }

    // MARK: - 行

    /// 按行拆开的原文，和「第几行、行内第几个单元」互相换算。
    struct Lines {
        var lines: [String]

        init(_ text: String) { lines = text.components(separatedBy: "\n") }

        var text: String { lines.joined(separator: "\n") }

        func position(_ location: Int) -> (line: Int, column: Int) {
            var rest = location
            for (index, line) in lines.enumerated() {
                let length = (line as NSString).length
                if rest <= length { return (index, rest) }
                rest -= length + 1
            }
            return (lines.count - 1, (lines[lines.count - 1] as NSString).length)
        }

        func location(line: Int, column: Int) -> Int {
            lines[..<line].reduce(0) { $0 + ($1 as NSString).length + 1 } + max(0, min(column, (lines[line] as NSString).length))
        }

        /// 选区碰到的行。选区正好停在某一行开头时，不算那一行。
        func range(of selection: NSRange) -> ClosedRange<Int> {
            let first = position(selection.location).line
            let end = position(NSMaxRange(selection))
            let last = selection.length > 0 && end.column == 0 && end.line > first ? end.line - 1 : end.line
            return first...last
        }
    }

    /// 一行列表项的组成。
    struct ListItem: Equatable {
        /// 引用符号（「> 」），没有就是空。
        var quote: String
        var indent: String
        /// 「-」「*」「+」；有序列表为 nil。
        var bullet: String?
        var number: Int?
        /// 有序列表编号后的「.」或「)」。
        var delimiter = "."
        var spacing: String
        /// 任务框：「[ ] 」「[x] 」，没有就是空。
        var task: String
        var content: String

        var kind: ListKind { number != nil ? .ordered : (task.isEmpty ? .bullet : .task) }
        var marker: String { (bullet ?? "\(number ?? 1)\(delimiter)") + spacing }
        var indentWidth: Int { indent.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) } }
        /// 子项要缩进到这里才算它的下一级。
        var contentColumn: Int { indentWidth + (marker as NSString).length }
        var prefix: String { quote + indent + marker + task }
        var line: String { prefix + content }

        private static let pattern = try! NSRegularExpression(
            pattern: "^((?:[ \\t]*>[ \\t]?)*)([ \\t]*)(?:([-*+])|(\\d{1,9})([.)]))([ \\t]+)(\\[[ xX]\\][ \\t]+|\\[[ xX]\\]$)?(.*)$")
        private static let rule = try! NSRegularExpression(pattern: "^[ \\t]*(?:(?:-[ \\t]*){3,}|(?:\\*[ \\t]*){3,}|(?:_[ \\t]*){3,})$")

        init?(_ line: String) {
            let string = line as NSString
            let whole = NSRange(location: 0, length: string.length)
            guard let match = Self.pattern.firstMatch(in: line, range: whole), Self.rule.firstMatch(in: line, range: whole) == nil else { return nil }
            func group(_ index: Int) -> String? {
                let range = match.range(at: index)
                return range.location == NSNotFound ? nil : string.substring(with: range)
            }
            quote = group(1) ?? ""
            indent = group(2) ?? ""
            bullet = group(3)
            number = group(4).flatMap(Int.init)
            delimiter = group(5) ?? "."
            spacing = group(6) ?? " "
            task = group(7) ?? ""
            content = group(8) ?? ""
        }
    }

    private static let quotePattern = try! NSRegularExpression(pattern: "^(?:[ \\t]*>[ \\t]?)+")
    private static let headingPattern = try! NSRegularExpression(pattern: "^( {0,3})(#{1,6})(?:[ \\t]+|$)")

    static func quotePrefix(_ line: String) -> String {
        guard let match = quotePattern.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) else { return "" }
        return (line as NSString).substring(with: match.range)
    }

    static func headingLevel(_ line: String) -> Int {
        headingPattern.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length))?.range(at: 2).length ?? 0
    }

    private static func isBlank(_ line: String) -> Bool { line.allSatisfy { $0 == " " || $0 == "\t" } }

    /// 每一行是不是在代码块里（``` 和 ~~~ 那两行也算）。
    static func codeLines(_ lines: [String]) -> [Bool] {
        var open: (mark: Character, count: Int)?
        return lines.map { line in
            let body = line.drop { $0 == " " || $0 == "\t" || $0 == ">" }
            let mark = body.first
            let count = mark == "`" || mark == "~" ? body.prefix { $0 == mark }.count : 0
            let info = body.dropFirst(count)
            if let current = open {
                if mark == current.mark, count >= current.count, info.allSatisfy(\.isWhitespace) { open = nil }
                return true
            }
            if let mark, count >= 3, mark == "~" || !info.contains("`") {
                open = (mark, count)
                return true
            }
            return false
        }
    }

    // MARK: - 加粗、斜体、删除线、行内代码

    /// 选中文字：加上或去掉格式。没选中：光标在带格式的文字里就去掉，否则插入一对标记、光标放中间。
    static func toggle(_ style: Inline, in text: String, selection: NSRange) -> TextEdit {
        let source = text as NSString
        if selection.length == 0 { return toggleAtCaret(style, source, selection.location) }
        let doc = Lines(text)
        let range = doc.range(of: selection)
        if range.count > 1, style == .code { return insertCodeBlock(in: text, selection: selection, language: "") }

        // 逐行处理：跳过列表、标题、引用的标记，去掉两头的空格。
        var segments: [NSRange] = []
        for index in range {
            let start = doc.location(line: index, column: 0)
            let line = doc.lines[index]
            let from = max(selection.location, start + (range.count > 1 ? contentStart(line) : 0))
            let to = min(NSMaxRange(selection), start + (line as NSString).length)
            guard to > from else { continue }
            if let trimmed = trimmed(source, NSRange(location: from, length: to - from)) { segments.append(trimmed) }
        }
        guard !segments.isEmpty else { return TextEdit(range: NSRange(location: selection.location, length: 0), replacement: "", selection: selection) }
        let wrapped = segments.map { wrapping(style, source, $0) }
        let removes = wrapped.allSatisfy { isActive(style, run: $0.run) }

        let result = NSMutableString(string: source)
        var selected = NSRange(location: NSNotFound, length: 0)
        for item in wrapped.reversed() {
            let core = source.substring(with: item.core)
            let left, right: String
            if removes {
                (left, right) = markers(style, run: removing(style, run: item.run), core: core)
            } else if isActive(style, run: item.run) {
                continue
            } else {
                (left, right) = markers(style, run: adding(style, run: item.run, core: core), core: core)
            }
            let outer = NSRange(location: item.core.location - item.run, length: item.core.length + item.run * 2)
            result.replaceCharacters(in: outer, with: left + core + right)
            let inner = NSRange(location: outer.location + (left as NSString).length, length: item.core.length)
            if selected.location == NSNotFound {
                selected = inner
            } else {
                // 前面这一段变长变短了，后面已经选好的往后挪。
                let shift = (left as NSString).length + (right as NSString).length - item.run * 2
                selected = NSRange(location: inner.location, length: NSMaxRange(selected) + shift - inner.location)
            }
        }
        return .between(text, result as String, selection: selected.location == NSNotFound ? selection : selected)
    }

    private static func contentStart(_ line: String) -> Int {
        if let item = ListItem(line) { return (item.prefix as NSString).length }
        let quote = quotePrefix(line)
        let rest = String(line.dropFirst(quote.count))
        let heading = headingPattern.firstMatch(in: rest, range: NSRange(location: 0, length: (rest as NSString).length))?.range.length ?? 0
        return (quote as NSString).length + heading
    }

    private static func trimmed(_ source: NSString, _ range: NSRange) -> NSRange? {
        var start = range.location, end = NSMaxRange(range)
        let isSpace = { (index: Int) in [0x20, 0x09, 0x0A, 0x3000].contains(source.character(at: index)) }
        while start < end, isSpace(start) { start += 1 }
        while end > start, isSpace(end - 1) { end -= 1 }
        return end > start ? NSRange(location: start, length: end - start) : nil
    }

    private static func mark(_ style: Inline) -> unichar {
        switch style {
        case .bold, .italic: 0x2A
        case .strikethrough: 0x7E
        case .code: 0x60
        }
    }

    /// 选中的文字两边有几个标记：core 是去掉标记的文字，run 是每边的个数。
    private static func wrapping(_ style: Inline, _ source: NSString, _ range: NSRange) -> (core: NSRange, run: Int) {
        let mark = mark(style)
        func count(from start: Int, step: Int, limit: Int) -> Int {
            var index = start, count = 0
            while count < limit, index >= 0, index < source.length, source.character(at: index) == mark { count += 1; index += step }
            return count
        }
        let limit = style == .bold || style == .italic ? 3 : 2
        // 选区可能带着一头或两头的标记：先收进来，只留文字，再数两边。
        var core = range
        let head = count(from: core.location, step: 1, limit: min(limit, max(0, core.length - 1)))
        core = NSRange(location: core.location + head, length: core.length - head)
        core.length -= count(from: NSMaxRange(core) - 1, step: -1, limit: min(limit, max(0, core.length - 1)))
        return (core, min(count(from: core.location - 1, step: -1, limit: limit), count(from: NSMaxRange(core), step: 1, limit: limit)))
    }

    private static func isActive(_ style: Inline, run: Int) -> Bool {
        switch style {
        case .bold: run >= 2
        case .italic: run == 1 || run == 3
        case .strikethrough: run == 2
        case .code: run >= 1
        }
    }

    private static func removing(_ style: Inline, run: Int) -> Int {
        switch style {
        case .bold: run - 2
        case .italic: run - 1
        case .strikethrough, .code: 0
        }
    }

    private static func adding(_ style: Inline, run: Int, core: String) -> Int {
        switch style {
        case .bold: run + 2
        case .italic: run + 1
        case .strikethrough: 2
        case .code: core.contains("`") ? 2 : 1
        }
    }

    private static func markers(_ style: Inline, run: Int, core: String) -> (String, String) {
        let marks = String(repeating: Character(UnicodeScalar(mark(style))!), count: max(0, run))
        guard style == .code, run > 0, core.hasPrefix("`") || core.hasSuffix("`") else { return (marks, marks) }
        return (marks + " ", " " + marks)
    }

    private static let spanPatterns: [Inline: NSRegularExpression] = [
        .bold: try! NSRegularExpression(pattern: "\\*\\*(?=[^\\s*])(.+?)(?<=[^\\s*])\\*\\*"),
        .italic: try! NSRegularExpression(pattern: "(?<!\\*)\\*(?=[^\\s*])(.+?)(?<=[^\\s*])\\*(?!\\*)"),
        .strikethrough: try! NSRegularExpression(pattern: "~~(?=\\S)(.+?)(?<=\\S)~~"),
        .code: try! NSRegularExpression(pattern: "(?<!`)`([^`]+)`(?!`)"),
    ]

    /// 光标所在的那段带格式的文字：整段（含标记）和里面的文字。
    private static func span(_ style: Inline, _ source: NSString, at location: Int) -> (outer: NSRange, inner: NSRange)? {
        var start = 0, end = 0
        source.getLineStart(&start, end: nil, contentsEnd: &end, for: NSRange(location: location, length: 0))
        for match in spanPatterns[style]!.matches(in: source as String, range: NSRange(location: start, length: end - start)) {
            if location >= match.range.location, location <= NSMaxRange(match.range) { return (match.range, match.range(at: 1)) }
        }
        return nil
    }

    private static func toggleAtCaret(_ style: Inline, _ source: NSString, _ location: Int) -> TextEdit {
        let empty = wrapping(style, source, NSRange(location: location, length: 0))
        let pair = style == .bold || style == .strikethrough ? 2 : 1
        if empty.run == pair {
            return TextEdit(range: NSRange(location: location - pair, length: pair * 2), replacement: "", selection: NSRange(location: location - pair, length: 0))
        }
        if let span = span(style, source, at: location) {
            let lead = span.inner.location - span.outer.location
            let caret = min(max(location - lead, span.outer.location), span.outer.location + span.inner.length)
            return TextEdit(range: span.outer, replacement: source.substring(with: span.inner), selection: NSRange(location: caret, length: 0))
        }
        let marks = String(repeating: Character(UnicodeScalar(mark(style))!), count: pair)
        return TextEdit(range: NSRange(location: location, length: 0), replacement: marks + marks, selection: NSRange(location: location + pair, length: 0))
    }

    // MARK: - 整行的格式

    /// 改选区碰到的每一行；选区跟着走。
    private static func mapLines(_ text: String, _ selection: NSRange, _ change: ([String]) -> [String]) -> TextEdit {
        var doc = Lines(text)
        let range = doc.range(of: selection)
        let start = doc.position(selection.location), end = doc.position(NSMaxRange(selection))
        let old = Array(doc.lines[range])
        let new = change(old)
        doc.lines.replaceSubrange(range, with: new)
        // 变化都在行首：光标离行尾的距离不变。
        func moved(_ point: (line: Int, column: Int)) -> Int {
            guard range.contains(point.line) else { return doc.location(line: point.line, column: point.column) }
            let index = point.line - range.lowerBound
            let fromEnd = (old[index] as NSString).length - point.column
            return doc.location(line: point.line, column: (new[index] as NSString).length - fromEnd)
        }
        let result: NSRange
        if range.count > 1 {
            let from = doc.location(line: range.lowerBound, column: 0)
            result = NSRange(location: from, length: doc.location(line: range.upperBound, column: .max) - from)
        } else {
            let from = moved(start)
            result = NSRange(location: from, length: max(0, moved(end) - from))
        }
        return .between(text, doc.text, selection: result)
    }

    /// 标题级别；已经是这一级就变回正文。level 为 0 直接变回正文。
    static func setHeading(_ level: Int, in text: String, selection: NSRange) -> TextEdit {
        mapLines(text, selection) { lines in
            let content = lines.filter { !isBlank($0) }
            let clears = level == 0 || (!content.isEmpty && content.allSatisfy { headingLevel($0) == level })
            return lines.map { line in
                if isBlank(line), lines.count > 1 { return line }
                let length = headingPattern.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length))?.range.length ?? 0
                let rest = (line as NSString).substring(from: length)
                return clears ? rest : String(repeating: "#", count: level) + " " + rest
            }
        }
    }

    static func toggleList(_ kind: ListKind, in text: String, selection: NSRange) -> TextEdit {
        let doc = Lines(text)
        let first = doc.range(of: selection).lowerBound
        let previous = first > 0 ? ListItem(doc.lines[first - 1]) : nil
        return mapLines(text, selection) { lines in
            let content = lines.filter { !isBlank($0) }
            let removes = !content.isEmpty && content.allSatisfy { ListItem($0)?.kind == kind }
            var counters: [Int: Int] = [:]
            if let previous, let number = previous.number { counters[previous.indentWidth] = number }
            return lines.map { line in
                if isBlank(line), lines.count > 1 { return line }
                let item = ListItem(line)
                let quote = item?.quote ?? quotePrefix(line)
                let rest = item?.content ?? String(line.dropFirst(quote.count))
                let indent = item?.indent ?? String(rest.prefix { $0 == " " || $0 == "\t" })
                let body = item == nil ? String(rest.dropFirst(indent.count)) : rest
                if removes { return quote + indent + body }
                switch kind {
                case .bullet: return quote + indent + "- " + body
                case .task: return quote + indent + "- [ ] " + body
                case .ordered:
                    let width = indent.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
                    counters = counters.filter { $0.key <= width }
                    counters[width, default: 0] += 1
                    return quote + indent + "\(counters[width]!). " + body
                }
            }
        }
    }

    static func toggleQuote(in text: String, selection: NSRange) -> TextEdit {
        mapLines(text, selection) { lines in
            let content = lines.filter { !isBlank($0) }
            let removes = !content.isEmpty && content.allSatisfy { !quotePrefix($0).isEmpty }
            return lines.map { line in
                guard removes else { return isBlank(line) && lines.count > 1 ? ">" : "> " + line }
                guard let mark = line.firstIndex(of: ">"), line[..<mark].allSatisfy({ $0 == " " || $0 == "\t" }) else { return line }
                let rest = line[line.index(after: mark)...]
                return String(rest.first == " " ? rest.dropFirst() : rest)
            }
        }
    }

    // MARK: - 回车、Tab

    /// 列表、引用里按回车：接下一条；空的一条再按回车就结束。代码块里保持缩进。
    static func newline(in text: String, selection: NSRange) -> TextEdit? {
        guard selection.length == 0 else { return nil }
        var doc = Lines(text)
        let (index, column) = doc.position(selection.location)
        let line = doc.lines[index]
        let before = (line as NSString).substring(to: column), after = (line as NSString).substring(from: column)

        if codeLines(doc.lines)[index] {
            let indent = String(before.prefix { $0 == " " || $0 == "\t" })
            guard !indent.isEmpty else { return nil }
            return TextEdit(range: selection, replacement: "\n" + indent, selection: NSRange(location: selection.location + 1 + (indent as NSString).length, length: 0))
        }
        if let item = ListItem(line) {
            guard column >= (item.prefix as NSString).length else { return nil }
            if isBlank(item.content) {
                // 空的一条：有缩进就退一级，没有就结束列表。
                if !item.indent.isEmpty, let edit = indent(in: text, selection: selection, outdent: true), !edit.replacement.isEmpty || edit.range.length > 0 { return edit }
                doc.lines[index] = item.quote
                return .between(text, doc.text, selection: NSRange(location: doc.location(line: index, column: .max), length: 0))
            }
            var next = item
            if let number = item.number { next.number = number + 1 }
            if !item.task.isEmpty { next.task = "[ ] " }
            next.content = String(after.drop { $0 == " " })
            doc.lines[index] = before
            doc.lines.insert(next.line, at: index + 1)
            renumber(&doc.lines, from: index + 1)
            let caret = (ListItem(doc.lines[index + 1])?.prefix ?? next.prefix) as NSString
            return .between(text, doc.text, selection: NSRange(location: doc.location(line: index + 1, column: caret.length), length: 0))
        }
        let quote = quotePrefix(line)
        guard !quote.isEmpty, column >= (quote as NSString).length else { return nil }
        if isBlank(String(line.dropFirst(quote.count))) {
            doc.lines[index] = ""
            return .between(text, doc.text, selection: NSRange(location: doc.location(line: index, column: 0), length: 0))
        }
        let prefix = quote.hasSuffix(" ") ? quote : quote + " "
        return TextEdit(range: selection, replacement: "\n" + prefix, selection: NSRange(location: selection.location + 1 + (prefix as NSString).length, length: 0))
    }

    /// 从 start 这一条往后，把同一级的有序编号接着排下去，遇到别的内容停下。
    private static func renumber(_ lines: inout [String], from start: Int) {
        guard let first = ListItem(lines[start]), var number = first.number else { return }
        var blanks = 0
        for index in (start + 1)..<max(start + 1, lines.count) {
            if isBlank(lines[index]) {
                blanks += 1
                if blanks > 1 { return }
                continue
            }
            guard var item = ListItem(lines[index]) else {
                // 缩进的续行属于上一条，跳过；顶格的普通文字说明列表结束了。
                if lines[index].hasPrefix(" ") || lines[index].hasPrefix("\t") { blanks = 0; continue }
                return
            }
            blanks = 0
            if item.indentWidth > first.indentWidth { continue }
            guard item.indentWidth == first.indentWidth, item.number != nil, item.delimiter == first.delimiter else { return }
            number += 1
            item.number = number
            lines[index] = item.line
        }
    }

    /// Tab / ⇧Tab：列表项（连同它的子项）调一级，代码块里加减四个空格。返回 nil 表示不在这两种地方。
    static func indent(in text: String, selection: NSRange, outdent: Bool) -> TextEdit? {
        var doc = Lines(text)
        let range = doc.range(of: selection)
        let start = doc.position(selection.location), end = doc.position(NSMaxRange(selection))
        let old = doc.lines

        func finish() -> TextEdit {
            func moved(_ point: (line: Int, column: Int)) -> Int {
                let shift = (doc.lines[point.line] as NSString).length - (old[point.line] as NSString).length
                return doc.location(line: point.line, column: max(0, point.column + shift))
            }
            let from = moved(start)
            return .between(text, doc.text, selection: NSRange(location: from, length: max(0, moved(end) - from)))
        }

        if codeLines(doc.lines)[range.lowerBound] {
            if range.count == 1, !outdent {
                return TextEdit(range: selection, replacement: "    ", selection: NSRange(location: selection.location + 4, length: 0))
            }
            for index in range where !isBlank(doc.lines[index]) {
                doc.lines[index] = outdent ? String(doc.lines[index].dropFirst(min(4, doc.lines[index].prefix { $0 == " " }.count))) : "    " + doc.lines[index]
            }
            return finish()
        }
        guard let item = ListItem(doc.lines[range.lowerBound]) else { return nil }
        let unchanged = TextEdit(range: NSRange(location: selection.location, length: 0), replacement: "", selection: selection)

        // 往上找同级或上级的那一条。
        var reference: ListItem?
        for index in stride(from: range.lowerBound - 1, through: 0, by: -1) {
            guard let candidate = ListItem(doc.lines[index]) else {
                if isBlank(doc.lines[index]) || doc.lines[index].hasPrefix(" ") { continue }
                break
            }
            if candidate.indentWidth < item.indentWidth || (!outdent && candidate.indentWidth == item.indentWidth) { reference = candidate; break }
        }
        let target: Int
        if outdent {
            guard item.indentWidth > 0 else { return unchanged }
            target = reference?.indentWidth ?? 0
        } else {
            // 第一条没有「上一条」可以挂，已经是下级的也不能再深。
            guard let reference, reference.indentWidth == item.indentWidth else { return unchanged }
            target = reference.contentColumn
        }
        let delta = target - item.indentWidth
        var last = range.upperBound
        while last + 1 < doc.lines.count, let next = ListItem(doc.lines[last + 1]), next.indentWidth > item.indentWidth { last += 1 }
        for index in range.lowerBound...last where !isBlank(doc.lines[index]) {
            let line = doc.lines[index]
            let quote = ListItem(line)?.quote ?? ""
            let rest = line.dropFirst(quote.count)
            let space = rest.prefix { $0 == " " || $0 == "\t" }
            let width = space.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
            doc.lines[index] = quote + String(repeating: " ", count: max(0, width + delta)) + rest.dropFirst(space.count)
        }
        // 编号：调完级的这一条接着同级的往下数，没有同级就从 1 开始；后面的跟着重排。
        if var moved = ListItem(doc.lines[range.lowerBound]), moved.number != nil {
            moved.number = (siblingNumber(before: range.lowerBound, width: target, in: doc.lines) ?? 0) + 1
            doc.lines[range.lowerBound] = moved.line
            renumber(&doc.lines, from: range.lowerBound)
        }
        if !outdent, last + 1 < doc.lines.count, var next = ListItem(doc.lines[last + 1]), next.number != nil, next.indentWidth == item.indentWidth {
            next.number = (siblingNumber(before: last + 1, width: next.indentWidth, in: doc.lines) ?? 0) + 1
            doc.lines[last + 1] = next.line
            renumber(&doc.lines, from: last + 1)
        }
        return finish()
    }

    private static func siblingNumber(before start: Int, width: Int, in lines: [String]) -> Int? {
        for index in stride(from: start - 1, through: 0, by: -1) {
            guard let item = ListItem(lines[index]) else {
                if isBlank(lines[index]) || lines[index].hasPrefix(" ") { continue }
                return nil
            }
            if item.indentWidth == width { return item.number }
            if item.indentWidth < width { return nil }
        }
        return nil
    }

    // MARK: - 插入

    /// 单独成块的内容：前后各空一行。光标在空行就放在那里，否则放在当前行后面；选中了文字就换掉选中的。
    /// inner 是插入后要选中的部分（相对 block 开头）。
    static func insertBlock(_ block: String, inner: NSRange, in text: String, selection: NSRange) -> TextEdit {
        let source = text as NSString
        var range = selection
        if selection.length == 0 {
            var start = 0, end = 0
            source.getLineStart(&start, end: nil, contentsEnd: &end, for: selection)
            range = isBlank(source.substring(with: NSRange(location: start, length: end - start)))
                ? NSRange(location: start, length: end - start) : NSRange(location: end, length: 0)
        }
        let before = source.substring(to: range.location), after = source.substring(from: NSMaxRange(range))
        let lead = before.isEmpty || before.hasSuffix("\n\n") || before == "\n" ? "" : (before.hasSuffix("\n") ? "\n" : "\n\n")
        let tail = after.isEmpty ? "\n" : (after.hasPrefix("\n\n") ? "" : (after.hasPrefix("\n") ? "\n" : "\n\n"))
        return TextEdit(range: range, replacement: lead + block + tail,
                        selection: NSRange(location: range.location + (lead as NSString).length + inner.location, length: inner.length))
    }

    /// 代码块。选中的文字放进去；里面已有 ``` 时外面用更长的。
    static func insertCodeBlock(in text: String, selection: NSRange, language: String) -> TextEdit {
        let selected = wholeLines(text, selection)
        let body = (text as NSString).substring(with: selected).trimmingCharacters(in: .newlines)
        var count = 3
        while body.contains(String(repeating: "`", count: count)) { count += 1 }
        let fence = String(repeating: "`", count: count)
        let head = fence + language + "\n"
        return insertBlock(head + body + "\n" + fence, inner: NSRange(location: (head as NSString).length, length: (body as NSString).length), in: text, selection: selected)
    }

    static func insertMath(in text: String, selection: NSRange) -> TextEdit {
        let body = (text as NSString).substring(with: selection).trimmingCharacters(in: .whitespacesAndNewlines)
        return insertBlock("$$\n\(body)\n$$", inner: NSRange(location: 3, length: (body as NSString).length), in: text, selection: selection)
    }

    /// 提示框：kind 是 NOTE、TIP、IMPORTANT、WARNING、CAUTION。
    static func insertAlert(_ kind: String, in text: String, selection: NSRange) -> TextEdit {
        let selected = wholeLines(text, selection)
        let body = (text as NSString).substring(with: selected).trimmingCharacters(in: .newlines)
        let quoted = body.components(separatedBy: "\n").map { $0.isEmpty ? ">" : "> " + $0 }.joined(separator: "\n")
        let head = "> [!\(kind)]\n"
        let content = body.isEmpty ? "> " : quoted
        let inner = body.isEmpty ? NSRange(location: (head as NSString).length + 2, length: 0) : NSRange(location: (head as NSString).length, length: (quoted as NSString).length)
        return insertBlock(head + content, inner: inner, in: text, selection: selected)
    }

    static func insertRule(in text: String, selection: NSRange) -> TextEdit {
        let caret = NSRange(location: NSMaxRange(selection), length: 0)
        var edit = insertBlock("---", inner: NSRange(location: 3, length: 0), in: text, selection: caret)
        // 光标放到下面一行，接着写。
        let result = edit.applied(to: text) as NSString
        var location = edit.selection.location
        while location < result.length, result.character(at: location) == 0x0A, location < edit.selection.location + 2 { location += 1 }
        edit.selection = NSRange(location: location, length: 0)
        return edit
    }

    static func insertTable(rows: Int, columns: Int, in text: String, selection: NSRange) -> TextEdit {
        let caret = NSRange(location: NSMaxRange(selection), length: 0)
        let header = "| " + (1...columns).map { "标题 \($0)" }.joined(separator: " | ") + " |"
        let rule = "|" + String(repeating: " --- |", count: columns)
        let row = "|" + String(repeating: "  |", count: columns)
        let block = ([header, rule] + Array(repeating: row, count: max(1, rows - 1))).joined(separator: "\n")
        return insertBlock(block, inner: NSRange(location: 2, length: ("标题 1" as NSString).length), in: text, selection: caret)
    }

    /// 选中的是网址就当地址，选中的是文字就当链接文字；剪贴板里有网址时直接填上。
    static func insertLink(in text: String, selection: NSRange, address: String? = nil) -> TextEdit {
        let selected = (text as NSString).substring(with: selection)
        if isWebAddress(selected) {
            return TextEdit(range: selection, replacement: "[](\(selected))", selection: NSRange(location: selection.location + 1, length: 0))
        }
        let label = selected.replacingOccurrences(of: "\n", with: " ")
        let head = "[\(label)]("
        let address = address ?? ""
        let caret = selection.location + (head as NSString).length
        // 没选文字：先填文字；选了文字：选中地址，方便直接改。
        let after = label.isEmpty ? NSRange(location: selection.location + 1, length: 0) : NSRange(location: caret, length: (address as NSString).length)
        return TextEdit(range: selection, replacement: head + address + ")", selection: after)
    }

    static func insertImages(_ names: [String], in text: String, selection: NSRange) -> TextEdit {
        let references = names.map { name in
            // 地址里有空格、括号时用尖括号包起来。
            let address = name.contains { " ()<>".contains($0) } ? "<\(name)>" : name
            return "![](\(address))"
        }
        let block = references.joined(separator: "\n\n")
        return insertBlock(block, inner: NSRange(location: 2, length: 0), in: text, selection: selection)
    }

    /// 脚注：光标处插编号，文末加一条，光标放到文末写内容。
    static func insertFootnote(in text: String, selection: NSRange) -> TextEdit {
        let pattern = try! NSRegularExpression(pattern: "\\[\\^(\\d+)\\]")
        let source = text as NSString
        let used = pattern.matches(in: text, range: NSRange(location: 0, length: source.length)).compactMap { Int(source.substring(with: $0.range(at: 1))) }
        let number = (used.max() ?? 0) + 1
        let caret = NSMaxRange(selection)
        var result = source.replacingCharacters(in: NSRange(location: caret, length: 0), with: "[^\(number)]")
        while result.hasSuffix("\n") { result.removeLast() }
        // 文末已经是脚注就紧接着写，否则空一行。
        let lastLine = result.components(separatedBy: "\n").last ?? ""
        result += (lastLine.hasPrefix("[^") && lastLine.contains("]:") ? "\n" : "\n\n") + "[^\(number)]: "
        return .between(text, result, selection: NSRange(location: (result as NSString).length, length: 0))
    }

    private static func wholeLines(_ text: String, _ selection: NSRange) -> NSRange {
        guard selection.length > 0 else { return selection }
        let doc = Lines(text)
        let range = doc.range(of: selection)
        let start = doc.location(line: range.lowerBound, column: 0)
        return NSRange(location: start, length: doc.location(line: range.upperBound, column: .max) - start)
    }

    // MARK: - 表格

    private static let tableRule = try! NSRegularExpression(pattern: "^[ \\t]*\\|?[ \\t]*:?-+:?[ \\t]*(?:\\|[ \\t]*:?-+:?[ \\t]*)*\\|?[ \\t]*$")

    private static func isTableRule(_ line: String) -> Bool {
        line.contains("|") && tableRule.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) != nil
    }

    /// 光标所在表格的行范围（含标题行和分隔行）。
    static func table(_ lines: [String], around index: Int) -> ClosedRange<Int>? {
        guard lines[index].contains("|"), !codeLines(lines)[index] else { return nil }
        var first = index, last = index
        while first > 0, lines[first - 1].contains("|") { first -= 1 }
        while last + 1 < lines.count, lines[last + 1].contains("|") { last += 1 }
        guard let rule = (first...last).first(where: { isTableRule(lines[$0]) }), rule > first else { return nil }
        let top = rule - 1
        return index >= top ? top...last : nil
    }

    /// 一行表格的每一格：内容（去掉两边空格）在这一行里的范围。\| 和行内代码里的 | 不算分隔。
    static func cells(_ line: String) -> [NSRange] {
        let source = line as NSString
        var bars: [Int] = []
        var inCode = false
        var index = 0
        while index < source.length {
            switch source.character(at: index) {
            case 0x5C: index += 1
            case 0x60: inCode.toggle()
            case 0x7C where !inCode: bars.append(index)
            default: break
            }
            index += 1
        }
        let start = source.length - (line.drop { $0 == " " || $0 == "\t" } as Substring).utf16.count
        var edges = bars
        if bars.first != start { edges.insert(start - 1, at: 0) }
        let trailing = bars.last.map { isBlank(source.substring(from: $0 + 1)) } ?? false
        if !trailing || edges.count < 2 { edges.append(source.length) }
        return zip(edges, edges.dropFirst()).map { left, right in
            var from = left + 1, to = right
            while from < to, source.character(at: from) == 0x20 { from += 1 }
            while to > from, source.character(at: to - 1) == 0x20 { to -= 1 }
            // 空格子：光标放在两条竖线中间。
            return from == to ? NSRange(location: min(left + 2, right), length: 0) : NSRange(location: from, length: to - from)
        }
    }

    /// 表格里按 Tab / ⇧Tab：选中下一格 / 上一格；最后一格再按 Tab 加一行。不在表格里返回 nil。
    static func moveCell(in text: String, selection: NSRange, backwards: Bool) -> TextEdit? {
        var doc = Lines(text)
        let (index, column) = doc.position(selection.location)
        guard let table = table(doc.lines, around: index) else { return nil }
        let rows = table.filter { !isTableRule(doc.lines[$0]) }
        let columns = cells(doc.lines[table.lowerBound]).count
        var row = index, cell: Int
        if isTableRule(doc.lines[index]) {
            row = backwards ? table.lowerBound : index
            cell = backwards ? columns : columns - 1
        } else {
            cell = cells(doc.lines[index]).lastIndex { $0.location <= column } ?? 0
        }
        cell += backwards ? -1 : 1
        if cell < 0 {
            guard let previous = rows.last(where: { $0 < row }) else { return TextEdit(range: NSRange(location: selection.location, length: 0), replacement: "", selection: selection) }
            row = previous
            cell = cells(doc.lines[row]).count - 1
        } else if cell >= cells(doc.lines[row]).count || isTableRule(doc.lines[row]) {
            if let next = rows.first(where: { $0 > row }) {
                row = next
            } else {
                row = table.upperBound + 1
                doc.lines.insert("|" + String(repeating: "  |", count: columns), at: row)
            }
            cell = 0
        }
        let target = cells(doc.lines[row])[cell]
        return .between(text, doc.text, selection: NSRange(location: doc.location(line: row, column: target.location), length: target.length))
    }

    /// 对齐表格：每列补空格到一样宽。width 量一段文字有几个空格宽（编辑区按实际字体量，中文才对得齐）。
    static func alignTable(in text: String, selection: NSRange, width: (String) -> Double = defaultWidth) -> TextEdit? {
        var doc = Lines(text)
        let (index, _) = doc.position(selection.location)
        guard let table = table(doc.lines, around: index) else { return nil }
        let content = table.map { row in cells(doc.lines[row]).map { (doc.lines[row] as NSString).substring(with: $0) } }
        let columns = content.map(\.count).max() ?? 0
        let ruleRow = table.first { isTableRule(doc.lines[$0]) }! - table.lowerBound
        var widths = Array(repeating: 3.0, count: columns)
        for (row, cells) in content.enumerated() where row != ruleRow {
            for (column, cell) in cells.enumerated() { widths[column] = max(widths[column], width(cell)) }
        }
        let currentCell = cells(doc.lines[index]).lastIndex { $0.location <= doc.position(selection.location).column } ?? 0
        for (row, cells) in content.enumerated() {
            let line = (0..<columns).map { column -> String in
                let cell = column < cells.count ? cells[column] : ""
                let total = Int(widths[column].rounded(.up))
                if row == ruleRow {
                    let left = cell.hasPrefix(":"), right = cell.hasSuffix(":")
                    return (left ? ":" : "-") + String(repeating: "-", count: max(1, total - 2)) + (right ? ":" : "-")
                }
                return cell + String(repeating: " ", count: max(0, Int((widths[column] - width(cell)).rounded())))
            }
            doc.lines[table.lowerBound + row] = "| " + line.joined(separator: " | ") + " |"
        }
        let target = cells(doc.lines[index])[min(currentCell, columns - 1)]
        return .between(text, doc.text, selection: NSRange(location: doc.location(line: index, column: NSMaxRange(target)), length: 0))
    }

    /// 中文、全角算两个空格宽。
    static func defaultWidth(_ text: String) -> Double {
        text.unicodeScalars.reduce(0) { total, scalar in
            let wide = (0x1100...0x115F).contains(scalar.value) || (0x2E80...0xA4CF).contains(scalar.value) || (0xAC00...0xD7A3).contains(scalar.value)
                || (0xF900...0xFAFF).contains(scalar.value) || (0xFE30...0xFE6F).contains(scalar.value) || (0xFF00...0xFF60).contains(scalar.value)
                || (0x1F300...0x1FAFF).contains(scalar.value) || (0x20000...0x3FFFD).contains(scalar.value)
            return total + (wide ? 2 : 1)
        }
    }

    // MARK: - 粘贴

    static func isWebAddress(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace), let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() else { return false }
        return ["http", "https", "mailto"].contains(scheme) && trimmed.count > scheme.count + 3
    }

    /// 选中文字后粘贴网址：变成链接。
    static func pasteAddress(_ address: String, in text: String, selection: NSRange) -> TextEdit? {
        let selected = (text as NSString).substring(with: selection)
        guard selection.length > 0, isWebAddress(address), !selected.contains("\n"), !isWebAddress(selected) else { return nil }
        let link = "[\(selected)](\(address.trimmingCharacters(in: .whitespacesAndNewlines)))"
        return TextEdit(range: selection, replacement: link, selection: NSRange(location: selection.location + (link as NSString).length, length: 0))
    }

    /// 整段外面包了一层 ```markdown（从 AI 聊天里复制常见）：去掉外层。里面的代码块两两配对才动，拿不准就返回 nil。
    static func unwrapOuterFence(_ text: String) -> String? {
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        while let last = lines.last, isBlank(last) { lines.removeLast() }
        while let first = lines.first, isBlank(first) { lines.removeFirst() }
        guard lines.count >= 3 else { return nil }
        let head = lines[0].trimmingCharacters(in: .whitespaces)
        guard let mark = head.first, mark == "`" || mark == "~" else { return nil }
        let count = head.prefix { $0 == mark }.count
        guard count >= 3, ["markdown", "md"].contains(head.dropFirst(count).trimmingCharacters(in: .whitespaces).lowercased()) else { return nil }
        let tail = lines[lines.count - 1].trimmingCharacters(in: .whitespaces)
        guard tail.count >= count, tail.allSatisfy({ $0 == mark }) else { return nil }
        let inner = Array(lines[1..<(lines.count - 1)])
        var isOpen = false
        for line in inner {
            let body = line.drop { $0 == " " || $0 == "\t" || $0 == ">" }
            let run = body.prefix { $0 == mark }.count
            guard run >= 3 else { continue }
            let hasInfo = !body.dropFirst(run).allSatisfy(\.isWhitespace)
            if isOpen, hasInfo { return nil }
            isOpen.toggle()
        }
        return isOpen ? nil : inner.joined(separator: "\n")
    }

    // MARK: - 状态

    static func state(in text: String, selection: NSRange) -> State {
        let source = text as NSString
        guard NSMaxRange(selection) <= source.length else { return State() }
        let doc = Lines(text)
        let index = doc.position(selection.location).line
        let line = doc.lines[index]
        var state = State()
        if codeLines(doc.lines)[index] {
            state.isInCodeBlock = true
            return state
        }
        let quote = quotePrefix(line)
        state.isQuote = !quote.isEmpty
        state.heading = headingLevel(String(line.dropFirst(quote.count)))
        state.list = ListItem(line)?.kind
        state.isInTable = table(doc.lines, around: index) != nil
        for style in Inline.allCases {
            if selection.length > 0, let range = trimmed(source, selection), isActive(style, run: wrapping(style, source, range).run) {
                state.inline.insert(style)
            } else if let span = span(style, source, at: selection.location), NSMaxRange(selection) <= NSMaxRange(span.outer) {
                state.inline.insert(style)
            }
        }
        // 「***粗斜体***」：两种都算。
        if let span = span(.bold, source, at: selection.location), span.outer.location > 0, source.character(at: span.outer.location - 1) == 0x2A { state.inline.insert(.italic) }
        return state
    }

    /// 文档标题：开头 YAML 的 title，其次第一个标题，再次第一行文字。草稿列表和导出文件名用。
    static func title(of text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        var body = lines[...]
        if lines.first?.trimmingCharacters(in: .whitespaces) == "---", let end = lines.dropFirst().firstIndex(where: { ["---", "..."].contains($0.trimmingCharacters(in: .whitespaces)) }) {
            if let line = lines[1..<end].first(where: { $0.lowercased().hasPrefix("title:") }) {
                let value = line.dropFirst(6).trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'"))
                if !value.isEmpty { return value }
            }
            body = lines[(end + 1)...]
        }
        let code = codeLines(Array(body))
        let candidates = zip(body, code).filter { !$0.1 }.map(\.0)
        let line = candidates.first { (1...2).contains(headingLevel($0)) } ?? candidates.first { !isBlank($0) } ?? ""
        return plain(line)
    }

    /// 去掉一行里的标记，只留文字。
    static func plain(_ line: String) -> String {
        var text = line.replacingOccurrences(of: "^[ \\t>]*(?:#{1,6}[ \\t]+|[-*+][ \\t]+(?:\\[[ xX]\\][ \\t]+)?|\\d+[.)][ \\t]+)?", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "!?\\[([^\\]]*)\\]\\([^)]*\\)", with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: "\\*\\*|~~|`|(?<!\\w)[*_]|[*_](?!\\w)", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "[ \\t]+#+[ \\t]*$", with: "", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespaces)
    }
}
