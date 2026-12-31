import AppKit
import Foundation
import Testing
@testable import SyTools

/// 测试用引擎：按闭包返回，记录调用。
private final class StubEngine: TranslateEngine {
    let id: String
    let name: String
    var isEnabled = true
    var isFreeAndFast = true
    var delay: Duration = .milliseconds(5)
    var modes: Set<TranslateMode> = [.translate]
    /// 不为空时按这些片段逐段报告进度（模拟大模型流式输出）。
    var chunks: [String] = []
    var calls: [TranslateRequest] = []
    var handler: (TranslateRequest) throws -> String

    init(id: String, handler: @escaping (TranslateRequest) throws -> String) {
        self.id = id
        self.name = id
        self.handler = handler
    }

    func supports(_ mode: TranslateMode) -> Bool { modes.contains(mode) }

    func translate(_ request: TranslateRequest, progress: @escaping (TranslateProgress) -> Void) async throws -> String {
        calls.append(request)
        var shown = ""
        for chunk in chunks {
            shown += chunk
            progress(.text(shown))
            try await Task.sleep(for: delay)
        }
        try await Task.sleep(for: delay)
        return try handler(request)
    }
}

/// 等条件成立（最多 5 秒；全部测试并行跑时机器很忙）。
private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<500 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
}

@Suite("翻译：语言识别和规则")
struct TranslateLanguageTests {
    @Test func detectsCommonLanguages() {
        #expect(LanguageDetector.detect("hello world") == "en")
        #expect(LanguageDetector.detect("ephemeral") == "en")
        #expect(LanguageDetector.detect("The quick brown fox jumps over the lazy dog and keeps running far away.") == "en")
        #expect(LanguageDetector.detect("今天天气很好") == "zh-Hans")
        #expect(LanguageDetector.detect("我在学习 Swift 编程") == "zh-Hans")
        #expect(LanguageDetector.detect("こんにちは、元気ですか") == "ja")
        #expect(LanguageDetector.detect("안녕하세요") == "ko")
        #expect(LanguageDetector.detect("   ") == nil)
        #expect(LanguageDetector.detect("12345 !!") == nil)
    }

    /// 2026-12-10 实测用的句子：常用的英译中、中译英（含中英混写），以及别的语言译成中文。
    /// 改之前错 10 句：中英混写被认成英文（方向反了），法德西意被认成英语，繁体被认成简体。
    @Test(arguments: [
        ("The quick fix didn't land because the CI pipeline timed out on the integration tests.", "en"),
        ("out of the box", "en"),
        ("ubiquitous", "en"),
        ("Why Rust?", "en"),
        ("Thanks for the review!\n\nI've addressed most comments. Let me know if anything else needs changing.", "en"),
        ("我下周三之前能把方案发给你，你看一下有没有问题。", "zh-Hans"),
        ("这个 PR 的 CI 跑挂了，帮我看看 build log", "zh-Hans"),
        ("帮我 review 一下这个 API design，主要看 error handling 和 retry policy", "zh-Hans"),
        ("谢谢", "zh-Hans"),
        ("好", "zh-Hans"),
        ("资料", "zh-Hans"),
        ("這個功能什麼時候上線？我們需要先確認一下。", "zh-Hant"),
        ("謝謝", "zh-Hant"),
        ("お世話になっております。資料を送付いたします。", "ja"),
        ("회의는 내일 오후 3시에 시작합니다.", "ko"),
        ("Merci beaucoup", "fr"),
        ("Je voudrais réserver une table pour deux personnes ce soir.", "fr"),
        ("Bon appétit", "fr"),
        ("Guten Morgen", "de"),
        ("Könnten Sie mir bitte die Rechnung schicken?", "de"),
        ("Ich liebe dich", "de"),
        ("¿Dónde está el baño?", "es"),
        ("Necesito cambiar la fecha de mi vuelo a la próxima semana.", "es"),
        ("Buongiorno a tutti", "it"),
        ("Спасибо за помощь", "ru"),
        ("let x = items.map { $0.id }", "en"),
        ("Please send the file to 张三 by Friday.", "en"),
        ("Error: Cannot find module 'react-dom/client'", "en"),
        // 系统容易认成别的语言的英文词、短语。
        ("fine", "en"),
        ("die", "en"),
        ("fatal error", "en"),
        ("per se", "en"),
        ("a la carte", "en"),
        ("deja vu", "en"),
        ("no problem", "en"),
        ("Rate limit exceeded", "en"),
    ])
    func detectsRealWorldText(text: String, expected: String) {
        #expect(LanguageDetector.detect(text) == expected)
    }

