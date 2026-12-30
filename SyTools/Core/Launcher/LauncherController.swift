import AppKit
import Carbon.HIToolbox
import SwiftUI

/// 不激活应用就能接收键盘输入的浮动面板（Spotlight 的做法），
/// 这样前台浏览器保持不变，可以读取它的当前网页。
final class LauncherPanel: NSPanel {
    var onResignKey: () -> Void = {}

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: LauncherMetrics.width, height: LauncherMetrics.searchBarHeight),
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
        isMovable = false
        // 呼出、收起的动画由 SwiftUI 内容自己做，窗口本身不加系统动画。
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func resignKey() {
        super.resignKey()
        onResignKey()
    }

    override func cancelOperation(_ sender: Any?) {
        onResignKey()
    }
}

final class LauncherController {
    let model: LauncherModel
    private lazy var panel: LauncherPanel = makePanel()
    private lazy var shadow = WindowShadowFollower(window: panel)
    private var keyMonitor: Any?
    /// 逻辑上是否显示中。收起动画期间窗口还在屏幕上，但已经算作隐藏。
    private(set) var isActive = false
    /// 每次呼出、收起都递增：收起动画结束时，如果期间又呼出了，就不再关窗。
    private var generation = 0

    init(tools: [LauncherTool]) {
        model = LauncherModel(tools: tools)
        model.onLayoutChange = { [weak self] in self?.layoutChanged() }
        model.onDismiss = { [weak self] in self?.hide() }
    }

    func toggle() {
        isActive ? hide() : show()
    }

    /// 某个工具的全局快捷键：面板没显示就直接打开到这个工具；已经停在这个工具里就收起。
    func toggle(tool toolID: String) {
        if isActive, model.activeToolID == toolID {
            hide()
        } else if isActive {
            model.enterTool(ToolEntry(toolID: toolID))
        } else {
            show(entering: ToolEntry(toolID: toolID))
        }
    }

    func show(entering entry: ToolEntry? = nil) {
        let front = NSWorkspace.shared.frontmostApplication
        let frontmost = front == NSRunningApplication.current ? model.context.frontmostApp : front
        // 还没呼出：结果和高度直接就位，由呼出动画整体带出来。
        model.prepareForPresentation(context: LauncherContext(frontmostApp: frontmost), entering: entry)

        generation += 1
        // 收起动画还没结束时再次呼出：留在原位，从当前状态动画回来。
        if !panel.isVisible { positionOnActiveScreen() }
        isActive = true
        #if DEBUG
        if DebugOptions.noFocus { panel.orderFrontRegardless() } else { panel.makeKeyAndOrderFront(nil) }
        #else
        panel.makeKeyAndOrderFront(nil)
        #endif
        installKeyMonitor()
        // 等窗口先以「未显示」状态画出一帧，动画才有起点。
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isActive else { return }
            withAnimation(Motion.launcherShow) { self.model.isPresented = true }
            self.shadow.follow(for: Motion.seconds(0.3))
        }

