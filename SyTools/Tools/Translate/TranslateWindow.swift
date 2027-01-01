import AppKit
import Carbon.HIToolbox
import Observation
import SwiftUI

/// 翻译窗口的显示状态。
@Observable
final class TranslateWindowState {
    var isPinned = false
    /// 每次打开时递增，视图据此把焦点放回原文框。
    var focusRequest = 0
}

/// 专门的翻译窗口：普通窗口，可以调大小、一直开着、⌘Tab 切换，适合翻译、润色、讲解整句整段。
final class TranslateWindowController: NSObject, NSWindowDelegate {
    static let identifier = NSUserInterfaceItemIdentifier("SyTools.Translate")
    static let autosaveName = "SyTools.Translate"

    let model: TranslateModel
    let state = TranslateWindowState()
    private unowned let service: TranslateService
    private var window: NSWindow?
    private var keyMonitor: Any?

    init(service: TranslateService) {
        self.service = service
        model = service.makeModel()
        super.init()
    }

    var isKeyAndVisible: Bool { window?.isVisible == true && window?.isKeyWindow == true }

    /// 打开窗口。带文字时换成这段文字立即翻译（目标语言如果手动选过就保留）。
    func show(text: String? = nil, sourceApp: NSRunningApplication? = nil, mode: TranslateMode? = nil) {
        let wasVisible = window?.isVisible == true
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if wasVisible { service.record(model) }
            model.sourceApp = sourceApp
            model.load(text, target: model.targetOverride, mode: mode)
        } else {
            if let sourceApp { model.sourceApp = sourceApp }
            if let mode { model.mode = mode }
            // 上次翻到一半就关了窗（关窗会停掉翻译），或者打完字没等翻译就关了：接着翻，不然一直停在「翻译中」。
            if !wasVisible { model.resume() }
        }
        let window = self.window ?? makeWindow()
        self.window = window
        AppServices.shared.windows.present(window)
        state.focusRequest += 1
    }

    func close() {
        window?.close()
    }

    #if DEBUG
    var windowIfLoaded: NSWindow? { window }
    #endif

    /// 钉在最前：切到别的 App 时窗口也留在上面。
    func togglePin() {
        state.isPinned.toggle()
        window?.level = state.isPinned ? .floating : .normal
    }

    func copyResult() {
        service.copyResult(of: model)
    }

    /// ⌘↩：把译文贴回打开窗口前的那个 App。
    func pasteBack() {
        service.pasteBack(model, into: model.sourceApp)
    }

    func windowWillClose(_ notification: Notification) {
        service.record(model)
        model.cancel()
        if state.isPinned { togglePin() }
    }

    private func makeWindow() -> NSWindow {
        let root = TranslateWindowView(model: model, state: state, service: service, controller: self)
        let controller = NSHostingController(rootView: root)
        controller.sceneBridgingOptions = [.all]
        let window = ToolWindow(contentViewController: controller)
        window.identifier = Self.identifier
        window.title = "翻译"
        // Esc 直接关窗（输入法正在打字时除外）。原文、译文都留着，下次打开还在。
        window.escapeRule = .closeImmediately
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.setContentSize(NSSize(width: 860, height: 620))
        window.delegate = self
        if !window.setFrameUsingName(Self.autosaveName) {
            window.center()
        }
        window.setFrameAutosaveName(Self.autosaveName)
        installKeyMonitor()
        return window
    }

    // MARK: - 键盘

    /// 原文框里的按键：每次按键（包括输入法打拼音、选字）让大模型重新计时；↩ 立即翻译，⇧↩ 换行。
    /// 输入法正在组字时 ↩ 照常交给输入法上屏。左边搜索框里的 ↩ 不管（它是单行输入框）。
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window, event.window === window,
                  let editor = window.firstResponder as? NSTextView, !editor.isFieldEditor
            else { return event }
            self.model.noteTyping()
            guard !editor.hasMarkedText(), [kVK_Return, kVK_ANSI_KeypadEnter].contains(Int(event.keyCode)) else { return event }
            switch event.modifierFlags.intersection([.command, .option, .control, .shift]) {
            case []:
                self.model.translateNow()
                return nil
            case .shift:
                editor.insertNewlineIgnoringFieldEditor(nil)
                return nil
            default:
                return event
            }
        }
    }
}