    @Test func targetRuleUsesFirstAndSecondLanguage() {
        #expect(TranslateSettings.target(for: "zh-Hans", first: "zh-Hans", second: "en") == "en")
        // 繁体中文也算第一语言（中文）。
        #expect(TranslateSettings.target(for: "zh-Hant", first: "zh-Hans", second: "en") == "en")
        #expect(TranslateSettings.target(for: "en", first: "zh-Hans", second: "en") == "zh-Hans")
        #expect(TranslateSettings.target(for: "ja", first: "zh-Hans", second: "en") == "zh-Hans")
        #expect(TranslateSettings.target(for: nil, first: "zh-Hans", second: "en") == "zh-Hans")
        #expect(TranslateSettings.target(for: "en", first: "en", second: "ja") == "ja")
    }

    @Test func fallbackHeuristics() {
        #expect(TranslateHeuristics.looksLikeText("how to center a div"))
        #expect(TranslateHeuristics.looksLikeText("今天天气"))
        #expect(!TranslateHeuristics.looksLikeText("书"))
        #expect(!TranslateHeuristics.looksLikeText("github"))
        #expect(!TranslateHeuristics.looksLikeText("github.com/apple"))
        #expect(!TranslateHeuristics.looksLikeText("12 34"))
        #expect(TranslateHeuristics.isSingleWord("ephemeral"))
        #expect(TranslateHeuristics.isSingleWord("well-known"))
        #expect(!TranslateHeuristics.isSingleWord("two words"))
        #expect(!TranslateHeuristics.isSingleWord("中文"))
        #expect(!TranslateHeuristics.isSingleWord("a"))
    }

    @Test func languageNames() {
        #expect(TranslateLanguage.name("zh-Hans") == "简体中文")
        #expect(TranslateLanguage.name("en") == "英语")
        #expect(TranslateLanguage.name("ja") == "日语")
        #expect(TranslateLanguage.speechLanguage("zh-Hans") == "zh-CN")
    }
}

@Suite("翻译：词典、大模型接口、识别结果、剪贴板")
struct TranslateEngineTests {
    @Test func parsesOxfordEnglishChineseEntry() throws {
        let text = "ephemeral | BrE ɪˈfɛm(ə)r(ə)l, AmE əˈfɛm(ə)rəl | adjective ① figurative (short-lived) 短暂的 duǎnzàn de ‹pleasures, sunshine, season›② Botany, Zoology 短生的 duǎnshēng de ‹insects, animals, plants›"
        let entry = try #require(SystemDictionary.parse(text))
        #expect(entry.headword == "ephemeral")
        #expect(entry.phonetic == "BrE ɪˈfɛm(ə)r(ə)l, AmE əˈfɛm(ə)rəl")
        #expect(entry.senses.count == 2)
        #expect(entry.senses[0] == "adj. figurative (short-lived) 短暂的（pleasures, sunshine, season）")
        #expect(entry.senses[1] == "Botany, Zoology 短生的（insects, animals, plants）")
    }

    @Test func parsesMultiplePartsOfSpeech() throws {
        let text = "run | rʌn | noun ① 跑 pǎo ② 路程 lùchéng verb ① 跑 pǎo"
        let entry = try #require(SystemDictionary.parse(text))
        #expect(entry.senses == ["n. 跑", "路程", "v. 跑"])
    }

    @Test func removesPinyinOnlyAfterChinese() {
        #expect(SystemDictionary.removePinyin("短暂的 duǎnzàn de ‹x›") == "短暂的 ‹x›")
        #expect(SystemDictionary.removePinyin("figurative (short-lived)") == "figurative (short-lived)")
    }

