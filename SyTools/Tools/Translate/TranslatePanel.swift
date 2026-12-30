import AppKit
import Carbon.HIToolbox
import Observation
import SwiftUI

/// 划词翻译、截图翻译、钉住的翻译用的小窗。不激活应用就能接收键盘输入（和启动器一样），
/// 原来的 App 保持在前台；没钉住时点别处就关闭。
final class TranslatePanel: NSPanel {
    var onResignKey: () -> Void = {}

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: TranslatePanelController.width, height: 200),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        animationBehavior = .utilityWindow
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func resignKey() {
        super.resignKey()
        onResignKey()
    }

    override func cancelOperation(_ sender: Any?) {
        orderOut(nil)
    }
}

/// 小窗的显示状态。
@Observable
final class TranslatePanelState {
    enum Notice: Equatable {
        case accessibility
        case screenRecording
        case nothingRecognized
        case message(String)
    }

    /// 截图翻译：截完图、正在识别文字。
    struct Recognition {
        let id = UUID()
        let thumbnail: NSImage
        let startedAt = Date()
    }

    var isPinned = false
    var notice: Notice?
    /// 不为 nil 时显示截图缩略图和「正在识别文字」，识别完换成原文和译文。
    var recognition: Recognition?
    /// 每次显示时递增，视图据此把焦点放回原文框。
    var presentationCount = 0
}

final class TranslatePanelController {
    static let width: CGFloat = 420
    static let maxHeight: CGFloat = 560

    enum Position { case nearMouse, topCenter }

    let model: TranslateModel
    let state = TranslatePanelState()
    private unowned let service: TranslateService
    private var panel: TranslatePanel?
    private var shadow: WindowShadowFollower?
    private var keyMonitor: Any?
    private var contentHeight: CGFloat = 200
    private var recognitionTask: Task<Void, Never>?

    init(service: TranslateService) {
        self.service = service
        model = service.makeModel()
    }

    var isVisible: Bool { panel?.isVisible == true }

    /// 显示一段要翻译的文字（划词、截图、从启动器钉住）。
    func show(
        text: String,
        sourceApp: NSRunningApplication?,
        source: String? = nil,
        target: String? = nil,
        pinned: Bool = false,
        position: Position? = nil
    ) {
        if isVisible, !state.isPinned { recordIfUseful() }
        cancelRecognition()
        state.notice = nil
        if pinned { state.isPinned = true }
        model.sourceApp = sourceApp
        model.load(text, source: source, target: target)
        present(position: position)
    }

    /// 截图翻译：截完图马上显示小窗（缩略图和「正在识别文字」），识别完换成原文接着翻译；没识别到文字就在同一个小窗里提示。
    /// 识别中途关掉小窗（Esc）就放弃这次识别，结果不再弹出来。
    func showRecognizing(
        _ image: CGImage,
        sourceApp: NSRunningApplication?,
        recognize: @escaping (CGImage) async -> String? = ScreenTextRecognizer.recognizeInBackground
    ) {
        if isVisible, !state.isPinned { recordIfUseful() }
        cancelRecognition()
        state.notice = nil
        // 清掉上一段原文和译文：识别中按 ↩ 不会复制到上一次的译文。
        model.load("")
        model.sourceApp = sourceApp
        let thumbnail = ScreenTextRecognizer.thumbnail(of: image)
        let recognition = TranslatePanelState.Recognition(thumbnail: NSImage(cgImage: thumbnail, size: .zero))
        state.recognition = recognition
        present(position: nil)
        recognitionTask = Task { [weak self] in
            let text = await recognize(image)?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let self, !Task.isCancelled, self.state.recognition?.id == recognition.id else { return }
            self.recognitionTask = nil
            self.state.recognition = nil
            if let text, !text.isEmpty {
                self.model.load(text)
            } else {
                self.state.notice = .nothingRecognized
            }
        }
    }

    /// 没有文字可翻，只显示一条提示（缺权限、没识别到文字）。
    func showNotice(_ notice: TranslatePanelState.Notice) {
        cancelRecognition()
        state.notice = notice
        present(position: nil)
    }

    func close() {
        recordIfUseful()
        cancelRecognition()
        removeKeyMonitor()
        panel?.orderOut(nil)
        model.cancel()
        state.isPinned = false
        state.notice = nil
    }

    private func cancelRecognition() {
        recognitionTask?.cancel()
        recognitionTask = nil
        state.recognition = nil
    }

    func togglePin() {
        state.isPinned.toggle()
    }

    /// ⌘O：把这段文字搬到翻译窗口里（可以润色、讲解，地方更大）。
    func openInWindow() {
        let text = model.input
        let app = model.sourceApp
        let target = model.targetOverride
        close()
        service.openWindow(text: text, sourceApp: app)
        if let target { service.window.model.targetOverride = target }
    }

