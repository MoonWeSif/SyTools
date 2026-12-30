import Foundation
import Testing
@testable import SyTools

/// 用「‹›」标出选区，「¦」标出光标，读写都直观。
private func parse(_ marked: String) -> (text: String, selection: NSRange) {
    let source = marked as NSString
    let caret = source.range(of: "¦")
    if caret.location != NSNotFound {
        return (source.replacingCharacters(in: caret, with: ""), NSRange(location: caret.location, length: 0))
    }
    let start = source.range(of: "‹"), end = source.range(of: "›")
    let text = marked.replacingOccurrences(of: "‹", with: "").replacingOccurrences(of: "›", with: "")
    guard start.location != NSNotFound else { return (text, NSRange(location: 0, length: 0)) }
    return (text, NSRange(location: start.location, length: end.location - start.location - 1))
}

private func show(_ text: String, _ selection: NSRange) -> String {
    let result = NSMutableString(string: text)
    if selection.length == 0 {
        result.insert("¦", at: selection.location)
    } else {
        result.insert("›", at: NSMaxRange(selection))
        result.insert("‹", at: selection.location)
    }
    return result as String
}

private func run(_ marked: String, _ operation: (String, NSRange) -> TextEdit?) -> String? {
    let (text, selection) = parse(marked)
    guard let edit = operation(text, selection) else { return nil }
    return show(edit.applied(to: text), edit.selection)
}

private typealias F = MarkdownFormatting

struct MarkdownFormattingTests {
    @Test("加粗、斜体、删除线、代码：加上和去掉", arguments: [
        (F.Inline.bold, "一‹二三›四", "一**‹二三›**四"),
        (.bold, "一**‹二三›**四", "一‹二三›四"),
        (.bold, "一‹**二三**›四", "一‹二三›四"),
        (.bold, "一‹二三 ›四", "一**‹二三›** 四"),
        (.italic, "‹字›", "*‹字›*"),
        (.italic, "**‹字›**", "***‹字›***"),
        (.italic, "***‹字›***", "**‹字›**"),
        (.bold, "***‹字›***", "*‹字›*"),
        (.italic, "*‹字›*", "‹字›"),
        (.strikethrough, "‹😀›", "~~‹😀›~~"),
        (.code, "‹a`b›", "``‹a`b›``"),
        (.code, "`‹a›`", "‹a›"),
        (.bold, "a¦b", "a**¦**b"),
        (.bold, "a**¦**b", "a¦b"),
        (.bold, "一**二¦三**四", "一二¦三四"),
        (.italic, "一*二¦三*四", "一二¦三四"),
        (.code, "x `ab¦` y", "x ab¦ y"),
    ])
    func inline(style: MarkdownFormatting.Inline, from: String, to: String) {
        #expect(run(from) { F.toggle(style, in: $0, selection: $1) } == to)
    }

    @Test("跨行加粗：逐行加，跳过列表标记和空行；再点一次全部去掉")
    func inlineAcrossLines() {
        let added = run("‹- 一\n\n## 二\n三›") { F.toggle(.bold, in: $0, selection: $1) }
        #expect(added == "- **‹一**\n\n## **二**\n**三›**")
        #expect(added.flatMap { run($0) { F.toggle(.bold, in: $0, selection: $1) } } == "- ‹一\n\n## 二\n三›")
    }

    @Test("标题", arguments: [
        (2, "标¦题", "## 标¦题"), (2, "## 标¦题", "标¦题"), (1, "### 标¦题", "# 标¦题"), (0, "# ‹标›", "‹标›"), (3, "¦", "### ¦"),
    ])
    func heading(level: Int, from: String, to: String) {
        #expect(run(from) { F.setHeading(level, in: $0, selection: $1) } == to)
    }

    @Test("列表和引用的切换", arguments: [
        (F.ListKind.bullet, "一¦", "- 一¦"), (.bullet, "- 一¦", "一¦"), (.task, "- 一¦", "- [ ] 一¦"),
        (.ordered, "- ‹一\n- 二›", "‹1. 一\n2. 二›"), (.ordered, "1. 一\n二¦", "1. 一\n2. 二¦"),
        (.ordered, "‹一\n  二\n  三\n四›", "‹1. 一\n  1. 二\n  2. 三\n2. 四›"),
        (.bullet, "> 引¦", "> - 引¦"), (.bullet, "- [x] 做完¦", "- 做完¦"),
    ])
    func list(kind: MarkdownFormatting.ListKind, from: String, to: String) {
        #expect(run(from) { F.toggleList(kind, in: $0, selection: $1) } == to)
    }

