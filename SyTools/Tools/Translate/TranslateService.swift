import AppKit
import AVFoundation
import Observation

/// 翻译工具的中枢：引擎、大模型服务、最近翻译、朗读，以及翻译窗口、划词、截图、贴回、钉住这些动作。
@Observable
final class TranslateService {
    /// 系统翻译；macOS 15 上没有，只用大模型。
    @ObservationIgnored private let systemTranslation: TranslateEngine? = {
        if #available(macOS 26, *), SystemCompatibility.hasSystemTranslation { AppleTranslateEngine() } else { nil }
    }()
    let llmServices: LLMServiceStore
    let history: TranslateHistory
    /// 启动器里翻译界面用的状态（输入就是启动器的搜索框）。
    let launcherModel: TranslateModel
    @ObservationIgnored let preview: TranslatePreview
    @ObservationIgnored private(set) lazy var panel = TranslatePanelController(service: self)
    @ObservationIgnored private(set) lazy var window = TranslateWindowController(service: self)
    @ObservationIgnored private let speaker = AVSpeechSynthesizer()
    /// 调试：--translate-mock 用一个假引擎代替真实引擎（截图检查界面用）。
    @ObservationIgnored var engineOverride: [TranslateEngine]?
    /// 打开设置里的翻译页（由窗口协调器提供）。
    @ObservationIgnored var showSettings: () -> Void = {}

    init(historyURL: URL?, llmStorage: LLMServiceStorage = .standard) {
        history = TranslateHistory(fileURL: historyURL)
        llmServices = LLMServiceStore(storage: llmStorage)
        var engineList: () -> [TranslateEngine] = { [] }
        launcherModel = TranslateModel(engines: { engineList() })
        preview = TranslatePreview(engines: { engineList() })
        engineList = { [weak self] in self?.engines ?? [] }
        launcherModel.onComplete = { [weak self] model in self?.applyAutoActions(model) }
    }

    /// 大模型服务排在前面（质量更好，按设置里的顺序）；系统翻译更快，会先出结果。
    var engines: [TranslateEngine] {
        if let engineOverride { return engineOverride }
        let llm: [TranslateEngine] = llmServices.readyServices.map {
            LLMTranslateEngine(service: $0, apiKey: llmServices.apiKey(for: $0))
        }
        return llm + [systemTranslation].compactMap(\.self)
    }

    /// 有没有配置好的大模型服务（没有时翻译窗口里提示去设置）。
    var hasReadyLLM: Bool { engineOverride != nil || !llmServices.readyServices.isEmpty }

    func makeModel() -> TranslateModel {
        let model = TranslateModel(engines: { [weak self] in self?.engines ?? [] })
        model.onComplete = { [weak self] model in self?.applyAutoActions(model) }
        return model
    }

    // MARK: - 翻译窗口

    /// ⌥A：打开翻译窗口；窗口已经在最前面时收起。
    func toggleWindow() {
        if window.isKeyAndVisible {
            window.close()
        } else {
            openWindow()
        }
    }

    /// 打开翻译窗口；带文字时换成这段文字并立即翻译。
    func openWindow(text: String? = nil, sourceApp: NSRunningApplication? = nil, mode: TranslateMode? = nil) {
        let front = NSWorkspace.shared.frontmostApplication
        let app = sourceApp ?? (front == NSRunningApplication.current ? nil : front)
        window.show(text: text, sourceApp: app, mode: mode)
    }

    // MARK: - 动作

    func copy(_ text: String) {
        let pasteboard = BookmarkActions.pasteboard
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    func speak(_ text: String, language: String?) {
        speaker.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: text)
        if let language {
            utterance.voice = AVSpeechSynthesisVoice(language: TranslateLanguage.speechLanguage(language))
        }
        speaker.speak(utterance)
    }

    func speakResult(of model: TranslateModel) {
        if let best = model.bestResult {
            speak(best, language: model.target)
        } else if !model.trimmedInput.isEmpty {
            speak(model.trimmedInput, language: model.source)
        }
    }

    /// 把一次有结果的翻译记进「最近翻译」。
    func record(_ model: TranslateModel) {
        guard TranslateSettings.historyEnabled, let best = model.bestResult else { return }
        history.add(text: model.trimmedInput, result: best, source: model.source, target: model.target, mode: model.mode)
    }