    /// 视图上报内容高度：窗口顶边不动，向下伸缩。
    func contentHeightChanged(_ height: CGFloat) {
        contentHeight = min(max(height, 80), Self.maxHeight)
        guard let panel, panel.isVisible else { return }
        var frame = panel.frame
        let top = frame.maxY
        frame.size.height = contentHeight
        frame.origin.y = top - contentHeight
        if let visible = panel.screen?.visibleFrame, frame.minY < visible.minY {
            // 碰到屏幕底边：整体上移。
            frame.origin.y = visible.minY
        }
        panel.setFrame(frame, display: true)
        shadow?.follow(for: 0.05)
    }

    // MARK: -

    private func present(position: Position?) {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        state.presentationCount += 1
        if !panel.isVisible || position != nil {
            place(panel, at: position ?? (TranslatePanelPosition.current == .topCenter ? .topCenter : .nearMouse))
        }
        #if DEBUG
        if DebugOptions.noFocus { panel.orderFrontRegardless() } else { panel.makeKeyAndOrderFront(nil) }
        #else
        panel.makeKeyAndOrderFront(nil)
        #endif
        installKeyMonitor()
        shadow?.follow(for: 0.3)
    }

    private func makePanel() -> TranslatePanel {
        let panel = TranslatePanel()
        let view = TranslatePanelView(model: model, state: state, service: service, controller: self)
        let hosting = NSHostingView(rootView: view)
        hosting.sizingOptions = []
        panel.contentView = hosting
        panel.onResignKey = { [weak self] in
            guard let self, !self.state.isPinned else { return }
            self.close()
        }
        shadow = WindowShadowFollower(window: panel)
        return panel
    }

    private func place(_ panel: TranslatePanel, at position: Position) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let width = Self.width
        let height = contentHeight
        var origin: NSPoint
        switch position {
        case .nearMouse:
            // 鼠标右下方一点；放不下就翻到另一边。
            origin = NSPoint(x: mouse.x + 12, y: mouse.y - 16 - height)
            if origin.x + width > visible.maxX { origin.x = mouse.x - 12 - width }
            if origin.y < visible.minY { origin.y = min(mouse.y + 16, visible.maxY - height) }
        case .topCenter:
            origin = NSPoint(x: visible.midX - width / 2, y: visible.maxY - visible.height * 0.18 - height)
        }
        origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - width - 8)
        origin.y = min(max(origin.y, visible.minY + 8), visible.maxY - height - 8)
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: false)
    }

    private func recordIfUseful() {
        guard isVisible, state.notice == nil, state.recognition == nil else { return }
        service.record(model)
    }

    // MARK: - 键盘

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let panel = self.panel, event.window === panel else { return event }
            return self.handle(event, in: panel) ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    private func handle(_ event: NSEvent, in panel: NSPanel) -> Bool {
        let editor = panel.firstResponder as? NSTextView
        // 每次按键（包括输入法打拼音、选字）让大模型重新计时。
        if editor != nil { model.noteTyping() }
        if editor?.hasMarkedText() == true { return false }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // 正在识别截图：只有关闭、钉住有意义。
        if state.recognition != nil {
            switch Int(event.keyCode) {
            case kVK_Escape:
                close()
                return true
            case kVK_ANSI_W where flags == .command:
                close()
                return true
            case kVK_ANSI_P where flags == .command:
                togglePin()
                return true
            default:
                return false
            }
        }
        switch Int(event.keyCode) {
        case kVK_Escape:
            close()
            return true
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if flags == .command {
                let app = model.sourceApp
                close()
                service.pasteBack(model, into: app)
                return true
            }
            if flags.isEmpty {
                // 大模型还在等停顿：立即翻，翻完再复制、关闭。
                service.copyWhenReady(model) { [weak self] in self?.close() }
                return true
            }
            if flags == .shift, let editor {
                editor.insertNewlineIgnoringFieldEditor(nil)
                return true
            }
            return false
        case kVK_ANSI_T where flags == .command:
            model.swapLanguages()
            return true
        case kVK_ANSI_S where flags == .command:
            service.speakResult(of: model)
            return true
        case kVK_ANSI_P where flags == .command:
            togglePin()
            return true
        case kVK_ANSI_O where flags == .command:
            openInWindow()
            return true
        case kVK_ANSI_W where flags == .command:
            close()
            return true
        case kVK_ANSI_C where flags == .command:
            if (editor?.selectedRange().length ?? 0) > 0 { return false }
            return service.copyResult(of: model)
        default:
            return false
        }
    }
}

