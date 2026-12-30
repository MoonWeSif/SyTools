#if DEBUG
import AppKit

/// 调试用的假翻译引擎（--translate-mock）：不依赖语言包、网络和 API Key，用来截图检查翻译界面。
/// 像大模型一样逐段输出、按量计费（打字时等停顿或 ↩ 才翻）；润色、解释也给出示例结果。
final class MockTranslateEngine: TranslateEngine {
    let id = "mock"
    let name = "DeepSeek · deepseek-chat（模拟）"
    let isEnabled = true
    let isFreeAndFast = false

    /// 一共被调用了几次（--translate-typing-check 统计请求次数用）。
    static var calls = 0

    func supports(_ mode: TranslateMode) -> Bool { true }

    private static let samples: [String: String] = [
        "The quick brown fox jumps over the lazy dog.": "敏捷的棕色狐狸跳过了那只懒狗。",
        "hello world": "你好，世界",
        "ephemeral": "短暂的",
        "how are you today": "你今天好吗",
        "今天天气很好": "The weather is nice today.",
    ]

    func translate(_ request: TranslateRequest, progress: @escaping (TranslateProgress) -> Void) async throws -> String {
        Self.calls += 1
        NSLog("SyTools typing-check: 第 \(Self.calls) 次大模型请求：「\(request.text)」")
        let result: String
        switch request.mode {
        case .translate:
            result = Self.samples[request.text] ?? "【模拟译文·\(TranslateLanguage.name(request.target))】\(request.text)"
        case .polish:
            result = "I'd like to follow up on the proposal we discussed last week. Could you share your thoughts when you have a moment?"
        case .explain:
            result = "**译文**：我想跟进一下上周我们讨论的提案。\n\n- **follow up on**：跟进某事，比 *check* 更正式。\n- **when you have a moment**：礼貌地请对方抽空，不显得催促。"
        }
        // 逐段输出，模拟大模型的流式返回。
        var shown = ""
        for character in result {
            shown.append(character)
            if shown.count % 6 == 0 {
                progress(.text(shown))
                try await Task.sleep(for: .milliseconds(15))
            }
        }
        return result
    }
}

/// 调试用的假系统翻译：免费、快速，打字时边打边翻。
final class MockSystemTranslateEngine: TranslateEngine {
    let id = "mock-system"
    let name = "系统翻译（模拟）"
    let isEnabled = true
    let isFreeAndFast = true
    static var calls = 0

    func translate(_ request: TranslateRequest, progress: @escaping (TranslateProgress) -> Void) async throws -> String {
        Self.calls += 1
        try await Task.sleep(for: .milliseconds(30))
        return "（系统）\(request.text)"
    }
}