    @Test func ocrLinesAreJoinedSensibly() {
        #expect(ScreenTextRecognizer.joinLines(["The quick brown", "fox jumps."]) == "The quick brown fox jumps.")
        #expect(ScreenTextRecognizer.joinLines(["First sentence.", "Second one"]) == "First sentence.\nSecond one")
        #expect(ScreenTextRecognizer.joinLines(["今天天气", "很好。", "明天"]) == "今天天气很好。\n明天")
        #expect(ScreenTextRecognizer.joinLines(["transla-", "tion"]) == "translation")
        #expect(ScreenTextRecognizer.joinLines(["", "  a  "]) == "a")
    }

    /// 虚拟机（GitHub 的云端机器）里系统加载不了文字识别模型。
    private static let isVirtualMachine: Bool = {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.hv_vmm_present", &value, &size, nil, 0) == 0 && value == 1
    }()

    /// 截图翻译的识别部分：画一张带文字的图片交给 Vision（不需要屏幕录制权限）。
    @Test(.disabled(if: isVirtualMachine, "虚拟机里没有文字识别模型")) func recognizesTextInRenderedImage() async throws {
        let size = NSSize(width: 900, height: 220)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 56), .foregroundColor: NSColor.black]
            ("Hello SyTools" as NSString).draw(at: NSPoint(x: 30, y: 120), withAttributes: attributes)
            ("今天天气很好" as NSString).draw(at: NSPoint(x: 30, y: 30), withAttributes: attributes)
            return true
        }
        let cgImage = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        // 和正式使用时一样放到后台：在主线程上识别，会和其他测试的清理工作互相等，整套测试卡死。
        let text = try #require(await ScreenTextRecognizer.recognizeInBackground(cgImage))
        #expect(text.contains("Hello SyTools"))
        #expect(text.contains("今天天气很好"))
    }

    /// 这台 Mac 的系统词典能查到英汉释义时，解析出音标和中文义项。
    @Test func realDictionaryLookupWhenAvailable() {
        guard let entry = SystemDictionary.lookup("ephemeral") else { return }
        #expect(entry.headword.lowercased() == "ephemeral")
        #expect(!entry.senses.isEmpty)
    }

    @Test func pasteboardSnapshotRestoresAllTypes() throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("SyToolsTests.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let custom = NSPasteboard.PasteboardType("com.syferie.test.custom")
        let item = NSPasteboardItem()
        item.setString("original", forType: .string)
        item.setData(Data([1, 2, 3]), forType: custom)
        pasteboard.clearContents()
        pasteboard.writeObjects([item])

        let snapshot = PasteboardSnapshot(pasteboard)
        pasteboard.clearContents()
        pasteboard.setString("copied selection", forType: .string)
        snapshot.restore(to: pasteboard)

        #expect(pasteboard.string(forType: .string) == "original")
        #expect(pasteboard.data(forType: custom) == Data([1, 2, 3]))
        #expect(!snapshot.isEmpty)
    }
}

@Suite("翻译：最近翻译")
struct TranslateHistoryTests {
    @Test func addDedupeCapAndPersist() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("sytools-history-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let history = TranslateHistory(fileURL: file)
        history.add(text: " hello ", result: "你好", source: "en", target: "zh-Hans")
        history.add(text: "world", result: "世界", source: "en", target: "zh-Hans")
        history.add(text: "hello", result: "您好", source: "en", target: "zh-Hans")
        #expect(history.entries.map(\.text) == ["hello", "world"])
        #expect(history.entries.first?.result == "您好")
        history.add(text: "", result: "x", source: nil, target: "en")
        history.add(text: "y", result: "", source: nil, target: "en")
        #expect(history.entries.count == 2)

        for index in 0..<(TranslateHistory.limit + 10) {
            history.add(text: "t\(index)", result: "r", source: nil, target: "en")
        }
        #expect(history.entries.count == TranslateHistory.limit)
        #expect(history.entries.first?.text == "t\(TranslateHistory.limit + 9)")

        let reloaded = TranslateHistory(fileURL: file)
        #expect(reloaded.entries == history.entries)
        reloaded.clear()
        #expect(TranslateHistory(fileURL: file).entries.isEmpty)
    }
}