    @Test func quote() {
        #expect(run("‹一\n\n二›") { F.toggleQuote(in: $0, selection: $1) } == "‹> 一\n>\n> 二›")
        #expect(run("‹> 一\n>\n> 二›") { F.toggleQuote(in: $0, selection: $1) } == "‹一\n\n二›")
    }

    @Test("回车接着写列表", arguments: [
        ("- 一¦", "- 一\n- ¦"), ("- 一¦二", "- 一\n- ¦二"), ("* [x] 一¦", "* [x] 一\n* [ ] ¦"),
        ("1. 一¦\n2. 二\n3. 三", "1. 一\n2. ¦\n3. 二\n4. 三"),
        ("1. 一¦\n   续行\n2. 二\n\n正文\n5. 别动", "1. 一\n2. ¦\n   续行\n3. 二\n\n正文\n5. 别动"),
        ("- 一\n- ¦", "- 一\n¦"), ("- 一\n  - ¦", "- 一\n- ¦"),
        ("> 一¦", "> 一\n> ¦"), ("> 一\n> ¦", "> 一\n¦"), ("> - 一¦", "> - 一\n> - ¦"),
        ("```\n  a¦\n```", "```\n  a\n  ¦\n```"),
    ])
    func newline(from: String, to: String) {
        #expect(run(from) { F.newline(in: $0, selection: $1) } == to)
    }

    @Test("这些地方回车不插手", arguments: ["正文¦", "¦- 一", "```\n- 一¦\n```", "---¦", "**加粗**¦", "# 标题¦"])
    func plainNewline(text: String) {
        #expect(run(text) { F.newline(in: $0, selection: $1) } == nil)
    }

    @Test("Tab 调层级，编号跟着重排", arguments: [
        (false, "- 一\n- 二¦", "- 一\n  - 二¦"),
        (false, "1. 一\n2. 二¦\n3. 三", "1. 一\n   1. 二¦\n2. 三"),
        (true, "1. 一\n   1. 二¦\n2. 三", "1. 一\n2. 二¦\n3. 三"),
        (false, "- 一\n- 二¦\n  - 子", "- 一\n  - 二¦\n    - 子"),
        (false, "- 一¦", "- 一¦"), (true, "- 一¦", "- 一¦"),
        (false, "```\na¦\n```", "```\na    ¦\n```"),
        (true, "```\n‹    a\n    b›\n```", "```\n‹a\nb›\n```"),
    ])
    func indent(outdent: Bool, from: String, to: String) {
        #expect(run(from) { F.indent(in: $0, selection: $1, outdent: outdent) } == to)
    }

    @Test("正文里 Tab 不插手")
    func plainTab() {
        #expect(run("正文¦") { F.indent(in: $0, selection: $1, outdent: false) } == nil)
        #expect(run("正文¦") { F.moveCell(in: $0, selection: $1, backwards: false) } == nil)
    }

    @Test("表格里跳格", arguments: [
        (false, "| 甲¦ | 乙 |\n|---|---|\n| 1 | 2 |", "| 甲 | ‹乙› |\n|---|---|\n| 1 | 2 |"),
        (false, "| 甲 | 乙¦ |\n|---|---|\n| 1 | 2 |", "| 甲 | 乙 |\n|---|---|\n| ‹1› | 2 |"),
        (false, "| 甲 | 乙 |\n|---|---|\n| 1 | 2¦ |", "| 甲 | 乙 |\n|---|---|\n| 1 | 2 |\n| ¦ |  |"),
        (true, "| 甲 | 乙 |\n|---|---|\n| 1¦ | 2 |", "| 甲 | ‹乙› |\n|---|---|\n| 1 | 2 |"),
        (true, "| 甲¦ | 乙 |\n|---|---|", "| 甲¦ | 乙 |\n|---|---|"),
        (false, "a¦ | b\n---|---\n1 | 2", "a | ‹b›\n---|---\n1 | 2"),
        (false, "| `a|b`¦ | c \\| d |\n|---|---|", "| `a|b` | ‹c \\| d› |\n|---|---|"),
    ])
    func cells(backwards: Bool, from: String, to: String) {
        #expect(run(from) { F.moveCell(in: $0, selection: $1, backwards: backwards) } == to)
    }

