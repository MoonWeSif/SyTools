import AppKit
import Observation

/// 大模型什么时候翻译（设置 › 翻译）。系统翻译免费又快，一直是边打边翻。
nonisolated enum TranslateLLMTrigger: String, Codable, CaseIterable, Identifiable, Sendable {
    case pause
    case longPause
    case enterOnly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .pause: "停顿 1.5 秒后自动翻译"
        case .longPause: "停顿 3 秒后自动翻译"
        case .enterOnly: "只在按 ↩ 时翻译"
        }
    }

    /// 停顿多久自动翻；nil 表示只在按 ↩ 时。
    var delay: Duration? {
        switch self {
        case .pause: .milliseconds(1500)
        case .longPause: .seconds(3)
        case .enterOnly: nil
        }
    }
}

/// 一个翻译界面（翻译窗口、启动器里的翻译、划词小窗）的状态：原文、模式、语言、各引擎的结果。
///
/// 打字时两种引擎分开触发：
/// - 系统翻译（免费、在本机）：停顿 0.4 秒就翻，边打边看大意；
/// - 大模型（按量收费、要等生成）：停顿久一些（默认 1.5 秒）或按 ↩ 才翻。
///   停顿从最后一次按键算起（`noteTyping()`），用输入法打拼音、选字时不会开始翻。
/// 换一段文字、切模式、换语言、⌘R 是明确的操作，所有引擎立即翻。翻过的结果记一些，删了又打回来不再请求。
@Observable
final class TranslateModel {
    struct EngineResult: Identifiable, Equatable {
        enum State: Equatable {
            case loading
            /// 推理模型在思考，还没开始输出。
            case thinking
            /// 正在生成，已经生成的部分。
            case streaming(String)
            case done(String)
            case failed(String)
            case needsLanguageDownload(source: String, target: String)
            /// 没有能用的引擎（例如润色、解释需要大模型），提示去设置。
            case needsSetup(String)
            /// 大模型在等你停下来（或按 ↩）才翻；previous 是原文改动前的译文，淡色显示。
            case waiting(previous: String?)

            var isFinished: Bool {
                switch self {
                case .loading, .thinking, .streaming, .waiting: false
                case .done, .failed, .needsLanguageDownload, .needsSetup: true
                }
            }

            /// 卡片上显示的文字（等待时是改动前的译文）。
            var text: String? {
                switch self {
                case let .streaming(text), let .done(text): text
                case let .waiting(previous): previous
                default: nil
                }
            }
        }

        let id: String
        var name: String
        var state: State
    }

    var input = "" {
        didSet {
            guard input != oldValue, !isBatching else { return }
            inputChanged()
        }
    }
    /// 翻译、润色、解释。
    var mode: TranslateMode = .translate {
        didSet { if mode != oldValue, !isBatching { translateAll() } }
    }
    /// 手动选的原文语言；nil 表示自动识别。
    var sourceOverride: String? {
        didSet { if sourceOverride != oldValue, !isBatching { translateAll() } }
    }
    /// 手动选的目标语言；nil 表示按规则（原文是第一语言就译成第二语言，否则译成第一语言）。
    var targetOverride: String? {
        didSet { if targetOverride != oldValue, !isBatching { translateAll() } }
    }
    private(set) var detectedSource: String?
    private(set) var results: [EngineResult] = []
    private(set) var dictionary: DictionaryEntry?
    /// 当前原文的所有引擎都结束了（成功或失败）。大模型还在等停顿时不算。
    private(set) var isComplete = false
    /// 这段文字是从哪个 App 选中的（⌘↩ 贴回去用）。
    @ObservationIgnored var sourceApp: NSRunningApplication?

