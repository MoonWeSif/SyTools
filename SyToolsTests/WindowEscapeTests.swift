import AppKit
import Carbon.HIToolbox
import Testing
@testable import SyTools

/// 造一个 Esc 按键事件。
private func escapeEvent(in window: NSWindow, repeat isRepeat: Bool = false, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
    NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
        isARepeat: isRepeat, keyCode: UInt16(kVK_Escape)
    )!
}

/// 不上屏的测试窗口，记录是否被关掉。
private final class CloseRecorder: NSObject, NSWindowDelegate {
    var closed = false
    func windowWillClose(_ notification: Notification) { closed = true }
}

private func makeWindow(_ rule: EscapeRule) -> (ToolWindow, CloseRecorder) {
    let window = ToolWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                            styleMask: [.titled, .closable], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.escapeRule = rule
    let recorder = CloseRecorder()
    window.delegate = recorder
    window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
    return (window, recorder)
}

@Suite("窗口：Esc 的规则")
struct EscapeRuleTests {
    @Test func closeImmediatelyClosesEvenWhileTyping() {
        let rule = EscapeRule.closeImmediately
        #expect(rule.decide(EscapeContext(focus: .other)) == .close)
        #expect(rule.decide(EscapeContext(focus: .textInput)) == .close)
        #expect(rule.decide(EscapeContext(focus: .searchField(hasText: true))) == .close)
    }

    @Test func leaveTextInputFirstPeelsOneLayerAtATime() {
        let rule = EscapeRule.leaveTextInputFirst
        #expect(rule.decide(EscapeContext(focus: .other)) == .close)
        #expect(rule.decide(EscapeContext(focus: .textInput)) == .leaveTextInput)
        // 搜索框有字：交给搜索框自己清空；清空以后再按才关窗。
        #expect(rule.decide(EscapeContext(focus: .searchField(hasText: true))) == .passThrough)
        #expect(rule.decide(EscapeContext(focus: .searchField(hasText: false))) == .close)
    }

    @Test func inputMethodSheetsAndModifiersAreNeverOverridden() {
        for rule in [EscapeRule.closeImmediately, .leaveTextInputFirst] {
            #expect(rule.decide(EscapeContext(hasMarkedText: true, focus: .textInput)) == .passThrough)
            #expect(rule.decide(EscapeContext(hasAttachedPanel: true)) == .passThrough)
            #expect(rule.decide(EscapeContext(hasModifiers: true)) == .passThrough)
        }
    }

    @Test func holdingEscapeDoesNotCloseOneWindowAfterAnother() {
        #expect(EscapeRule.closeImmediately.decide(EscapeContext(isRepeat: true)) == .swallow)
        #expect(EscapeRule.leaveTextInputFirst.decide(EscapeContext(isRepeat: true, focus: .textInput)) == .swallow)
        // 清空搜索可以连着来。
        #expect(EscapeRule.leaveTextInputFirst.decide(EscapeContext(isRepeat: true, focus: .searchField(hasText: true))) == .passThrough)
    }
}

@Suite("窗口：Esc 关窗")
struct ToolWindowEscapeTests {
    @Test func readsFocusAndInputMethodState() throws {
        let (window, _) = makeWindow(.leaveTextInputFirst)
        let content = try #require(window.contentView)

        #expect(window.escapeContext(for: escapeEvent(in: window)).focus == .other)

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        content.addSubview(textView)
        window.makeFirstResponder(textView)
        #expect(window.escapeContext(for: escapeEvent(in: window)).focus == .textInput)
        textView.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(window.escapeContext(for: escapeEvent(in: window)).hasMarkedText)
        textView.unmarkText()
        #expect(!window.escapeContext(for: escapeEvent(in: window)).hasMarkedText)

        // 只能选、不能改的文字不算输入框。
        textView.isEditable = false
        #expect(window.escapeContext(for: escapeEvent(in: window)).focus == .other)

        let search = NSSearchField(frame: NSRect(x: 0, y: 200, width: 200, height: 24))
        content.addSubview(search)
        window.makeFirstResponder(search)
        #expect(window.escapeContext(for: escapeEvent(in: window)).focus == .searchField(hasText: false))
        window.makeFirstResponder(nil)
        search.stringValue = "git"
        window.makeFirstResponder(search)
        #expect(window.escapeContext(for: escapeEvent(in: window)).focus == .searchField(hasText: true))

        #expect(window.escapeContext(for: escapeEvent(in: window, modifiers: .option)).hasModifiers)
        #expect(window.escapeContext(for: escapeEvent(in: window, repeat: true)).isRepeat)
    }

    @Test func escapeClosesWhenNothingIsInProgress() {
        let (window, recorder) = makeWindow(.leaveTextInputFirst)
        window.sendEvent(escapeEvent(in: window))
        #expect(recorder.closed)
    }

    @Test func escapeLeavesTextInputBeforeClosing() throws {
        let (window, recorder) = makeWindow(.leaveTextInputFirst)
        var refocused = 0
        window.focusAfterLeavingTextInput = { refocused += 1 }
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        try #require(window.contentView).addSubview(textView)
        window.makeFirstResponder(textView)

        window.sendEvent(escapeEvent(in: window))
        #expect(!recorder.closed)
        #expect(window.firstResponder !== textView)
        #expect(refocused == 1)

        window.sendEvent(escapeEvent(in: window))
        #expect(recorder.closed)
    }

    @Test func translateStyleClosesStraightFromTheEditor() throws {
        let (window, recorder) = makeWindow(.closeImmediately)
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        textView.string = "hello"
        try #require(window.contentView).addSubview(textView)
        window.makeFirstResponder(textView)
        window.sendEvent(escapeEvent(in: window))
        #expect(recorder.closed)
    }

    @Test func autoRepeatAndToolLayerDoNotClose() {
        let (window, recorder) = makeWindow(.closeImmediately)
        window.sendEvent(escapeEvent(in: window, repeat: true))
        #expect(!recorder.closed)

        var handled = 0
        window.handleEscape = {
            handled += 1
            return handled == 1
        }
        window.sendEvent(escapeEvent(in: window))
        #expect(handled == 1)
        #expect(!recorder.closed)
        // 工具那一层没有要处理的了，才轮到关窗。
        window.sendEvent(escapeEvent(in: window))
        #expect(recorder.closed)
    }
}