    @Test func alignTable() {
        #expect(run("|名称|数量¦|\n|:-|-:|\n|苹果汁|3|") { F.alignTable(in: $0, selection: $1) }
            == "| 名称   | 数量¦ |\n| :----- | ---: |\n| 苹果汁 | 3    |")
    }

    @Test("整块插入：前后各空一行")
    func blocks() {
        #expect(run("上文¦\n下文") { F.insertCodeBlock(in: $0, selection: $1, language: "swift") } == "上文\n\n```swift\n¦\n```\n\n下文")
        #expect(run("‹let a = 1\nlet b = 2›") { F.insertCodeBlock(in: $0, selection: $1, language: "") } == "```\n‹let a = 1\nlet b = 2›\n```\n")
        #expect(run("‹```\nx\n```›") { F.insertCodeBlock(in: $0, selection: $1, language: "") } == "````\n‹```\nx\n```›\n````\n")
        #expect(run("¦") { F.insertAlert("TIP", in: $0, selection: $1) } == "> [!TIP]\n> ¦\n")
        #expect(run("‹一\n二›") { F.insertAlert("NOTE", in: $0, selection: $1) } == "> [!NOTE]\n‹> 一\n> 二›\n")
        #expect(run("上¦\n下") { F.insertRule(in: $0, selection: $1) } == "上\n\n---\n\n¦下")
        #expect(run("¦") { F.insertTable(rows: 2, columns: 2, in: $0, selection: $1) } == "| ‹标题 1› | 标题 2 |\n| --- | --- |\n|  |  |\n")
        #expect(run("¦") { F.insertMath(in: $0, selection: $1) } == "$$\n¦\n$$\n")
        #expect(run("文字¦\n") { F.insertImages(["图 1.png", "b.png"], in: $0, selection: $1) } == "文字\n\n![¦](<图 1.png>)\n\n![](b.png)\n\n")
    }

    @Test func linksAndFootnotes() {
        #expect(run("看‹这里›") { F.insertLink(in: $0, selection: $1) } == "看[这里](¦)")
        #expect(run("看‹这里›") { F.insertLink(in: $0, selection: $1, address: "https://a.cn") } == "看[这里](‹https://a.cn›)")
        #expect(run("‹https://a.cn›") { F.insertLink(in: $0, selection: $1) } == "[¦](https://a.cn)")
        #expect(run("看‹这里›") { F.pasteAddress("https://a.cn", in: $0, selection: $1) } == "看[这里](https://a.cn)¦")
        #expect(run("看‹这里›") { F.pasteAddress("普通文字", in: $0, selection: $1) } == nil)
        #expect(run("一¦二\n") { F.insertFootnote(in: $0, selection: $1) } == "一[^1]二\n\n[^1]: ¦")
        #expect(run("一[^1]二¦\n\n[^1]: 注") { F.insertFootnote(in: $0, selection: $1) } == "一[^1]二[^2]\n\n[^1]: 注\n[^2]: ¦")
    }

    @Test func outerFence() {
        #expect(F.unwrapOuterFence("```markdown\n# 标题\n\n```swift\nlet a = 1\n```\n\n结尾\n```\n") == "# 标题\n\n```swift\nlet a = 1\n```\n\n结尾")
        #expect(F.unwrapOuterFence("````md\n正文\n````") == "正文")
        // 普通代码块、外层其实早就结束了的，都不动。
        #expect(F.unwrapOuterFence("```swift\nlet a = 1\n```") == nil)
        #expect(F.unwrapOuterFence("```markdown\n一\n```\n\n二\n\n```js\n1\n```") == nil)
        #expect(F.unwrapOuterFence("# 标题\n正文") == nil)
    }

    @Test func stateAtCaret() {
        func state(_ marked: String) -> F.State { let (text, selection) = parse(marked); return F.state(in: text, selection: selection) }
        #expect(state("一**二¦三**").inline == [.bold])
        #expect(state("***二¦三***").inline.isSuperset(of: [.bold, .italic]))
        #expect(state("一**二三**四¦").inline.isEmpty)
        #expect(state("## 标¦题").heading == 2)
        #expect(state("> - [ ] 一¦").list == .task)
        #expect(state("> - [ ] 一¦").isQuote)
        #expect(state("| a¦ |\n|---|").isInTable)
        #expect(state("```\n**a¦**\n```") == F.State(isInCodeBlock: true))
    }

    @Test("标题取 YAML、第一个标题、第一行文字", arguments: [
        ("---\ntitle: \"周报\"\n---\n# 别的", "周报"), ("前言\n\n# **项目** [周报](x) #\n", "项目 周报"),
        ("```\n# 注释\n```\n- 第一行 `代码`", "第一行 代码"), ("\n\n", ""),
    ])
    func title(text: String, expected: String) {
        #expect(F.title(of: text) == expected)
    }

    @Test("只换中间不同的一段，不从表情符号中间切开")
    func minimalEdit() {
        let edit = TextEdit.between("a😀b", "a😁b", selection: NSRange(location: 0, length: 0))
        #expect(edit.range == NSRange(location: 1, length: 2))
        #expect(edit.replacement == "😁")
        #expect(TextEdit.between("aaa", "aaaa", selection: NSRange(location: 0, length: 0)).applied(to: "aaa") == "aaaa")
    }
}