    /// 启动器、划词小窗里的 ↩：都翻完了就复制；还在等（停顿计时、正在翻）就立即翻，翻完再复制。
    /// 等的时候再按一次 ↩ 不等了，复制现有最好的译文。复制成功后调 done（关掉启动器或小窗）。
    /// 等到翻完时 stillWanted 返回 false（例如启动器已经关了）就什么也不做。
    func copyWhenReady(_ model: TranslateModel, stillWanted: @escaping () -> Bool = { true }, done: @escaping () -> Void) {
        guard !model.trimmedInput.isEmpty else { return }
        if model.isComplete || model.isWaitingToCopy {
            model.afterComplete = nil
            if copyResult(of: model) { done() }
            return
        }
        model.afterComplete = { [weak self] model in
            guard stillWanted() else { return }
            if self?.copyResult(of: model) == true { done() }
        }
        model.translateNow()
    }

    /// ↩：复制第一个译文。返回是否有东西可复制。
    @discardableResult
    func copyResult(of model: TranslateModel) -> Bool {
        guard let best = model.bestResult else { return false }
        copy(best)
        record(model)
        return true
    }

    /// ⌘↩：复制译文并贴回原来的 App（替换选中的原文）。
    func pasteBack(_ model: TranslateModel, into app: NSRunningApplication?) {
        guard let best = model.bestResult else { return }
        record(model)
        Task {
            if await PasteBack.paste(best, into: app) == .needsPermission {
                panel.showNotice(.accessibility)
            }
        }
    }

    // MARK: - 划词、截图、钉住

    /// ⌥D：翻译前台 App 里选中的文字；什么都没选中时打开启动器里的输入翻译。
    func translateSelection() {
        let front = NSWorkspace.shared.frontmostApplication
        if front == NSRunningApplication.current, panel.isVisible {
            // 在自己的小窗里再按一次：收起。
            panel.close()
            return
        }
        Task {
            switch await SelectionReader.read() {
            case let .text(text):
                panel.show(text: text, sourceApp: front)
            case .empty:
                AppServices.shared.launcher.toggle(tool: TranslateLauncherTool.toolID)
            case .needsPermission:
                panel.showNotice(.accessibility)
            }
        }
    }

    /// ⌥S：框选屏幕区域，识别文字后翻译。框选一结束小窗就出来（显示截图和「正在识别」），
    /// 识别完换成原文接着翻译；以前要等识别完才出窗口，大选区时像卡住了一样。
    func translateScreenshot() {
        let front = NSWorkspace.shared.frontmostApplication
        AppServices.shared.launcher.hide()
        Task {
            switch await ScreenTextRecognizer.capture() {
            case let .image(image):
                panel.showRecognizing(image, sourceApp: front)
            case .cancelled:
                break
            case .needsPermission:
                panel.showNotice(.screenRecording)
            case let .failed(message):
                panel.showNotice(.message(message))
            }
        }
    }

    /// ⌘P（启动器里）：把当前的翻译分离成钉住的小窗，留在屏幕上。
    func detachLauncherTranslation(sourceApp: NSRunningApplication?) {
        let model = launcherModel
        guard !model.trimmedInput.isEmpty else { return }
        record(model)
        panel.show(text: model.input, sourceApp: sourceApp, source: model.sourceOverride, target: model.targetOverride, pinned: true, position: .topCenter)
    }

    // MARK: -

    private func applyAutoActions(_ model: TranslateModel) {
        guard let best = model.bestResult else { return }
        if TranslateSettings.autoCopy { copy(best) }
        if TranslateSettings.autoSpeak { speak(best, language: model.target) }
    }
}

/// 启动器根搜索里「翻译」兜底项的实时译文：停顿 0.3 秒后，用免费、快速的引擎（系统翻译）翻一下。
/// 大模型要花钱，不用在这里。
final class TranslatePreview {
    struct Preview: Equatable {
        var query: String
        var text: String
        var label: String
    }

    var onUpdate: () -> Void = {}
    private(set) var latest: Preview?
    private var pendingQuery: String?
    private var task: Task<Void, Never>?
    private let engines: () -> [TranslateEngine]

    init(engines: @escaping () -> [TranslateEngine]) {
        self.engines = engines
    }

    func preview(for query: String) -> Preview? {
        latest?.query == query ? latest : nil
    }

    func request(_ query: String) {
        guard latest?.query != query, pendingQuery != query else { return }
        task?.cancel()
        pendingQuery = query
        guard let engine = engines().first(where: { $0.isEnabled && $0.isFreeAndFast }) else { return }
        task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let source = LanguageDetector.detect(query)
            let target = TranslateSettings.target(for: source)
            guard let text = try? await engine.translate(TranslateRequest(text: query, source: source, target: target)),
                  !Task.isCancelled, let self, self.pendingQuery == query
            else { return }
            let from = source.map(TranslateLanguage.name) ?? "自动识别"
            self.latest = Preview(query: query, text: text, label: "\(from) → \(TranslateLanguage.name(target)) · \(engine.name)")
            self.pendingQuery = nil
            self.onUpdate()
        }
    }
}