extension TranslateHistoryTests {
    /// 10 分钟内接着改同一段话：替换最新那条；隔久了、换了模式、换成别的话都新增。
    @Test func revisionsReplaceLatestEntry() {
        let history = TranslateHistory(fileURL: nil)
        let start = Date()
        history.add(text: "没有问题，我们大部分模型都支持", result: "a", source: "zh-Hans", target: "en", date: start)
        history.add(text: "没有问题，我们大部分模型都支持高并发使用。", result: "b", source: "zh-Hans", target: "en", date: start.addingTimeInterval(30))
        #expect(history.entries.map(\.result) == ["b"])
        history.add(text: "没有问题，我们大部分模型都支持高并发。如果你需要", result: "c", source: "zh-Hans", target: "en", date: start.addingTimeInterval(60))
        #expect(history.entries.map(\.result) == ["c"])

        history.add(text: "没有问题，我们大部分模型都支持高并发。如果你需要更多", result: "d", source: "zh-Hans", target: "en", date: start.addingTimeInterval(60 + 11 * 60))
        #expect(history.entries.map(\.result) == ["d", "c"])
        history.add(text: "没有问题，我们大部分模型都支持高并发。如果你需要更多", result: "e", source: "zh-Hans", target: "en", mode: .polish, date: start.addingTimeInterval(800))
        #expect(history.entries.map(\.result) == ["e", "d", "c"])
        history.add(text: "今天天气很好", result: "f", source: "zh-Hans", target: "en", date: start.addingTimeInterval(810))
        #expect(history.entries.map(\.result) == ["f", "e", "d", "c"])

        #expect(!TranslateHistory.isRevision("hello", of: "help me"))
        #expect(!TranslateHistory.isRevision("你好", of: "你好吗"))
    }
}

@Suite("翻译：翻译状态")
struct TranslateModelTests {
    @Test func translatesWithAllEnginesInOrder() async {
        let slow = StubEngine(id: "llm") { "LLM:" + $0.text }
        slow.delay = .milliseconds(60)
        let fast = StubEngine(id: "apple") { "APPLE:" + $0.text }
        let model = TranslateModel(engines: { [slow, fast] }, lookUpWord: { _ in nil })
        var completions = 0
        model.onComplete = { _ in completions += 1 }

        model.load("hello world")
        await waitUntil { model.isComplete }
        #expect(model.results.map(\.state) == [.done("LLM:hello world"), .done("APPLE:hello world")])
        // ↩ 复制的是列表里第一个成功的（大模型排前面）。
        #expect(model.bestResult == "LLM:hello world")
        #expect(model.detectedSource == "en")
        #expect(fast.calls.first?.target == TranslateSettings.target(for: "en"))
        #expect(completions == 1)
    }

    @Test func typingIsDebouncedAndOnlyLastTextIsTranslated() async {
        let engine = StubEngine(id: "apple") { $0.text.uppercased() }
        let model = TranslateModel(engines: { [engine] }, lookUpWord: { _ in nil })
        model.fastDelay = .milliseconds(80)
        model.input = "h"
        model.input = "he"
        model.input = "hello"
        await waitUntil { model.isComplete }
        #expect(engine.calls.map(\.text) == ["hello"])
        #expect(model.bestResult == "HELLO")

        model.input = "   "
        #expect(model.results.isEmpty)
        #expect(!model.isComplete)
    }

    /// 打字时：系统翻译停顿一下就翻；大模型等更久的停顿，期间显示「等待」，翻完才算完成（自动复制、朗读只触发一次）。
    @Test func typingTranslatesFreeEngineFirstAndWaitsLongerForLLM() async {
        let llm = StubEngine(id: "llm") { "LLM:" + $0.text }
        llm.isFreeAndFast = false
        let apple = StubEngine(id: "apple") { "APPLE:" + $0.text }
        let model = TranslateModel(engines: { [llm, apple] }, lookUpWord: { _ in nil })
        model.fastDelay = .milliseconds(40)
        // 先设得很长，确认大模型在等；之后改短，再按一个键让它按新的停顿重新计时。
        model.slowDelay = { .seconds(30) }
        var completions = 0
        model.onComplete = { _ in completions += 1 }

        model.input = "h"
        model.input = "he"
        model.input = "hello"
        #expect(model.results.first?.state == .waiting(previous: nil))
        await waitUntil { apple.calls.count == 1 && model.results.last?.state == .done("APPLE:hello") }
        #expect(llm.calls.isEmpty)
        #expect(model.results.first?.state == .waiting(previous: nil))
        #expect(!model.isComplete)
        #expect(completions == 0)

        model.slowDelay = { .milliseconds(50) }
        model.noteTyping()
        await waitUntil { model.isComplete }
        #expect(llm.calls.map(\.text) == ["hello"])
        #expect(apple.calls.map(\.text) == ["hello"])
        #expect(model.bestResult == "LLM:hello")
        #expect(completions == 1)

        // 接着改：大模型的旧译文留着淡色显示，等停顿。
        model.input = "hello world"
        #expect(model.results.first?.state == .waiting(previous: "LLM:hello"))
        #expect(!model.isComplete)
    }

