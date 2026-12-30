import AppKit
import Carbon.HIToolbox
import Foundation
import SwiftUI
import Testing
@testable import SyTools

/// 测试用的工具：结果由闭包决定。
private struct StubTool: LauncherTool {
    let id: String
    let name: String
    var keywords: [String] = []
    var isEnterable = false
    var root: (String) -> [LauncherItem] = { _ in [] }
    var inside: (String) -> [LauncherItem] = { _ in [] }
    var fallback: (String) -> [LauncherItem] = { _ in [] }

    var icon: LauncherItem.Icon { .symbol("star", .gray) }

    func rootSections(for query: String, context: LauncherContext) -> [LauncherSection] {
        [LauncherSection(id: id, title: name, items: root(query))]
    }

    func toolSections(for query: String, context: LauncherContext) -> [LauncherSection] {
        [LauncherSection(id: id + ".inside", title: nil, items: inside(query))]
    }

    func fallbackItems(for query: String, context: LauncherContext) -> [LauncherItem] {
        fallback(query)
    }
}

private func row(_ id: String, score: Double = 50, perform: @escaping () -> Void = {}, copy: String? = nil) -> LauncherItem {
    LauncherItem(id: id, title: id, icon: .symbol("circle", .gray), score: score, perform: perform, copyText: copy)
}

@Suite("启动器：工具、关键词、兜底项、操作列表")
struct LauncherModelTests {
    private func makeModel(_ tools: [LauncherTool]) -> LauncherModel {
        let model = LauncherModel(tools: tools)
        model.prepareForPresentation(context: LauncherContext())
        return model
    }

    private var bookmarks: StubTool {
        StubTool(
            id: "bookmarks", name: "书签", keywords: ["sq", "bm"], isEnterable: true,
            root: { query in query.isEmpty ? [row("recent")] : [row("b:" + query, score: 60)] },
            inside: { query in [row("inside:" + query)] }
        )
    }

    private var commands: StubTool {
        StubTool(id: "commands", name: "命令", keywords: ["cmd"], root: { query in query.isEmpty ? [] : [row("c:" + query, score: 90)] })
    }

    private var search: StubTool {
        StubTool(id: "search", name: "搜索", fallback: { [row("fallback:" + $0)] })
    }

    @Test func keywordPrefixNeedsExactKeywordAndSpace() throws {
        let tools: [LauncherTool] = [bookmarks, commands]
        let match = try #require(LauncherModel.keywordPrefix(of: "sq github", in: tools))
        #expect(match.0.id == "bookmarks")
        #expect(match.1 == "github")
        #expect(LauncherModel.keywordPrefix(of: "  BM   foo bar  ", in: tools)?.1 == "foo bar")
        #expect(LauncherModel.keywordPrefix(of: "书签 abc", in: tools)?.0.id == "bookmarks")
        #expect(LauncherModel.keywordPrefix(of: "sq ", in: tools)?.1 == "")
        #expect(LauncherModel.keywordPrefix(of: "sq", in: tools) == nil)
        #expect(LauncherModel.keywordPrefix(of: "sqx abc", in: tools) == nil)
        // 不能进入的工具（命令）不认关键词。
        #expect(LauncherModel.keywordPrefix(of: "cmd abc", in: tools) == nil)
    }

    @Test func rootOrderKeywordRowFirstFallbackLast() {
        let model = makeModel([bookmarks, commands, search])
        model.query = "sq github"
        let ids = model.sections.map(\.id)
        #expect(ids.first == "keyword")
        #expect(ids.last == "fallback")
        // 中间按最佳匹配排序：命令 90 分排在书签 60 分前面。
        let middle = Array(ids.dropFirst().dropLast())
        #expect(middle.firstIndex(of: "commands")! < middle.firstIndex(of: "bookmarks")!)
        #expect(model.selectedID == "keyword:bookmarks")
        #expect(model.sections.last?.title == "用「sq github」")
    }

    @Test func emptyRootHasNoFallbackOrToolEntries() {
        let model = makeModel([bookmarks, commands, search])
        #expect(model.items.map(\.id) == ["recent"])
    }

    @Test func toolEntryMatchesNameKeywordsAndPinyin() {
        let model = makeModel([bookmarks, commands])
        for query in ["书签", "sq", "shuqian", "bm"] {
            model.query = query
            #expect(model.items.contains { $0.id == "tool:bookmarks" }, "\(query)")
        }
        // 不能进入的工具不出现在「工具」分组。
        model.query = "命令"
        #expect(!model.items.contains { $0.id == "tool:commands" })
    }

    @Test func exactToolKeywordRanksFirstSoTabEnters() {
        // 「sq」同时前缀匹配到一个满分书签（SQLPub）：工具入口仍然排第一，直接按 Tab 进入。
        let content = StubTool(id: "content", name: "内容", root: { [row("SQLPub:" + $0, score: 100)] })
        let model = makeModel([content, bookmarks])
        model.query = "sq"
        #expect(model.selectedID == "tool:bookmarks")
        #expect(model.enterSelected())
        #expect(model.activeToolID == "bookmarks")
        // 不是完全一致时按普通匹配分数排（这里内容的满分排前面）。
        model.exitTool()
        model.query = "shuq"
        #expect(model.selectedID == "SQLPub:shuq")
    }