        if BrowserBridge.isSupported(frontmost) {
            Task {
                let page = await BrowserBridge.currentPage(of: frontmost)
                guard self.isActive else { return }
                self.model.updateContext { $0.currentPage = page }
            }
        }
    }

    func hide() {
        guard isActive else { return }
        isActive = false
        removeKeyMonitor()
        generation += 1
        let current = generation
        withAnimation(Motion.launcherHide) { model.isPresented = false }
        shadow.follow(for: Motion.launcherHideDuration + 0.05)
        DispatchQueue.main.asyncAfter(deadline: .now() + Motion.launcherHideDuration + 0.02) { [weak self] in
            guard let self, self.generation == current else { return }
            self.panel.orderOut(nil)
        }
    }

    // MARK: - 窗口

    private func makePanel() -> LauncherPanel {
        let panel = LauncherPanel()
        let hosting = NSHostingView(rootView: LauncherView(model: model))
        hosting.sizingOptions = []
        panel.contentView = hosting
        panel.onResignKey = { [weak self] in self?.hide() }
        return panel
    }

    /// 窗口固定为最大高度，顶边在屏幕上方约 18% 处。
    private func positionOnActiveScreen() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let height = LauncherMetrics.maxPanelHeight
        let top = visible.maxY - visible.height * LauncherMetrics.topOffsetRatio
        let x = visible.midX - LauncherMetrics.width / 2
        let y = max(visible.minY, top - height)
        panel.setFrame(NSRect(x: x, y: y, width: LauncherMetrics.width, height: height), display: false)
    }

    /// 结果变了：显示中时玻璃板高度带动画追随，否则直接就位。
    /// 放到下一轮主循环：让结果行先不带动画地换好，只有高度这一项走动画（打字时行不闪）。
    private func layoutChanged() {
        let height = model.panelHeight
        guard isActive, panel.isVisible, !Motion.reduceMotion else {
            model.displayedHeight = height
            if panel.isVisible { shadow.follow(for: 0.05) }
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let target = self.model.panelHeight
            guard abs(self.model.displayedHeight - target) > 0.5 else { return }
            withAnimation(Motion.launcherResize) { self.model.displayedHeight = target }
            self.shadow.follow(for: Motion.seconds(0.4))
        }
    }

    // MARK: - 键盘

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            return self.handle(event) ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = nil
    }

    /// 返回 true 表示事件已处理。输入法正在组字时一律放行。
    private func handle(_ event: NSEvent) -> Bool {
        let editor = panel.firstResponder as? NSTextView
        model.activeTool?.noteKeyDown(launcher: model)
        if editor?.hasMarkedText() == true { return false }

        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let keyCode = Int(event.keyCode)
        // 工具有自己的界面时，先把按键交给工具（Esc、⌫ 仍由面板处理：返回、清空）。
        if model.actionTarget == nil, model.customViewActive, let tool = model.activeTool,
           keyCode != kVK_Escape, keyCode != kVK_Delete,
           tool.handleKey(LauncherKey(keyCode: keyCode, flags: flags, hasTextSelection: (editor?.selectedRange().length ?? 0) > 0), launcher: model) {
            return true
        }
        switch keyCode {
        case kVK_DownArrow:
            model.moveSelection(by: 1)
            return true
        case kVK_UpArrow:
            model.moveSelection(by: -1)
            return true
        case kVK_ANSI_N where flags == .control:
            model.moveSelection(by: 1)
            return true
        case kVK_ANSI_P where flags == .control:
            model.moveSelection(by: -1)
            return true
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if flags.contains(.command) {
                model.revealSelected()
            } else {
                model.activate()
            }
            return true
        case kVK_Tab where flags.isEmpty:
            // Tab 不移动焦点：能进入工具就进入，否则什么也不做。
            model.enterSelected()
            return true
        case kVK_ANSI_K where flags == .command:
            model.toggleActions()
            return true
        case kVK_Escape:
            // 由内向外一层层退：操作列表 → 清空输入 → 返回根搜索 → 收起面板。
            if model.actionTarget != nil {
                model.hideActions()
            } else if !model.query.isEmpty {
                model.query = ""
            } else if model.activeToolID != nil {
                model.exitTool()
            } else {
                hide()
            }
            return true
        case kVK_Delete where flags.isEmpty && model.query.isEmpty:
            // 输入框已经空了再按 ⌫：退出操作列表或工具（和删掉搜索框左侧的工具标签一样）。
            if model.actionTarget != nil {
                model.hideActions()
                return true
            }
            if model.activeToolID != nil {
                model.exitTool()
                return true
            }
            return false
        case kVK_ANSI_C where flags == .command:
            let hasTextSelection = (editor?.selectedRange().length ?? 0) > 0
            return hasTextSelection ? false : model.copySelected()
        case kVK_ANSI_W where flags == .command:
            hide()
            return true
        case kVK_ANSI_Comma where flags == .command:
            hide()
            AppServices.shared.windows.showSettings()
            return true
        default:
            if flags == .command, let digit = Self.digitKeys[Int(event.keyCode)] {
                model.activate(index: digit - 1)
                return true
            }
            return false
        }
    }

    private static let digitKeys: [Int: Int] = [
        kVK_ANSI_1: 1, kVK_ANSI_2: 2, kVK_ANSI_3: 3, kVK_ANSI_4: 4, kVK_ANSI_5: 5,
        kVK_ANSI_6: 6, kVK_ANSI_7: 7, kVK_ANSI_8: 8, kVK_ANSI_9: 9,
    ]
}

/// 透明窗口的阴影按内容的不透明区域计算，内容变形时系统不会自动重算。
/// 动画期间每一帧通知窗口重算阴影，让阴影跟着玻璃板伸缩、淡入淡出。
final class WindowShadowFollower: NSObject {
    private weak var window: NSWindow?
    private var link: CADisplayLink?
    private var deadline: CFTimeInterval = 0

    init(window: NSWindow) {
        self.window = window
    }

    func follow(for duration: TimeInterval) {
        deadline = max(deadline, CACurrentMediaTime() + duration)
        guard link == nil, let view = window?.contentView else { return }
        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        window?.invalidateShadow()
        guard CACurrentMediaTime() > deadline else { return }
        link.invalidate()
        self.link = nil
        // 最后一帧画完后再算一次，确保停在最终形状。
        DispatchQueue.main.async { [weak self] in self?.window?.invalidateShadow() }
    }
}