    /// 停顿从最后一次按键算起：输入法打拼音、选字时原文不变，但按键让大模型重新计时。
    @Test func keystrokesWithoutTextChangesPostponeLLM() async {
        let llm = StubEngine(id: "llm") { "LLM:" + $0.text }
        llm.isFreeAndFast = false
        let model = TranslateModel(engines: { [llm] }, lookUpWord: { _ in nil })
        model.slowDelay = { .seconds(1) }

        model.input = "没有"
        for _ in 0..<6 {
            try? await Task.sleep(for: .milliseconds(100))
            model.noteTyping()
        }
        #expect(llm.calls.isEmpty)
        await waitUntil { model.isComplete }
        #expect(llm.calls.map(\.text) == ["没有"])
    }

    /// 「只在按 ↩ 时」：大模型一直等，↩ 立即翻；已经翻好的不重复请求。
    @Test func enterOnlyWaitsForTranslateNow() async {
        let llm = StubEngine(id: "llm") { "LLM:" + $0.text }
        llm.isFreeAndFast = false
        let apple = StubEngine(id: "apple") { "APPLE:" + $0.text }
        let model = TranslateModel(engines: { [llm, apple] }, lookUpWord: { _ in nil })
        model.fastDelay = .milliseconds(20)
        model.slowDelay = { nil }
        #expect(model.waitingHint == "按 ↩ 翻译")

        model.input = "hello"
        await waitUntil { model.results.last?.state == .done("APPLE:hello") }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(apple.calls.count == 1)
        #expect(llm.calls.isEmpty)
        #expect(!model.isComplete)

        model.translateNow()
        await waitUntil { model.isComplete }
        #expect(llm.calls.count == 1)
        #expect(apple.calls.count == 1)
        model.translateNow()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(llm.calls.count == 1)
        #expect(apple.calls.count == 1)

        // 重新打开窗口时接着等，不会自己去翻。
        model.input = "hello there"
        model.cancel()
        model.resume()
        await waitUntil { apple.calls.count == 2 }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(llm.calls.count == 1)
        #expect(model.results.first?.state == .waiting(previous: "LLM:hello"))
    }

    /// 删了又打回来、首尾多了空白：用记下的结果，不再请求；⌘R 一定重新请求。
    @Test func sameTextReusesEarlierResults() async {
        let llm = StubEngine(id: "llm") { "LLM:" + $0.text }
        llm.isFreeAndFast = false
        let apple = StubEngine(id: "apple") { "APPLE:" + $0.text }
        let model = TranslateModel(engines: { [llm, apple] }, lookUpWord: { _ in nil })
        model.fastDelay = .milliseconds(20)
        model.slowDelay = { .milliseconds(100) }
        var completions = 0
        model.onComplete = { _ in completions += 1 }

        model.load("hello world")
        await waitUntil { model.isComplete }
        #expect(completions == 1)

        model.input = "hello world  \n"
        #expect(model.isComplete)
        #expect(completions == 1)

        model.input = "hello worl"
        await waitUntil { model.isComplete && model.bestResult == "LLM:hello worl" }
        model.input = "hello world"
        #expect(model.isComplete)
        #expect(model.bestResult == "LLM:hello world")
        #expect(llm.calls.map(\.text) == ["hello world", "hello worl"])
        #expect(apple.calls.map(\.text) == ["hello world", "hello worl"])

        // 换了目标语言不算一样。
        model.targetOverride = "ja"
        await waitUntil { model.isComplete }
        #expect(llm.calls.count == 3)

        model.retranslate()
        await waitUntil { model.isComplete }
        #expect(llm.calls.count == 4)
        #expect(apple.calls.count == 4)
    }

