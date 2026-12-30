import Carbon.HIToolbox
import SwiftUI

/// 翻译工具接入启动器。
/// - 进入后（「翻译」「fy」「tr」，或 ⌥A）：搜索框就是原文，下面显示译文；输入为空时列出最近翻译。
/// - 根搜索：「截图翻译」命令；输入像一句话时，最后一行是「翻译」兜底项，副标题是实时译文。
struct TranslateLauncherTool: LauncherTool {
    static let toolID = "translate"

    let service: TranslateService

    var id: String { Self.toolID }
    let name = "翻译"
    var icon: LauncherItem.Icon { .symbol("translate", .indigo) }
    let keywords = ["fy", "fanyi", "tr", "translate", "trans"]
    let placeholder = "输入要翻译的文字"
    let summary = "快速翻译一句话（整段请用翻译窗口 ⌥A）"
    let isEnterable = true

    // MARK: - 工具界面

    func hasCustomView(for query: String) -> Bool { !query.isEmpty }

    func customView(launcher: LauncherModel) -> AnyView? {
        AnyView(TranslateLauncherContent(launcher: launcher, model: service.launcherModel, service: service))
    }

    /// 输入为空：最近翻译。↩ 把那段原文放回输入框再翻一次。
    func toolSections(for query: String, context: LauncherContext) -> [LauncherSection] {
        let items = service.history.entries.prefix(20).map { entry in
            LauncherItem(
                id: "history:" + entry.id.uuidString,
                title: Self.singleLine(entry.text),
                subtitle: Self.singleLine(entry.result),
                icon: .symbol("clock.arrow.circlepath", .gray),
                badge: entry.source.map { "\(TranslateLanguage.name($0)) → \(TranslateLanguage.name(entry.target))" },
                perform: {},
                copyText: entry.result,
                primaryHint: "再看一次",
                copyHint: "复制译文",
                enters: ToolEntry(toolID: Self.toolID, input: entry.text)
            )
        }
        return [LauncherSection(id: "history", title: "最近翻译", items: Array(items))]
    }

    func handleKey(_ key: LauncherKey, launcher: LauncherModel) -> Bool {
        let model = service.launcherModel
        switch key.keyCode {
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if key.flags == .command {
                let app = launcher.context.frontmostApp
                launcher.onDismiss()
                service.pasteBack(model, into: app)
                return true
            }
            if key.flags.isEmpty {
                // 大模型还在等停顿：立即翻，翻完再复制、关闭（这期间关掉了启动器或退出了翻译就不再复制）。
                service.copyWhenReady(model, stillWanted: { [weak launcher] in
                    launcher?.isPresented == true && launcher?.activeToolID == Self.toolID
                }, done: { [weak launcher] in
                    launcher?.onDismiss()
                })
                return true
            }
            return false
        case kVK_ANSI_T where key.flags == .command:
            model.swapLanguages()
            return true
        case kVK_ANSI_S where key.flags == .command:
            service.speakResult(of: model)
            return true
        case kVK_ANSI_P where key.flags == .command:
            service.detachLauncherTranslation(sourceApp: launcher.context.frontmostApp)
            launcher.onDismiss()
            return true
        case kVK_ANSI_O where key.flags == .command:
            let text = model.input
            let app = launcher.context.frontmostApp
            launcher.onDismiss()
            service.openWindow(text: text, sourceApp: app)
            return true
        case kVK_ANSI_C where key.flags == .command && !key.hasTextSelection:
            guard service.copyResult(of: model) else { return false }
            launcher.onDismiss()
            return true
        default:
            return false
        }
    }

    func noteKeyDown(launcher: LauncherModel) {
        service.launcherModel.noteTyping()
    }

    func footerHints(launcher: LauncherModel) -> [LauncherHint] {
        [
            LauncherHint(keys: "↩", label: "复制"),
            LauncherHint(keys: "⌘↩", label: "贴回"),
            LauncherHint(keys: "⌘O", label: "窗口"),
            LauncherHint(keys: "⌘P", label: "钉住"),
        ]
    }

    // MARK: - 根搜索

    private static let screenshotKeys = ["截图翻译", "ocr", "screenshot", "jietu", "截屏翻译"].map(TextKeys.init)
    private static let windowKeys = ["翻译窗口", "润色", "解释", "translate window", "polish", "fanyi chuangkou"].map(TextKeys.init)

    func rootSections(for query: String, context: LauncherContext) -> [LauncherSection] {
        guard !query.isEmpty else { return [] }
        let tokens = FuzzyMatcher.tokens(of: query)
        func score(_ keys: [TextKeys]) -> Double? {
            var total = 0.0
            for token in tokens {
                guard let best = keys.compactMap({ FuzzyMatcher.score(token: token, in: $0) }).max() else { return nil }
                total += best
            }
            return total / Double(tokens.count)
        }
        var items: [LauncherItem] = []
        if let value = score(Self.windowKeys) {
            items.append(LauncherItem(
                id: "cmd.translate.window",
                title: "翻译窗口",
                subtitle: "翻译、润色、讲解整句整段（⌥A）",
                icon: .symbol("macwindow", .indigo),
                badge: "命令",
                score: value,
                perform: { [service] in service.openWindow(sourceApp: context.frontmostApp) },
                primaryHint: "打开"
            ))
        }
        if let value = score(Self.screenshotKeys) {
            items.append(LauncherItem(
                id: "cmd.translate.screenshot",
                title: "截图翻译",
                subtitle: "框选屏幕上的文字，识别后翻译（⌥S）",
                icon: .symbol("text.viewfinder", .indigo),
                badge: "命令",
                score: value,
                perform: { [service] in service.translateScreenshot() },
                primaryHint: "执行"
            ))
        }
        guard !items.isEmpty else { return [] }
        return [LauncherSection(id: "translate-commands", title: "命令", items: items.sorted { $0.score > $1.score })]
    }

    func fallbackItems(for query: String, context: LauncherContext) -> [LauncherItem] {
        guard TranslateHeuristics.looksLikeText(query) else { return [] }
        service.preview.request(query)
        let entry = ToolEntry(toolID: Self.toolID, input: query)
        if let preview = service.preview.preview(for: query) {
            return [
                LauncherItem(
                    id: "fallback:translate",
                    title: Self.singleLine(preview.text),
                    subtitle: preview.label,
                    icon: icon,
                    perform: { [service] in
                        service.copy(preview.text)
                        if TranslateSettings.historyEnabled {
                            service.history.add(text: query, result: preview.text, source: LanguageDetector.detect(query), target: TranslateSettings.target(for: LanguageDetector.detect(query)))
                        }
                    },
                    copyText: preview.text,
                    primaryHint: "复制译文",
                    copyHint: "复制译文",
                    tabEntry: entry
                ),
            ]
        }
        return [
            LauncherItem(
                id: "fallback:translate",
                title: "翻译「\(query)」",
                subtitle: "在翻译里查看译文",
                icon: icon,
                perform: {},
                primaryHint: "翻译",
                enters: entry
            ),
        ]
    }

    private static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }
}