    @Test func enterAndExitRestoresRootQuery() {
        let model = makeModel([bookmarks, commands])
        model.query = "sq"
        let entry = model.items.first { $0.id == "tool:bookmarks" }
        model.activate(entry)
        #expect(model.activeToolID == "bookmarks")
        #expect(model.query == "")
        #expect(model.items.map(\.id) == ["inside:"])

        model.query = "swift"
        #expect(model.items.map(\.id) == ["inside:swift"])

        model.exitTool()
        #expect(model.activeToolID == nil)
        #expect(model.query == "sq")
    }

    @Test func keywordRowCarriesInputIntoTool() {
        let model = makeModel([bookmarks])
        model.query = "bm hello world"
        model.activate()
        #expect(model.activeToolID == "bookmarks")
        #expect(model.query == "hello world")
        #expect(model.items.map(\.id) == ["inside:hello world"])
    }

    @Test func tabEntersOnlyWhenRowSupportsIt() {
        var dismissed = 0
        let model = makeModel([bookmarks, commands])
        model.onDismiss = { dismissed += 1 }
        model.query = "cmd"
        model.selectedID = "c:cmd"
        #expect(model.enterSelected() == false)
        #expect(model.activeToolID == nil)

        // 只有 tabEntry 的行：↩ 执行自己的动作，Tab 进入工具。
        var tabRow = row("translate-preview")
        tabRow.tabEntry = ToolEntry(toolID: "bookmarks", input: "carried")
        let tool = StubTool(id: "x", name: "x", root: { _ in [tabRow] })
        let model2 = makeModel([bookmarks, tool])
        model2.query = "anything"
        model2.selectedID = "translate-preview"
        #expect(model2.enterSelected())
        #expect(model2.activeToolID == "bookmarks")
        #expect(model2.query == "carried")
        #expect(dismissed == 0)
    }

    @Test func presentationResetsToRootOrEntersTool() {
        let model = makeModel([bookmarks])
        model.enterTool(ToolEntry(toolID: "bookmarks", input: "x"))
        model.prepareForPresentation(context: LauncherContext())
        #expect(model.activeToolID == nil)
        #expect(model.query == "")

        model.prepareForPresentation(context: LauncherContext(), entering: ToolEntry(toolID: "bookmarks"))
        #expect(model.activeToolID == "bookmarks")
        // 不能进入的工具：留在根搜索。
        model.prepareForPresentation(context: LauncherContext(), entering: ToolEntry(toolID: "nope"))
        #expect(model.activeToolID == nil)
    }

    @Test func actionListFiltersRunsAndRestores() {
        var log: [String] = []
        var copied: [String] = []
        var item = row("target", perform: { log.append("primary") }, copy: "https://example.com")
        item.reveal = { log.append("reveal") }
        item.extraActions = {
            [
                LauncherAction(id: "md", title: "拷贝为 Markdown", symbol: "text", run: .copy("[t](u)")),
                LauncherAction(id: "go", title: "进入书签", symbol: "arrow", run: .enterTool(ToolEntry(toolID: "bookmarks", input: "q"))),
            ]
        }
        let tool = StubTool(id: "t", name: "t", root: { _ in [item, row("other")] })
        let model = makeModel([bookmarks, tool])
        model.copyText = { copied.append($0) }
        var dismissed = 0
        model.onDismiss = { dismissed += 1 }

        model.query = "tar"
        model.selectedID = "target"
        model.showActions()
        #expect(model.actionTarget?.id == "target")
        #expect(model.query == "")
        #expect(model.items.map(\.id) == ["action:primary", "action:reveal", "action:copy", "action:md", "action:go"])
        #expect(model.items.map(\.badge) == ["↩", "⌘↩", "⌘C", nil, nil])
        #expect(model.sections.map(\.title) == ["操作"])

        // 筛选（支持拼音）。
        model.query = "markdown"
        #expect(model.items.map(\.id) == ["action:md"])
        model.query = "kb"
        #expect(model.items.map(\.id) == ["action:md"])

        // Esc：回到原来的输入和选中项。
        model.hideActions()
        #expect(model.actionTarget == nil)
        #expect(model.query == "tar")
        #expect(model.selectedID == "target")

        // 复制类操作：复制后收起。
        model.showActions()
        model.query = "markdown"
        model.activate()
        #expect(copied == ["[t](u)"])
        #expect(dismissed == 1)

        // 进入工具的操作：不收起面板。
        model.prepareForPresentation(context: LauncherContext())
        model.query = "tar"
        model.selectedID = "target"
        model.showActions()
        model.query = "进入"
        model.activate()
        #expect(model.activeToolID == "bookmarks")
        #expect(model.query == "q")
        #expect(dismissed == 1)

        // ⌘↩ / ⌘C 在操作列表里作用于打开列表的那一行。
        model.prepareForPresentation(context: LauncherContext())
        model.query = "tar"
        model.selectedID = "target"
        model.showActions()
        model.moveSelection(by: 2)
        model.revealSelected()
        #expect(log == ["reveal"])
    }
}