/// --translate-typing-check <目录>：在翻译窗口里模拟用输入法打字，截图看布局，统计系统翻译和大模型各请求了几次。
/// 需要同时加 --translate-mock（假的大模型 + 假的系统翻译）。
@MainActor
enum DebugTranslateTyping {
    static func run(_ service: TranslateService, snapshots: URL) async {
        service.openWindow()
        try? await Task.sleep(for: .seconds(1.5))
        guard let window = service.window.windowIfLoaded, let textView = findTextView(in: window.contentView) else {
            log("没找到原文框")
            return
        }
        let model = service.window.model
        let delay = model.slowDelay().map { "\($0)" } ?? "只按 ↩"
        log("大模型触发：\(delay)")
        logSplit(window, "打字前")

        textView.setMarkedText("mei", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try? await Task.sleep(for: .milliseconds(80))
        log("输入法打出拼音 mei（还没上屏）后，原文=「\(model.input)」")
        AppDelegate.snapshotWindows(to: snapshots.appendingPathComponent("1-拼音未上屏"))

        textView.insertText("没", replacementRange: NSRange(location: NSNotFound, length: 0))
        try? await Task.sleep(for: .milliseconds(120))
        log("上屏「没」后，原文=「\(model.input)」")
        logSplit(window, "刚上屏第一个字")
        AppDelegate.snapshotWindows(to: snapshots.appendingPathComponent("2-刚上屏第一个字"))

        try? await Task.sleep(for: .milliseconds(600))
        log("停顿 0.6 秒：系统翻译 \(MockSystemTranslateEngine.calls) 次，大模型 \(MockTranslateEngine.calls) 次；卡片=\(describe(model))")
        logSplit(window, "停顿 0.6 秒")
        AppDelegate.snapshotWindows(to: snapshots.appendingPathComponent("3-系统翻译出来大模型在等"))

        // 慢慢打：每个拼音字母间隔 0.12 秒（每个按键都告诉翻译状态，和窗口的按键监听一样），选字上屏后想 0.3 秒。
        let llmBefore = MockTranslateEngine.calls
        let systemBefore = MockSystemTranslateEngine.calls
        let started = Date()
        let words = [("you", "有"), ("shi", "事"), (",", "，"), ("wo", "我"), ("men", "们"), ("ming", "明"), ("tian", "天"), ("zai", "再"), ("shuo", "说")]
        for (sound, character) in words {
            for count in 1...sound.count {
                model.noteTyping()
                textView.setMarkedText(String(sound.prefix(count)), selectedRange: NSRange(location: count, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
                try? await Task.sleep(for: .milliseconds(120))
            }
            model.noteTyping()
            textView.insertText(character, replacementRange: NSRange(location: NSNotFound, length: 0))
            try? await Task.sleep(for: .milliseconds(300))
        }
        let seconds = Date().timeIntervalSince(started)
        log("慢慢打了 \(words.count) 个字，用了 \(String(format: "%.1f", seconds)) 秒：打字期间系统翻译 \(MockSystemTranslateEngine.calls - systemBefore) 次，大模型 \(MockTranslateEngine.calls - llmBefore) 次")
        AppDelegate.snapshotWindows(to: snapshots.appendingPathComponent("4-打字中"))
        try? await Task.sleep(for: .seconds(2.2))
        log("停下 2.2 秒后：大模型共 \(MockTranslateEngine.calls - llmBefore) 次；原文=「\(model.input)」；完成=\(model.isComplete)；卡片=\(describe(model))")
        AppDelegate.snapshotWindows(to: snapshots.appendingPathComponent("5-停下后"))

        // 删掉最后一个字又打回来：用记下的结果，不再请求。
        let full = model.input
        let llmCached = MockTranslateEngine.calls
        model.input = String(full.dropLast())
        try? await Task.sleep(for: .milliseconds(300))
        model.input = full
        try? await Task.sleep(for: .seconds(2))
        log("删一个字又打回来：大模型多请求 \(MockTranslateEngine.calls - llmCached) 次；完成=\(model.isComplete)")

        // ↩ 立即翻；⇧↩ 换行；输入法组字时的 ↩ 交给输入法。按键走真的事件队列，经过窗口的按键监听。
        let llmEnter = MockTranslateEngine.calls
        textView.insertText("吗", replacementRange: NSRange(location: NSNotFound, length: 0))
        try? await Task.sleep(for: .milliseconds(100))
        AppDelegate.snapshotWindows(to: snapshots.appendingPathComponent("6-改动后旧译文变淡"))
        post(.return, to: window)
        try? await Task.sleep(for: .milliseconds(500))
        log("打「吗」后马上按 ↩：0.5 秒内大模型请求 \(MockTranslateEngine.calls - llmEnter) 次；原文里有换行=\(model.input.contains("\n"))")

        post(.return, modifiers: .shift, to: window)
        try? await Task.sleep(for: .milliseconds(300))
        log("按 ⇧↩：原文结尾是换行=\(model.input.hasSuffix("\n"))；大模型请求 \(MockTranslateEngine.calls - llmEnter) 次")

        let llmMarked = MockTranslateEngine.calls
        textView.setMarkedText("a", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        post(.return, to: window)
        try? await Task.sleep(for: .milliseconds(400))
        log("输入法组字时按 ↩：大模型请求 \(MockTranslateEngine.calls - llmMarked) 次；还在组字=\(textView.hasMarkedText())")
        textView.unmarkText()
        log("完成")
    }

    private enum Key { case `return` }

    private static func post(_ key: Key, modifiers: NSEvent.ModifierFlags = [], to window: NSWindow) {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                                           isARepeat: false, keyCode: 36)
        else { return }
        NSApp.postEvent(event, atStart: false)
    }

    private static func describe(_ model: TranslateModel) -> String {
        model.results.map { result in
            let state: String
            switch result.state {
            case let .waiting(previous): state = "等待（旧译文：\(previous ?? "无")）"
            case let .done(text): state = "完成：\(text)"
            case .loading: state = "翻译中"
            default: state = "\(result.state)"
            }
            return "\(result.id)=\(state)"
        }
        .joined(separator: "；")
    }

    private static func findTextView(in view: NSView?) -> NSTextView? {
        guard let view else { return nil }
        if let textView = view as? NSTextView, textView.isEditable { return textView }
        for subview in view.subviews {
            if let found = findTextView(in: subview) { return found }
        }
        return nil
    }

    private static func findSplitViews(in view: NSView?) -> [NSSplitView] {
        guard let view else { return [] }
        var result: [NSSplitView] = []
        if let split = view as? NSSplitView { result.append(split) }
        for subview in view.subviews { result += findSplitViews(in: subview) }
        return result
    }

    private static func logSplit(_ window: NSWindow, _ label: String) {
        for split in findSplitViews(in: window.contentView) where !split.isVertical {
            let frame = window.contentView.map { split.convert(split.bounds, to: $0) } ?? split.frame
            let parts = split.arrangedSubviews.map { "\(Int($0.frame.width))×\(Int($0.frame.height))" }.joined(separator: ", ")
            log("\(label)：上下分栏 x=\(Int(frame.minX)) 宽=\(Int(frame.width)) 高=\(Int(frame.height))；两栏 \(parts)")
        }
    }

    private static func log(_ message: String) {
        NSLog("SyTools typing-check: \(message)")
    }
}
#endif