    @ObservationIgnored private let engines: () -> [TranslateEngine]
    @ObservationIgnored private let lookUpWord: (String) -> DictionaryEntry?
    /// 每次翻完（所有引擎都结束）调用：自动复制、自动朗读。
    @ObservationIgnored var onComplete: (TranslateModel) -> Void = { _ in }
    /// 只用一次：这次翻完之后要做的事（启动器、划词小窗里按 ↩：翻完再复制）。原文一改、关掉就作废。
    /// 界面据此显示「完成后复制」，所以要被观察。
    var afterComplete: ((TranslateModel) -> Void)?
    /// 系统翻译这类免费、快速的引擎：原文停顿多久就翻。
    @ObservationIgnored var fastDelay: Duration = .milliseconds(400)
    /// 大模型：停顿多久自动翻；nil 表示只在按 ↩ 时。
    @ObservationIgnored var slowDelay: () -> Duration? = { TranslateSettings.llmTrigger.delay }

    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var fastTimer: Task<Void, Never>?
    @ObservationIgnored private var slowTimer: Task<Void, Never>?
    /// 原文每改一次（或换模式、语言、⌘R）加一。
    @ObservationIgnored private var generation = 0
    /// 每个引擎现在的结果是第几次的（开始翻就记上）。和 generation 不同就是旧原文的结果。
    @ObservationIgnored private var resultGeneration: [String: Int] = [:]
    @ObservationIgnored private var dictionaryGeneration = -1
    /// generation 对应的原文（去掉首尾空白）。只是首尾多了空格、换行，不算改动。
    @ObservationIgnored private var currentText = ""
    @ObservationIgnored private var cache = TranslateResultCache(limit: 20)
    @ObservationIgnored private var isBatching = false

    init(engines: @escaping () -> [TranslateEngine], lookUpWord: @escaping (String) -> DictionaryEntry? = SystemDictionary.lookup) {
        self.engines = engines
        self.lookUpWord = lookUpWord
    }

    var trimmedInput: String { input.trimmingCharacters(in: .whitespacesAndNewlines) }
    var source: String? { sourceOverride ?? detectedSource }
    var target: String { targetOverride ?? TranslateSettings.target(for: source) }

    /// 第一个成功的译文（↩ 复制、⌘↩ 贴回、朗读都用它）。
    var bestResult: String? {
        for result in results {
            if case let .done(text) = result.state { return text }
        }
        return nil
    }

    /// 按了 ↩，正在等翻完再复制。
    var isWaitingToCopy: Bool { afterComplete != nil }

    /// 大模型卡片在等停顿时的提示。
    var waitingHint: String {
        slowDelay() == nil ? "按 ↩ \(mode.title)" : "停顿后\(mode.title) · ↩ 立即\(mode.title)"
    }

    /// 换一段新文字，立即翻译（划词、截图、钉住、从最近翻译里打开时用）。
    func load(_ text: String, source: String? = nil, target: String? = nil, mode: TranslateMode? = nil) {
        isBatching = true
        input = text
        sourceOverride = source
        targetOverride = target
        if let mode { self.mode = mode }
        isBatching = false
        translateAll()
    }

    /// ⌘T：交换语言，把译文换到原文位置，往回翻。只在翻译模式下有意义。
    func swapLanguages() {
        guard mode == .translate else { return }
        let newSource = target
        let newTarget = source ?? TranslateSettings.firstLanguage
        isBatching = true
        if let best = bestResult { input = best }
        sourceOverride = newSource
        targetOverride = newTarget
        isBatching = false
        translateAll()
    }

    /// ⌘R：重新翻，不用记下的结果。
    func retranslate() { translateAll(useCache: false) }

    /// ↩：不等停顿，马上翻（包括大模型）。已经翻好或正在翻的不重复请求。
    func translateNow() {
        guard !trimmedInput.isEmpty else { return }
        cancelTimers()
        let active = activeEngines()
        guard !active.isEmpty else {
            start(only: nil)
            return
        }
        let pending = active.filter { resultGeneration[$0.id] != generation }.map(\.id)
        if pending.isEmpty {
            checkComplete()
        } else {
            start(only: Set(pending))
        }
    }

    /// 按了一个键（包括输入法打拼音、选字）：大模型的停顿重新计时。
    func noteTyping() {
        guard slowTimer != nil, let delay = slowDelay() else { return }
        scheduleSlow(after: delay)
    }

    /// 重新打开翻译窗口：上次关窗时没翻完的接着翻；在等停顿的大模型接着等。
    func resume() {
        guard !trimmedInput.isEmpty, !isComplete else { return }
        let active = activeEngines()
        guard !active.isEmpty else {
            start(only: nil)
            return
        }
        var pending: Set<String> = []
        var slowWaiting = false
        for engine in active {
            let state = results.first { $0.id == engine.id }?.state
            if case .waiting = state {
                slowWaiting = true
            } else if resultGeneration[engine.id] != generation || state?.isFinished != true {
                pending.insert(engine.id)
            }
        }
        if !pending.isEmpty { start(only: pending) }
        if slowWaiting, let delay = slowDelay() { scheduleSlow(after: delay) }
    }