@Suite("全局快捷键：保存、清除、重复")
struct HotKeyManagerTests {
    private final class FakeCenter {
        var registered: [UInt32: KeyCombo] = [:]
        var next: UInt32 = 1
        var occupied: Set<KeyCombo> = []

        func register(_ combo: KeyCombo, _ action: @escaping () -> Void) -> UInt32? {
            guard !occupied.contains(combo) else { return nil }
            defer { next += 1 }
            registered[next] = combo
            return next
        }

        func unregister(_ token: UInt32) { registered[token] = nil }
    }

    /// 内存里的快捷键设置。
    private final class MemoryStorage {
        var values: [String: String] = [:]
        var storage: HotKeyStorage {
            HotKeyStorage(read: { self.values[$0] }, write: { self.values[$0] = $1 })
        }
    }

    private let comboA = KeyCombo(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(optionKey))
    private let comboD = KeyCombo(keyCode: UInt32(kVK_ANSI_D), modifiers: UInt32(optionKey))

    private func definitions() -> [HotKeyDefinition] {
        [
            HotKeyDefinition(id: HotKeyManager.launcherID, group: "启动器", title: "打开启动器", defaultCombo: .defaultLauncher) {},
            HotKeyDefinition(id: "a", group: "书签", title: "A", defaultCombo: comboA) {},
            HotKeyDefinition(id: "none", group: "书签", title: "没有默认", defaultCombo: nil) {},
        ]
    }

    @Test func defaultsClearingAndPersistence() {
        let memory = MemoryStorage()
        let center = FakeCenter()
        let manager = HotKeyManager(storage: memory.storage, register: center.register, unregister: center.unregister)
        manager.define(definitions())
        #expect(manager.combo(for: HotKeyManager.launcherID) == .defaultLauncher)
        #expect(manager.combo(for: "a") == comboA)
        #expect(manager.combo(for: "none") == nil)
        #expect(Set(center.registered.values) == [.defaultLauncher, comboA])

        manager.setCombo(nil, for: "a")
        manager.setCombo(comboD, for: "none")
        #expect(Set(center.registered.values) == [.defaultLauncher, comboD])
        // 启动器沿用原来的存储键，其他的用 hotKey.<id>；清除存成空字符串。
        #expect(memory.values[SettingsKey.hotKey("a")] == "")
        #expect(memory.values[SettingsKey.hotKey("none")] == comboD.rawValue)
        #expect(memory.values[SettingsKey.launcherHotKey] == nil)

        let reloaded = HotKeyManager(storage: memory.storage, register: center.register, unregister: center.unregister)
        reloaded.define(definitions())
        #expect(reloaded.combo(for: "a") == nil)
        #expect(reloaded.combo(for: "none") == comboD)
    }

    @Test func duplicatesAndOccupiedCombosFail() {
        let center = FakeCenter()
        let manager = HotKeyManager(storage: MemoryStorage().storage, register: center.register, unregister: center.unregister)
        manager.define(definitions())
        manager.setCombo(comboA, for: "none")
        // 排在前面的「A」注册成功，后面重复的失败并能查到和谁重复。
        #expect(manager.failedIDs == ["none"])
        #expect(manager.duplicate(of: "none")?.id == "a")

        center.occupied = [.defaultLauncher]
        manager.pause()
        manager.resume()
        #expect(manager.failedIDs == [HotKeyManager.launcherID, "none"])
        #expect(manager.duplicate(of: HotKeyManager.launcherID) == nil)
    }

    @Test func pauseUnregistersEverything() {
        let center = FakeCenter()
        let manager = HotKeyManager(storage: MemoryStorage().storage, register: center.register, unregister: center.unregister)
        manager.define(definitions())
        manager.pause()
        #expect(center.registered.isEmpty)
        // 暂停期间改设置：恢复时才注册。
        manager.setCombo(comboD, for: "none")
        #expect(center.registered.isEmpty)
        manager.resume()
        #expect(Set(center.registered.values) == [.defaultLauncher, comboA, comboD])
    }
}

@Suite("网页搜索兜底")
struct WebSearchTests {
    @Test func searchURLsEncodeQuery() {
        #expect(WebSearchEngine.google.searchURL(for: "swift 测试 &")?.absoluteString == "https://www.google.com/search?q=swift%20%E6%B5%8B%E8%AF%95%20%26")
        #expect(WebSearchEngine.baidu.searchURL(for: "a b")?.absoluteString == "https://www.baidu.com/s?wd=a%20b")
        #expect(WebSearchEngine.bing.searchURL(for: "x")?.absoluteString == "https://www.bing.com/search?q=x")
        #expect(WebSearchEngine.duckDuckGo.searchURL(for: "x")?.absoluteString == "https://duckduckgo.com/?q=x")
    }
}