    /// 启动器、划词小窗里按 ↩：还在等就立即翻，翻完执行一次；原文一改就作废。
    @Test func afterCompleteRunsOnceWhenTranslateNowFinishes() async {
        let llm = StubEngine(id: "llm") { "LLM:" + $0.text }
        llm.isFreeAndFast = false
        llm.delay = .milliseconds(60)
        let model = TranslateModel(engines: { [llm] }, lookUpWord: { _ in nil })
        model.slowDelay = { .seconds(5) }
        var copied: [String] = []

        model.input = "hello"
        model.afterComplete = { copied.append($0.bestResult ?? "") }
        #expect(model.isWaitingToCopy)
        model.translateNow()
        await waitUntil { model.isComplete }
        #expect(copied == ["LLM:hello"])
        #expect(!model.isWaitingToCopy)

        model.input = "hello there"
        model.afterComplete = { copied.append($0.bestResult ?? "") }
        model.input = "hello there!"
        #expect(!model.isWaitingToCopy)
        model.translateNow()
        await waitUntil { model.isComplete }
        #expect(copied == ["LLM:hello"])
    }

    /// 翻译窗口翻到一半被关掉（关窗会调 cancel），再打开时靠 isComplete 判断要不要接着翻。
    @Test func cancelledTranslationStaysUnfinishedUntilRetranslated() async {
        let engine = StubEngine(id: "llm") { "LLM:" + $0.text }
        engine.chunks = ["一", "二", "三"]
        engine.delay = .milliseconds(80)
        let model = TranslateModel(engines: { [engine] }, lookUpWord: { _ in nil })

        model.load("hello world")
        await waitUntil { if case .streaming = model.results.first?.state { true } else { false } }
        model.cancel()
        try? await Task.sleep(for: .milliseconds(400))
        #expect(!model.isComplete)
        #expect(model.results.first?.state.isFinished == false)

        model.retranslate()
        await waitUntil { model.isComplete }
        #expect(model.bestResult == "LLM:hello world")
    }

    @Test func failuresAreShownPerEngine() async {
        let needsDownload = StubEngine(id: "apple") { request in
            throw TranslateFailure.needsLanguageDownload(source: request.source ?? "en", target: request.target)
        }
        let broken = StubEngine(id: "llm") { _ in throw TranslateFailure.server("HTTP 500") }
        let model = TranslateModel(engines: { [broken, needsDownload] }, lookUpWord: { _ in nil })
        model.load("今天天气很好")
        await waitUntil { model.isComplete }
        #expect(model.results[0].state == .failed("HTTP 500"))
        #expect(model.results[1].state == .needsLanguageDownload(source: "zh-Hans", target: TranslateSettings.target(for: "zh-Hans")))
        #expect(model.bestResult == nil)

        let disabled = StubEngine(id: "x") { $0.text }
        disabled.isEnabled = false
        let empty = TranslateModel(engines: { [disabled] }, lookUpWord: { _ in nil })
        empty.load("hello")
        await waitUntil { empty.isComplete }
        if case .needsSetup = empty.results.first?.state {} else { Issue.record("没有引擎时应提示去设置") }
    }

    @Test func swapMovesResultIntoInputAndReversesLanguages() async {
        let engine = StubEngine(id: "apple") { request in request.target == "en" ? "hello" : "你好" }
        let model = TranslateModel(engines: { [engine] }, lookUpWord: { _ in nil })
        model.load("hello", source: "en", target: "zh-Hans")
        await waitUntil { model.isComplete }
        #expect(model.bestResult == "你好")

        model.swapLanguages()
        #expect(model.input == "你好")
        #expect(model.sourceOverride == "zh-Hans")
        #expect(model.targetOverride == "en")
        await waitUntil { model.isComplete && model.bestResult == "hello" }
        #expect(engine.calls.last == TranslateRequest(text: "你好", source: "zh-Hans", target: "en"))
    }