    func cancel() {
        cancelTimers()
        cancelTasks()
        afterComplete = nil
    }

    // MARK: - 触发

    /// 打字改了原文：系统翻译停顿后翻，大模型等更久的停顿或 ↩。翻过的直接用记下的结果。
    private func inputChanged() {
        let text = trimmedInput
        guard text != currentText else { return }
        currentText = text
        generation += 1
        afterComplete = nil
        cancelTimers()
        cancelTasks()
        isComplete = false
        guard !text.isEmpty else {
            detectedSource = nil
            results = []
            dictionary = nil
            return
        }
        detectedSource = LanguageDetector.detect(text)
        let request = currentRequest(text)
        let active = activeEngines()
        var fastPending = active.isEmpty
        var slowPending = false
        results = active.map { engine in
            let existing = results.first { $0.id == engine.id }
            if let cached = cache.result(for: request, engine: engine.id) {
                resultGeneration[engine.id] = generation
                return EngineResult(id: engine.id, name: engine.name, state: .done(cached))
            }
            if engine.isFreeAndFast {
                fastPending = true
                // 旧译文先留着，停顿后更新。
                return existing ?? EngineResult(id: engine.id, name: engine.name, state: .loading)
            }
            slowPending = true
            return EngineResult(id: engine.id, name: engine.name, state: .waiting(previous: existing?.state.text))
        }
        if fastPending {
            let current = generation
            fastTimer = Task { [weak self, fastDelay] in
                try? await Task.sleep(for: fastDelay)
                guard !Task.isCancelled, let self, self.generation == current else { return }
                self.fastTimer = nil
                self.runPending(fast: true)
            }
        }
        if slowPending, let delay = slowDelay() { scheduleSlow(after: delay) }
        checkComplete()
    }

    /// 换了一段文字、模式、语言，或 ⌘R：所有引擎立即翻。
    private func translateAll(useCache: Bool = true) {
        cancelTimers()
        cancelTasks()
        afterComplete = nil
        currentText = trimmedInput
        generation += 1
        isComplete = false
        guard !currentText.isEmpty else {
            detectedSource = nil
            results = []
            dictionary = nil
            return
        }
        start(only: nil, useCache: useCache)
    }