/// 小窗的内容：语言栏、可编辑的原文、译文、按键提示。
struct TranslatePanelView: View {
    @Bindable var model: TranslateModel
    @Bindable var state: TranslatePanelState
    let service: TranslateService
    let controller: TranslatePanelController
    @FocusState private var inputFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().padding(.horizontal, 12)
            if let notice = state.notice {
                NoticeView(notice: notice, close: controller.close)
                    .padding(14)
            } else if let recognition = state.recognition {
                RecognizingView(recognition: recognition)
                    .padding(14)
            } else {
                TextField("输入要翻译的文字", text: $model.input, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .lineLimit(1...6)
                    .focused($inputFocused)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                Divider().padding(.horizontal, 12)
                ScrollView {
                    TranslateResultsView(model: model, service: service)
                        .padding(12)
                }
                .frame(maxHeight: 400)
                .fixedSize(horizontal: false, vertical: true)
                footer
            }
        }
        .frame(width: TranslatePanelController.width)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { controller.contentHeightChanged($0) }
        .clipShape(shape)
        .glassEffect(.regular, in: shape)
        .frame(maxHeight: .infinity, alignment: .top)
        .onChange(of: state.presentationCount) { inputFocused = false }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if state.notice == nil, state.recognition == nil {
                TranslateLanguageBar(model: model)
            } else {
                Text(isScreenshot ? "截图翻译" : "翻译")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if state.notice == nil, state.recognition == nil {
                Button {
                    controller.openInWindow()
                } label: {
                    Image(systemName: "macwindow")
                        .foregroundStyle(.secondary)
                }
                .help("在翻译窗口中打开（⌘O）")
                .accessibilityLabel("在翻译窗口中打开")
            }
            Button {
                controller.togglePin()
            } label: {
                Image(systemName: state.isPinned ? "pin.fill" : "pin")
                    .foregroundStyle(state.isPinned ? Color.accentColor : Color.secondary)
            }
            .help(state.isPinned ? "取消钉住（⌘P）" : "钉住：点别处也不关闭（⌘P）")
            .accessibilityLabel(state.isPinned ? "取消钉住" : "钉住")
            Button {
                controller.close()
            } label: {
                Image(systemName: "xmark")
                    .foregroundStyle(.secondary)
            }
            .help("关闭（Esc）")
            .accessibilityLabel("关闭")
        }
        .buttonStyle(.borderless)
        .font(.system(size: 12))
        .padding(.horizontal, 12)
        .frame(height: 36)
    }

    /// 截图翻译的识别中、没识别到文字、缺屏幕录制权限、截图失败：标题写「截图翻译」。
    private var isScreenshot: Bool {
        if state.recognition != nil { return true }
        switch state.notice {
        case .nothingRecognized, .screenRecording, .message: return true
        case .accessibility, nil: return false
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Spacer()
            hint("↩", "复制")
            if model.sourceApp != nil { hint("⌘↩", "贴回") }
            hint("⌘T", "互换")
            hint("⌘S", "朗读")
        }
        .font(AppFont.meta)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 28)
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
}

/// 截图翻译识别文字时：截下来的图和「正在识别文字」，超过 1 秒显示已经等了几秒（看得出没卡住）。
private struct RecognizingView: View {
    let recognition: TranslatePanelState.Recognition

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(nsImage: recognition.thumbnail)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: 150)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.quaternary))
                .frame(maxWidth: .infinity)
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                TimelineView(.periodic(from: recognition.startedAt, by: 1)) { context in
                    let seconds = Int(context.date.timeIntervalSince(recognition.startedAt))
                    Text(seconds >= 1 ? "正在识别文字…（\(seconds) 秒）" : "正在识别文字…")
                        .monospacedDigit()
                }
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct NoticeView: View {
    let notice: TranslatePanelState.Notice
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: symbol)
                .font(.system(size: 13, weight: .medium))
            Text(detail)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                if let action {
                    Button(action.title) {
                        action.run()
                        close()
                    }
                    .controlSize(.small)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var title: String {
        switch notice {
        case .accessibility: "需要「辅助功能」权限"
        case .screenRecording: "需要「屏幕录制」权限"
        case .nothingRecognized: "没有识别到文字"
        case .message: "截图翻译没有完成"
        }
    }

    private var symbol: String {
        switch notice {
        case .accessibility, .screenRecording: "lock.shield"
        case .nothingRecognized: "text.viewfinder"
        case .message: "exclamationmark.triangle"
        }
    }

    private var detail: String {
        switch notice {
        case .accessibility:
            "划词翻译要读取其他 App 里选中的文字，贴回译文要模拟粘贴，这两件事都需要这个权限。在系统设置 › 隐私与安全性 › 辅助功能 里打开 SyTools，然后再按一次快捷键。"
        case .screenRecording:
            "截图翻译要读取屏幕内容。在系统设置 › 隐私与安全性 › 屏幕与系统录音 里打开 SyTools；打开后系统可能要求重新启动 SyTools。"
        case .nothingRecognized:
            "框选的区域里没有认出文字，换一块文字更清楚的区域再试。"
        case let .message(message):
            message
        }
    }

    private var action: (title: String, run: () -> Void)? {
        switch notice {
        case .accessibility: ("打开系统设置", AccessibilityPermission.openSettings)
        case .screenRecording: ("打开系统设置", ScreenRecordingPermission.openSettings)
        case .nothingRecognized, .message: nil
        }
    }
}