    @Test func singleEnglishWordLooksUpDictionary() async {
        let engine = StubEngine(id: "apple") { _ in "短暂的" }
        var lookups: [String] = []
        let model = TranslateModel(engines: { [engine] }) { word in
            lookups.append(word)
            return DictionaryEntry(headword: word, phonetic: "/x/", senses: ["adj. 短暂的"])
        }
        model.load("ephemeral")
        await waitUntil { model.isComplete }
        #expect(lookups == ["ephemeral"])
        #expect(model.dictionary?.headword == "ephemeral")

        model.load("short lived")
        await waitUntil { model.isComplete }
        #expect(model.dictionary == nil)
        #expect(lookups == ["ephemeral"])
    }
}

@Suite("翻译：接入启动器")
struct TranslateLauncherTests {
    private func makeService(_ engine: StubEngine) -> TranslateService {
        let service = TranslateService(historyURL: nil, llmStorage: MemoryLLMStorage().storage)
        service.engineOverride = [engine]
        return service
    }

    @Test func emptyInputShowsHistoryAndTextShowsCustomView() {
        let service = makeService(StubEngine(id: "apple") { $0.text })
        service.history.add(text: "hello", result: "你好", source: "en", target: "zh-Hans")
        let tool = TranslateLauncherTool(service: service)
        let launcher = LauncherModel(tools: [tool])
        launcher.prepareForPresentation(context: LauncherContext(), entering: ToolEntry(toolID: TranslateLauncherTool.toolID))
        #expect(!launcher.customViewActive)
        #expect(launcher.items.map(\.title) == ["hello"])
        #expect(launcher.items.first?.enters == ToolEntry(toolID: TranslateLauncherTool.toolID, input: "hello"))

        // ↩ 把那段原文放回输入框：切到翻译界面。
        launcher.activate()
        #expect(launcher.query == "hello")
        #expect(launcher.customViewActive)
        #expect(launcher.sections.isEmpty)
        #expect(launcher.hasContent)
        launcher.customContentHeight = 120
        #expect(launcher.panelHeight == LauncherMetrics.searchBarHeight + 1 + 120 + LauncherMetrics.footerHeight)
        launcher.customContentHeight = 2_000
        #expect(launcher.panelHeight == LauncherMetrics.maxPanelHeight)
    }

    @Test func fallbackShowsLivePreviewAfterDebounce() async {
        let engine = StubEngine(id: "apple") { _ in "敏捷的狐狸" }
        let service = makeService(engine)
        let tool = TranslateLauncherTool(service: service)
        let launcher = LauncherModel(tools: [tool])
        service.preview.onUpdate = { launcher.refreshIfShowingRoot() }
        launcher.prepareForPresentation(context: LauncherContext())

        launcher.query = "quick brown fox"
        let first = launcher.items.first { $0.id == "fallback:translate" }
        #expect(first?.enters == ToolEntry(toolID: TranslateLauncherTool.toolID, input: "quick brown fox"))

        await waitUntil { launcher.items.contains { $0.title == "敏捷的狐狸" } }
        let preview = launcher.items.first { $0.id == "fallback:translate" }
        #expect(preview?.title == "敏捷的狐狸")
        #expect(preview?.enters == nil)
        #expect(preview?.tabEntry == ToolEntry(toolID: TranslateLauncherTool.toolID, input: "quick brown fox"))
        #expect(engine.calls.count == 1)

        // 不像一句话：没有翻译兜底项。
        launcher.query = "github"
        #expect(!launcher.items.contains { $0.id == "fallback:translate" })
    }

    @Test func previewNeverUsesPaidEngines() async {
        let paid = StubEngine(id: "llm") { _ in "paid" }
        paid.isFreeAndFast = false
        let service = makeService(paid)
        service.preview.request("hello there")
        try? await Task.sleep(for: .milliseconds(500))
        #expect(paid.calls.isEmpty)
        #expect(service.preview.preview(for: "hello there") == nil)
    }

    @Test func screenshotCommandMatches() {
        let tool = TranslateLauncherTool(service: makeService(StubEngine(id: "apple") { $0.text }))
        for query in ["截图", "ocr", "jietu", "截图翻译"] {
            #expect(tool.rootSections(for: query, context: LauncherContext()).first?.items.first?.id == "cmd.translate.screenshot", "\(query)")
        }
        #expect(tool.rootSections(for: "github", context: LauncherContext()).isEmpty)
    }
}