    private func scheduleSlow(after delay: Duration) {
        slowTimer?.cancel()
        let current = generation
        slowTimer = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.generation == current else { return }
            self.slowTimer = nil
            self.runPending(fast: false)
        }
    }

    /// 停顿到了：翻还没为当前原文翻过的那一类引擎。
    private func runPending(fast: Bool) {
        let active = activeEngines()
        guard !active.isEmpty else {
            start(only: nil)
            return
        }
        let pending = active.filter { $0.isFreeAndFast == fast && resultGeneration[$0.id] != generation }.map(\.id)
        if !pending.isEmpty { start(only: Set(pending)) }
    }

    private func cancelTimers() {
        fastTimer?.cancel()
        fastTimer = nil
        slowTimer?.cancel()
        slowTimer = nil
    }

    private func cancelTasks() {
        tasks.values.forEach { $0.cancel() }
        tasks = [:]
    }

    // MARK: - 翻译

    private func activeEngines() -> [TranslateEngine] {
        let currentMode = mode
        return engines().filter { $0.isEnabled && $0.supports(currentMode) }
    }

    private func currentRequest(_ text: String) -> TranslateRequest {
        TranslateRequest(text: text, source: source, target: target, mode: mode)
    }

    /// 用当前原文翻译：only 为 nil 时所有引擎都翻，否则只翻这些；其余引擎的结果不动。
    private func start(only selected: Set<String>?, useCache: Bool = true) {
        let text = trimmedInput
        guard !text.isEmpty else { return }
        detectedSource = LanguageDetector.detect(text)
        let request = currentRequest(text)
        if dictionaryGeneration != generation {
            dictionaryGeneration = generation
            if mode == .translate, TranslateSettings.dictionaryEnabled, TranslateHeuristics.isSingleWord(text), TranslateLanguage.family(request.source ?? "") == "en" {
                dictionary = lookUpWord(text)
            } else {
                dictionary = nil
            }
        }

        let active = activeEngines()
        guard !active.isEmpty else {
            let message = mode == .translate
                ? "没有能用的翻译引擎。在设置 › 翻译 里添加大模型服务（例如填入 DeepSeek 的 API Key）\(SystemCompatibility.hasSystemTranslation ? "，或者打开系统翻译" : "")。"
                : "\(mode.title)需要大模型。在设置 › 翻译 里添加一个大模型服务（例如填入 DeepSeek 的 API Key）。"
            results = [EngineResult(id: "none", name: mode.title, state: .needsSetup(message))]
            isComplete = true
            afterComplete = nil
            return
        }
        isComplete = false
        var launches: [TranslateEngine] = []
        results = active.map { engine in
            let existing = results.first { $0.id == engine.id }
            guard selected?.contains(engine.id) ?? true else {
                return existing ?? EngineResult(
                    id: engine.id, name: engine.name,
                    state: engine.isFreeAndFast ? .loading : .waiting(previous: nil)
                )
            }
            tasks[engine.id]?.cancel()
            tasks[engine.id] = nil
            resultGeneration[engine.id] = generation
            if useCache, let cached = cache.result(for: request, engine: engine.id) {
                return EngineResult(id: engine.id, name: engine.name, state: .done(cached))
            }
            launches.append(engine)
            return EngineResult(id: engine.id, name: engine.name, state: .loading)
        }
        for engine in launches { launch(engine, request) }
        checkComplete()
    }

    private func launch(_ engine: TranslateEngine, _ request: TranslateRequest) {
        let engineID = engine.id
        let current = generation
        tasks[engineID] = Task { [weak self] in
            let state: EngineResult.State
            do {
                let text = try await engine.translate(request) { progress in
                    guard !Task.isCancelled, let self, self.generation == current, self.resultGeneration[engineID] == current else { return }
                    switch progress {
                    case .thinking: self.update(engineID: engineID, state: .thinking)
                    case let .text(partial): self.update(engineID: engineID, state: .streaming(partial))
                    }
                }
                self?.cache.store(text, for: request, engine: engineID)
                state = .done(text)
            } catch is CancellationError {
                return
            } catch let failure as TranslateFailure {
                if case let .needsLanguageDownload(source, target) = failure {
                    state = .needsLanguageDownload(source: source, target: target)
                } else {
                    state = .failed(failure.localizedDescription)
                }
            } catch {
                state = .failed(error.localizedDescription)
            }
            guard !Task.isCancelled, let self, self.generation == current, self.resultGeneration[engineID] == current else { return }
            self.tasks[engineID] = nil
            self.finish(engineID: engineID, state: state)
        }
    }

    private func update(engineID: String, state: EngineResult.State) {
        guard let index = results.firstIndex(where: { $0.id == engineID }), !results[index].state.isFinished else { return }
        results[index].state = state
    }

    private func finish(engineID: String, state: EngineResult.State) {
        guard let index = results.firstIndex(where: { $0.id == engineID }) else { return }
        results[index].state = state
        checkComplete()
    }

    /// 当前原文的所有引擎都结束了：只通知一次。
    private func checkComplete() {
        let done = !results.isEmpty && results.allSatisfy { $0.state.isFinished && resultGeneration[$0.id] == generation }
        guard done, !isComplete else { return }
        isComplete = true
        onComplete(self)
        if let action = afterComplete {
            afterComplete = nil
            action(self)
        }
    }
}

/// 最近翻过的结果（按原文、语言、模式、引擎）。删了又打回来时直接用，不再请求。
private struct TranslateResultCache {
    let limit: Int
    private var order: [TranslateRequest] = []
    private var results: [TranslateRequest: [String: String]] = [:]

    init(limit: Int) {
        self.limit = limit
    }

    func result(for request: TranslateRequest, engine: String) -> String? {
        results[request]?[engine]
    }

    mutating func store(_ text: String, for request: TranslateRequest, engine: String) {
        if results[request] == nil {
            order.append(request)
            if order.count > limit { results[order.removeFirst()] = nil }
        }
        results[request, default: [:]][engine] = text
    }
}
