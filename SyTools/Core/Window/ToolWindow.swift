import AppKit
import Carbon.HIToolbox

/// 工具窗口按 Esc 的规则。原则：Esc 先退出「正在做的事」，手上没在做什么就关窗；关窗不丢内容。
enum EscapeRule {
    /// 除了输入法正在打字，一律直接关窗（翻译窗口：原文框一直有焦点，按 Esc 就是想关）。
    case closeImmediately
    /// 光标在输入框里时先退出输入框（搜索框有字时先清空），其他时候关窗（书签窗口）。
    case leaveTextInputFirst
}

/// 按下 Esc 时窗口的状态：只取判断需要的几项，判断本身是纯函数，方便测试。
struct EscapeContext: Equatable {
    enum Focus: Equatable {
        /// 焦点不在输入框里（列表、按钮、窗口本身、只能选不能改的文字）。
        case other
        /// 搜索框。
        case searchField(hasText: Bool)
        /// 别的输入框、文本区。
        case textInput
    }

    /// 按住 Esc 时的自动重复。
    var isRepeat = false
    /// 同时按着 ⌘ ⌥ ⌃ ⇧（⌥Esc 是系统的补全，不归窗口管）。
    var hasModifiers = false
    /// 输入法正在组字（拼音候选框开着）：Esc 是取消这次输入。
    var hasMarkedText = false
    /// 窗口上挂着表单或弹出框：Esc 归它们。
    var hasAttachedPanel = false
    var focus: Focus = .other
}

enum EscapeDecision: Equatable {
    /// 交给系统原来的处理（输入法取消组字、搜索框清空、弹出框关闭）。
    case passThrough
    /// 吃掉这次按键，什么也不做：按住 Esc 的自动重复不能接连关掉后面的窗口。
    case swallow
    /// 退出输入框（内容照常保存），焦点回到窗口主体。
    case leaveTextInput
    case close
}

extension EscapeRule {
    func decide(_ context: EscapeContext) -> EscapeDecision {
        if context.hasModifiers || context.hasMarkedText || context.hasAttachedPanel { return .passThrough }
        let decision: EscapeDecision
        switch (self, context.focus) {
        case (.closeImmediately, _),
             (.leaveTextInputFirst, .other),
             (.leaveTextInputFirst, .searchField(hasText: false)):
            decision = .close
        case (.leaveTextInputFirst, .searchField(hasText: true)):
            // 搜索框自己会清空（并通知界面），不用另外处理。
            decision = .passThrough
        case (.leaveTextInputFirst, .textInput):
            decision = .leaveTextInput
        }
        // 自动重复：清空搜索可以连着来，退出输入框、关窗只认第一下。
        if context.isRepeat, decision != .passThrough { return .swallow }
        return decision
    }
}

/// 各工具的普通窗口（书签、翻译……）：按 Esc 的处理都在这里，工具只声明自己的规则和特殊的一层。
/// 关掉最后一个窗口后把焦点还给之前的 App，由 `WindowCoordinator` 统一负责。
final class ToolWindow: NSWindow {
    /// nil 表示 Esc 不归窗口管。
    var escapeRule: EscapeRule?
    /// 工具自己的一层，比通用规则先处理（书签：取消文件夹改名、关掉外观弹窗）。返回 true 表示已经处理。
    var handleEscape: (() -> Bool)?
    /// 退出输入框之后把焦点放到哪（书签：回到列表）。不设就只是退出输入框。
    var focusAfterLeavingTextInput: (() -> Void)?

    /// 工具自己的 ⌘ 快捷键（粘贴、撤销、导出……），比主菜单先处理。返回 true 表示已经处理。
    var handleKeyEquivalent: ((NSEvent) -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // 先给焦点所在的视图（输入框里的 ⌘V 归输入框），它不要再给工具。
        if attachedSheet == nil, let handleKeyEquivalent, !(firstResponder is NSTextView), handleKeyEquivalent(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        guard event.type == .keyDown, event.keyCode == UInt16(kVK_Escape), let rule = escapeRule else {
            super.sendEvent(event)
            return
        }
        let context = escapeContext(for: event)
        if !context.hasModifiers, !context.hasMarkedText, !context.isRepeat, handleEscape?() == true {
            return
        }
        switch rule.decide(context) {
        case .passThrough:
            super.sendEvent(event)
        case .swallow:
            break
        case .leaveTextInput:
            // 先让输入框交出焦点：各输入框在失去焦点时保存。
            makeFirstResponder(nil)
            focusAfterLeavingTextInput?()
        case .close:
            performClose(nil)
        }
    }

    func escapeContext(for event: NSEvent) -> EscapeContext {
        var context = EscapeContext()
        context.isRepeat = event.isARepeat
        context.hasModifiers = !event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        context.hasAttachedPanel = attachedSheet != nil || (childWindows ?? []).contains(where: \.isVisible)
        if let client = firstResponder as? NSTextInputClient, client.hasMarkedText() {
            context.hasMarkedText = true
        }
        if let textView = firstResponder as? NSTextView {
            if textView.isFieldEditor, textView.delegate is NSSearchField {
                context.focus = .searchField(hasText: !textView.string.isEmpty)
            } else if textView.isEditable {
                context.focus = .textInput
            }
        }
        return context
    }
}