struct TranslateWindowView: View {
    @Bindable var model: TranslateModel
    @Bindable var state: TranslateWindowState
    let service: TranslateService
    let controller: TranslateWindowController
    @FocusState private var inputFocused: Bool
    @AppStorage("translate.window.showsHistory") private var showsHistory = true
    @State private var historyQuery = ""

    var body: some View {
        NavigationSplitView(columnVisibility: Binding(
            get: { showsHistory ? .all : .detailOnly },
            set: { showsHistory = $0 != .detailOnly }
        )) {
            TranslateHistorySidebar(history: service.history, query: $historyQuery) { entry in
                service.record(model)
                model.load(entry.text, source: entry.source, target: entry.target, mode: entry.mode ?? .translate)
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 250, max: 340)
        } detail: {
            detail
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("模式", selection: $model.mode) {
                    ForEach(TranslateMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 210)
                .help("⌘1 翻译 · ⌘2 润色 · ⌘3 解释")
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    controller.togglePin()
                } label: {
                    Label(state.isPinned ? "取消钉住" : "钉在最前", systemImage: state.isPinned ? "pin.fill" : "pin")
                }
                .help(state.isPinned ? "取消钉住（⌘P）" : "钉在最前：切到别的 App 时窗口也留在上面（⌘P）")
                Button {
                    service.showSettings()
                } label: {
                    Label("翻译设置", systemImage: "gearshape")
                }
                .help("翻译设置：大模型服务、语言")
            }
        }
        .background { shortcuts }
        .onAppear { inputFocused = true }
        .onChange(of: state.focusRequest) { inputFocused = true }
    }

    // MARK: - 内容

    private var detail: some View {
        VStack(spacing: 0) {
            languageRow
                .padding(.horizontal, 16)
                .frame(height: 36)
            Divider()
            // 两栏都撑满宽度：分栏的宽度跟着内容走，打出第一个字时（提示消失、结果还没出来）会被压成一条细线。
            VSplitView {
                inputArea
                    .frame(maxWidth: .infinity, minHeight: 90, idealHeight: 180, maxHeight: .infinity)
                resultsArea
                    .frame(maxWidth: .infinity, minHeight: 150, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(minWidth: 460, minHeight: 380)
    }

    @ViewBuilder
    private var languageRow: some View {
        HStack(spacing: 8) {
            switch model.mode {
            case .translate:
                TranslateLanguageBar(model: model)
            case .polish:
                Label("保持原文的语言，改得更自然地道", systemImage: "wand.and.stars")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            case .explain:
                Label("用\(TranslateLanguage.name(TranslateSettings.firstLanguage))讲解用词和语法", systemImage: "text.book.closed")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let app = model.sourceApp?.localizedName {
                Text("⌘↩ 贴回「\(app)」")
                    .font(AppFont.secondary)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }

    private var inputArea: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $model.input)
                .font(.system(size: 16))
                .scrollContentBackground(.hidden)
                .focused($inputFocused)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            if model.input.isEmpty {
                Text("输入或粘贴要\(model.mode.title)的文字，↩ \(model.mode.title)，⇧↩ 换行")
                    .font(.system(size: 16))
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 17)
                    .padding(.top, 10)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !model.input.isEmpty {
                HStack(spacing: 10) {
                    Text("\(model.trimmedInput.count) 字")
                        .font(AppFont.meta)
                        .foregroundStyle(.secondary)
                    Button {
                        model.input = ""
                        inputFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.borderless)
                    .help("清空原文")
                    .accessibilityLabel("清空原文")
                }
                .padding(10)
            }
        }
    }

    private var resultsArea: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if model.trimmedInput.isEmpty {
                    Text(model.mode.summary)
                        .font(.system(size: 13))
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 24)
                } else {
                    TranslateResultsView(model: model, service: service, textSize: 16)
                }
                if !service.hasReadyLLM, !asksForSetup {
                    llmHint
                }
            }
            .padding(16)
        }
        .background(.background.secondary.opacity(0.5))
    }

    /// 结果里已经在提示去设置大模型了，不用再提示一遍。
    private var asksForSetup: Bool {
        model.results.contains { if case .needsSetup = $0.state { true } else { false } }
    }

    private var llmHint: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "sparkles")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(SystemCompatibility.hasSystemTranslation ? "整句整段建议用大模型：译文更通顺，还能润色和讲解。" : "翻译要用大模型，它还能润色和讲解。")
                Text("在设置 › 翻译 里给 DeepSeek（或其他厂商）填上 API Key 就能用。")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("去设置…") { service.showSettings() }
                .controlSize(.small)
        }
        .font(.system(size: 12.5))
        .padding(12)
        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var footer: some View {
        HStack(spacing: 14) {
            Spacer()
            hint("↩", model.mode.title)
            hint("⇧↩", "换行")
            if model.sourceApp != nil { hint("⌘↩", "贴回") }
            hint("⇧⌘C", "复制")
            if model.mode == .translate { hint("⌘T", "互换") }
            hint("⌘S", "朗读")
            hint("⌘R", "重来")
            hint("⌘1/2/3", "模式")
        }
        .font(AppFont.meta)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .frame(height: 30)
    }

    private func hint(_ keys: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(label)
            Text(keys)
                .font(AppFont.keyCap)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
    }

    /// 窗口里的快捷键（按钮看不见，只用来接按键）。
    private var shortcuts: some View {
        Group {
            Button("复制并贴回") { controller.pasteBack() }
                .keyboardShortcut(.return, modifiers: .command)
            Button("复制译文") { controller.copyResult() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
            Button("互换语言") { model.swapLanguages() }
                .keyboardShortcut("t", modifiers: .command)
            Button("朗读") { service.speakResult(of: model) }
                .keyboardShortcut("s", modifiers: .command)
            Button("重新翻译") { model.retranslate() }
                .keyboardShortcut("r", modifiers: .command)
            Button("钉住") { controller.togglePin() }
                .keyboardShortcut("p", modifiers: .command)
            Button("原文") { inputFocused = true }
                .keyboardShortcut("l", modifiers: .command)
            Button("翻译模式") { model.mode = .translate }
                .keyboardShortcut("1", modifiers: .command)
            Button("润色模式") { model.mode = .polish }
                .keyboardShortcut("2", modifiers: .command)
            Button("解释模式") { model.mode = .explain }
                .keyboardShortcut("3", modifiers: .command)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }
}

/// 左侧的最近翻译：点一条把原文和译文方式放回来。
private struct TranslateHistorySidebar: View {
    let history: TranslateHistory
    @Binding var query: String
    let open: (TranslateHistoryEntry) -> Void

    private var entries: [TranslateHistoryEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return history.entries }
        return history.entries.filter {
            $0.text.localizedCaseInsensitiveContains(trimmed) || $0.result.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        List {
            ForEach(entries) { entry in
                Button {
                    open(entry)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.text)
                            .lineLimit(2)
                        Text(entry.result)
                            .font(AppFont.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Text("\((entry.mode ?? .translate).title) · \(entry.date.formatted(.relative(presentation: .named)))")
                            .font(AppFont.meta)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("删除这条") { history.remove(entry.id) }
                }
            }
        }
        .searchable(text: $query, placement: .sidebar, prompt: "搜索最近翻译")
        .overlay {
            if history.entries.isEmpty {
                ContentUnavailableView("还没有翻译记录", systemImage: "clock", description: Text("复制、贴回译文或关闭窗口时会记下来。"))
            }
        }
    }
}
