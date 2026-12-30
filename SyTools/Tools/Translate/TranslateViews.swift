import SwiftUI

/// 语言栏：原文语言（自动识别或手动选）⇄ 目标语言。
struct TranslateLanguageBar: View {
    @Bindable var model: TranslateModel

    var body: some View {
        HStack(spacing: 4) {
            Menu {
                Button("自动识别") { model.sourceOverride = nil }
                Divider()
                ForEach(TranslateLanguage.common, id: \.self) { id in
                    Button(TranslateLanguage.name(id)) { model.sourceOverride = id }
                }
            } label: {
                Text(sourceLabel)
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .fixedSize()
            .help("原文语言")

            Button {
                model.swapLanguages()
            } label: {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .help("互换语言（⌘T）")
            .accessibilityLabel("互换语言")

            Menu {
                Button("按规则自动选择") { model.targetOverride = nil }
                Divider()
                ForEach(TranslateLanguage.common, id: \.self) { id in
                    Button(TranslateLanguage.name(id)) { model.targetOverride = id }
                }
            } label: {
                Text(TranslateLanguage.name(model.target))
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .fixedSize()
            .help("译成")
        }
        .font(.system(size: 12.5))
        .foregroundStyle(.secondary)
    }

    private var sourceLabel: String {
        if let override = model.sourceOverride { return TranslateLanguage.name(override) }
        if let detected = model.detectedSource { return "\(TranslateLanguage.name(detected))（自动）" }
        return "自动识别"
    }
}

/// 词典释义 + 各引擎的译文卡片。翻译窗口、启动器里的翻译、划词小窗共用。
struct TranslateResultsView: View {
    @Bindable var model: TranslateModel
    let service: TranslateService
    /// 译文字号：小窗和启动器 15，翻译窗口大一些。
    var textSize: CGFloat = 15

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let entry = model.dictionary {
                DictionaryCard(entry: entry) {
                    service.speak(entry.headword, language: "en")
                }
            }
            ForEach(model.results) { result in
                ResultCard(result: result, model: model, service: service, textSize: textSize)
            }
        }
    }
}

private struct ResultCard: View {
    let result: TranslateModel.EngineResult
    let model: TranslateModel
    let service: TranslateService
    let textSize: CGFloat
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(result.name)
                    .font(AppFont.secondary.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if case let .done(text) = result.state {
                    Button {
                        service.speak(text, language: model.mode == .polish ? model.source : model.target)
                    } label: {
                        Image(systemName: "speaker.wave.2")
                    }
                    .help("朗读（⌘S）")
                    .accessibilityLabel("朗读译文")
                    Button {
                        service.copy(text)
                        service.record(model)
                        copied = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.2))
                            copied = false
                        }
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    }
                    .help("复制译文")
                    .accessibilityLabel("复制译文")
                }
            }
            .buttonStyle(.borderless)
            .font(.system(size: 12))

            switch result.state {
            case .loading:
                progressLine(model.isWaitingToCopy ? "\(model.mode.title)中，完成后复制…" : "\(model.mode.title)中…")
            case .thinking:
                progressLine("思考中…")
            case let .streaming(text):
                resultText(text)
                    .opacity(0.85)
            case let .done(text):
                resultText(text)
            case let .waiting(previous):
                // 原文改了、大模型还在等停顿：改动前的译文变淡，写上什么时候更新。
                if let previous {
                    resultText(previous)
                        .opacity(0.4)
                }
                waitingLine
            case let .failed(message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            case let .needsSetup(message):
                VStack(alignment: .leading, spacing: 6) {
                    Text(message)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("打开设置…") { service.showSettings() }
                        .controlSize(.small)
                }
            case let .needsLanguageDownload(source, target):
                VStack(alignment: .leading, spacing: 6) {
                    Text(TranslateFailure.needsLanguageDownload(source: source, target: target).localizedDescription)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("去下载语言包…") { service.showSettings() }
                        .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// 行内 Markdown 不认列表和标题：把「- 」「* 」换成「• 」，去掉行首的「#」。
    static func bulletized(_ text: String) -> String {
        text.components(separatedBy: "\n").map { line in
            let trimmed = line.drop { $0 == " " }
            let indent = String(repeating: " ", count: line.count - trimmed.count)
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") { return indent + "• " + trimmed.dropFirst(2) }
            if trimmed.hasPrefix("#") { return indent + "**" + trimmed.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces) + "**" }
            return line
        }
        .joined(separator: "\n")
    }

    private var waitingLine: some View {
        Label(model.waitingHint, systemImage: "keyboard")
            .font(AppFont.secondary)
            .foregroundStyle(.secondary)
    }

    private func progressLine(_ label: String) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(label).foregroundStyle(.secondary)
        }
        .font(.system(size: 13))
    }

    /// 解释模式的输出是 Markdown（条目、加粗）；其他模式按纯文本显示。
    @ViewBuilder
    private func resultText(_ text: String) -> some View {
        Group {
            if model.mode == .explain, let rendered = try? AttributedString(
                markdown: Self.bulletized(text),
                options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            ) {
                Text(rendered)
            } else {
                Text(text)
            }
        }
        .font(.system(size: textSize))
        .lineSpacing(textSize > 15 ? 3 : 1)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct DictionaryCard: View {
    let entry: DictionaryEntry
    let speak: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(entry.headword)
                    .font(.system(size: 16, weight: .semibold))
                if let phonetic = entry.phonetic {
                    Text(phonetic)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button(action: speak) {
                    Image(systemName: "speaker.wave.2")
                }
                .buttonStyle(.borderless)
                .font(.system(size: 12))
                .help("朗读单词")
                .accessibilityLabel("朗读单词")
            }
            ForEach(Array(entry.senses.enumerated()), id: \.offset) { _, sense in
                Text(sense)
                    .font(.system(size: 13))
                    .foregroundStyle(.primary.opacity(0.85))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("系统词典")
                .font(AppFont.meta)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// 启动器里翻译工具的界面：输入就是启动器的搜索框，这里显示语言栏和译文。
struct TranslateLauncherContent: View {
    @Bindable var launcher: LauncherModel
    @Bindable var model: TranslateModel
    let service: TranslateService

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                TranslateLanguageBar(model: model)
                TranslateResultsView(model: model, service: service)
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 10)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { launcher.customContentHeight = $0 }
        }
        .scrollIndicators(.automatic)
        .onAppear {
            // 每次进入都从启动器的输入开始，手动选过的语言清掉。
            model.load(launcher.query)
            model.sourceApp = launcher.context.frontmostApp
        }
        .onChange(of: launcher.query) { _, query in
            if model.input != query { model.input = query }
        }
        .onChange(of: model.input) { _, input in
            // ⌘T 互换后译文换到了原文位置：同步回搜索框。
            if launcher.query != input { launcher.query = input }
        }
    }
}
