import CoreServices
import Foundation
import Translation

/// 三种用法：翻译、润色（改写得更地道）、解释（逐句讲解）。润色和解释只有大模型能做。
nonisolated enum TranslateMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case translate, polish, explain

    var id: String { rawValue }

    var title: String {
        switch self {
        case .translate: "翻译"
        case .polish: "润色"
        case .explain: "解释"
        }
    }

    var summary: String {
        switch self {
        case .translate: "译成另一种语言"
        case .polish: "改得更自然地道，语言不变"
        case .explain: "翻译并逐句讲解用词和语法"
        }
    }
}

/// 一次翻译请求。语言用 BCP-47 标识；source 为 nil 表示没识别出来。
nonisolated struct TranslateRequest: Hashable, Sendable {
    var text: String
    var source: String?
    var target: String
    var mode: TranslateMode = .translate
}

/// 翻译过程中的进展：大模型边生成边显示。
nonisolated enum TranslateProgress: Equatable, Sendable {
    /// 推理模型还在思考（还没开始输出正文）。
    case thinking
    /// 到目前为止生成的全部文字。
    case text(String)
}

nonisolated enum TranslateFailure: LocalizedError, Equatable {
    /// 系统翻译支持这对语言，但语言包还没下载。
    case needsLanguageDownload(source: String, target: String)
    case unsupportedPair(source: String, target: String)
    case notConfigured(String)
    case server(String)
    case emptyResult
    /// 模型拒绝了这次请求（安全策略）。
    case refused

    var errorDescription: String? {
        switch self {
        case let .needsLanguageDownload(source, target):
            "系统翻译需要先下载「\(TranslateLanguage.name(source))」和「\(TranslateLanguage.name(target))」的语言包（只需一次）。"
        case let .unsupportedPair(source, target):
            "系统翻译不支持从\(TranslateLanguage.name(source))译成\(TranslateLanguage.name(target))。"
        case let .notConfigured(message):
            message
        case let .server(message):
            message
        case .emptyResult:
            "没有得到译文。"
        case .refused:
            "模型拒绝了这次请求。"
        }
    }
}

/// 翻译引擎。结果按引擎在列表里的顺序显示，第一个成功的译文就是 ↩ 复制的那个。
protocol TranslateEngine: AnyObject {
    var id: String { get }
    var name: String { get }
    var isEnabled: Bool { get }
    /// 能不能用在启动器根搜索的「实时译文」里（要快、不花钱）。
    var isFreeAndFast: Bool { get }
    func supports(_ mode: TranslateMode) -> Bool
    func translate(_ request: TranslateRequest, progress: @escaping (TranslateProgress) -> Void) async throws -> String
}

extension TranslateEngine {
    func supports(_ mode: TranslateMode) -> Bool { mode == .translate }

    func translate(_ request: TranslateRequest) async throws -> String {
        try await translate(request, progress: { _ in })
    }
}

// MARK: - 系统翻译

/// 苹果的离线翻译（Translation 框架）。语言包没下载时返回 `.needsLanguageDownload`，由设置页引导下载。
/// macOS 15 上只能挂在一个界面上翻译，所以那里不提供系统翻译（见 `SystemCompatibility.hasSystemTranslation`）。
@available(macOS 26, *)
final class AppleTranslateEngine: TranslateEngine {
    let id = "apple"
    let name = "系统翻译"
    let isFreeAndFast = true
    var isEnabled: Bool { TranslateSettings.appleEnabled }

    private var sessions: [String: TranslationSession] = [:]
    /// 「高质量」模型在这台 Mac 上用不了时记下来，之后直接用「快速」。
    private var highFidelityUnavailable = false

    static func status(source: String, target: String) async -> LanguageAvailability.Status {
        await LanguageAvailability().status(from: Locale.Language(identifier: source), to: Locale.Language(identifier: target))
    }

    func translate(_ request: TranslateRequest, progress: @escaping (TranslateProgress) -> Void) async throws -> String {
        let source = request.source ?? "en"
        if source == request.target {
            return request.text
        }
        switch await Self.status(source: source, target: request.target) {
        case .installed:
            break
        case .supported:
            throw TranslateFailure.needsLanguageDownload(source: source, target: request.target)
        case .unsupported:
            throw TranslateFailure.unsupportedPair(source: source, target: request.target)
        @unknown default:
            break
        }

        let wantsHighFidelity = SystemCompatibility.hasHighFidelityTranslation && TranslateSettings.appleHighFidelity && !highFidelityUnavailable
        do {
            return try await run(request.text, source: source, target: request.target, highFidelity: wantsHighFidelity)
        } catch TranslationError.notInstalled {
            throw TranslateFailure.needsLanguageDownload(source: source, target: request.target)
        } catch where wantsHighFidelity && !(error is CancellationError) {
            // 高质量模型失败（例如这台 Mac 不支持）：换快速模型再试一次。
            highFidelityUnavailable = true
            return try await run(request.text, source: source, target: request.target, highFidelity: false)
        }
    }

    private func run(_ text: String, source: String, target: String, highFidelity: Bool) async throws -> String {
        let key = "\(source)>\(target)>\(highFidelity)"
        let session = sessions[key] ?? makeSession(
            from: Locale.Language(identifier: source), to: Locale.Language(identifier: target), highFidelity: highFidelity
        )
        sessions[key] = session
        let response = try await session.translate(text)
        let result = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { throw TranslateFailure.emptyResult }
        return result
    }

    /// 26.4 起才能选模型，之前的版本用系统默认的。
    private func makeSession(from source: Locale.Language, to target: Locale.Language, highFidelity: Bool) -> TranslationSession {
        if #available(macOS 26.4, *) {
            TranslationSession(installedSource: source, target: target, preferredStrategy: highFidelity ? .highFidelity : .lowLatency)
        } else {
            TranslationSession(installedSource: source, target: target)
        }
    }
}

// MARK: - 系统词典

nonisolated struct DictionaryEntry: Equatable, Sendable {
    var headword: String
    var phonetic: String?
    /// 每一条是一个义项，前面带词性缩写（如「adj.」）。
    var senses: [String]
}

/// 查系统「词典」App 里的词典。优先用英汉词典（私有接口按名字挑；拿不到就用默认词典）。
nonisolated enum SystemDictionary {
    static let preferredNames = ["牛津英汉汉英词典", "简明英汉字典", "Oxford Chinese Dictionary"]

    static func lookup(_ word: String) -> DictionaryEntry? {
        let text = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let range = CFRange(location: 0, length: (text as NSString).length)
        let dictionary = preferredDictionary()
        guard let definition = DCSCopyTextDefinition(dictionary, text as CFString, range)?.takeRetainedValue() as String? else { return nil }
        return parse(definition)
    }

    /// 解析纯文本释义，例如：
    /// `ephemeral | BrE ɪˈfɛm(ə)r(ə)l, AmE əˈfɛm(ə)rəl | adjective ① figurative (short-lived) 短暂的 duǎnzàn de ‹pleasures›② …`
    static func parse(_ definition: String) -> DictionaryEntry? {
        let parts = definition.components(separatedBy: " | ")
        guard let head = parts.first?.trimmingCharacters(in: .whitespaces), !head.isEmpty else { return nil }
        let phonetic = parts.count >= 3 ? parts[1].trimmingCharacters(in: .whitespaces) : nil
        var body = parts.count >= 3 ? parts[2...].joined(separator: " | ") : (parts.count == 2 ? parts[1] : "")
        body = removePinyin(body)
        body = body.replacingOccurrences(of: " ‹", with: "（")
            .replacingOccurrences(of: "‹", with: "（")
            .replacingOccurrences(of: "›", with: "）")

        // 按词性和圈号编号切成义项。
        var senses: [String] = []
        var currentPart: String?
        let tokens = splitKeepingMarkers(body)
        for token in tokens {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let abbreviation = partOfSpeech[trimmed.lowercased()] {
                currentPart = abbreviation
                continue
            }
            let prefix = currentPart.map { $0 + " " } ?? ""
            senses.append(prefix + trimmed)
            currentPart = nil
        }
        if senses.isEmpty, !body.trimmingCharacters(in: .whitespaces).isEmpty {
            senses = [String(body.trimmingCharacters(in: .whitespaces).prefix(240))]
        }
        return DictionaryEntry(headword: head, phonetic: phonetic, senses: Array(senses.prefix(6)))
    }

    private static let partOfSpeech: [String: String] = [
        "noun": "n.", "plural noun": "pl. n.", "verb": "v.", "transitive verb": "vt.", "intransitive verb": "vi.",
        "adjective": "adj.", "adverb": "adv.", "preposition": "prep.", "conjunction": "conj.", "pronoun": "pron.",
        "exclamation": "int.", "interjection": "int.", "abbreviation": "abbr.", "prefix": "pref.", "suffix": "suff.",
        "phrasal verb": "phr. v.", "modal verb": "modal v.", "determiner": "det.", "numeral": "num.", "article": "art.",
    ]

    /// 在词性和圈号编号（①②…）前切开，词性单独成一段。
    private static func splitKeepingMarkers(_ text: String) -> [String] {
        let words = partOfSpeech.keys.sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        let pattern = "(?:(?<=^)|(?<=\\s)|(?<=[》）)]))(\(words))(?=\\s|$)|[①-⑳]"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [text] }
        let ns = text as NSString
        var pieces: [String] = []
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            pieces.append(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            if match.range(at: 1).location != NSNotFound {
                pieces.append(ns.substring(with: match.range(at: 1)))
                cursor = match.range.location + match.range.length
            } else {
                cursor = match.range.location + match.range.length
            }
        }
        pieces.append(ns.substring(from: cursor))
        return pieces
    }

    /// 去掉汉字后面的拼音注音（「短暂的 duǎnzàn de」→「短暂的」）。
    /// 只认带声调的音节和几个常见的轻声音节，免得把后面的英文词性（verb 等）也删掉。
    static func removePinyin(_ text: String) -> String {
        let toned = "[a-zü']*[āáǎàēéěèīíǐìōóǒòūúǔùǖǘǚǜ][a-zāáǎàēéěèīíǐìōóǒòūúǔùǖǘǚǜü']*"
        let neutral = "de|le|zi|men|ge|me|ne|ba|ma|zhe|guo|r"
        let word = "(?:\(toned)|\(neutral))(?![a-zāáǎàēéěèīíǐìōóǒòūúǔùǖǘǚǜü])"
        let pattern = "(?<=[\\p{Han}])(?:\\s+\(word))+(?=[\\s‹;；,，。.①-⑳]|$)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let ns = text as NSString
        return regex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: "")
    }

    // 私有接口：列出词典、取词典名。拿不到就返回 nil（用默认词典）。
    private typealias CopyAvailable = @convention(c) () -> Unmanaged<CFSet>?
    private typealias GetName = @convention(c) (UnsafeRawPointer) -> Unmanaged<CFString>?

    private static let cachedDictionary: DCSDictionary? = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreServices.framework/Frameworks/DictionaryServices.framework/DictionaryServices", RTLD_NOW),
              let copySymbol = dlsym(handle, "DCSCopyAvailableDictionaries"),
              let nameSymbol = dlsym(handle, "DCSDictionaryGetName")
        else { return nil }
        let copy = unsafeBitCast(copySymbol, to: CopyAvailable.self)
        let getName = unsafeBitCast(nameSymbol, to: GetName.self)
        guard let set = copy()?.takeRetainedValue() as? Set<AnyHashable> else { return nil }
        var byName: [String: AnyObject] = [:]
        for item in set {
            let object = item as AnyObject
            if let name = getName(Unmanaged.passUnretained(object).toOpaque())?.takeUnretainedValue() as String? {
                byName[name] = object
            }
        }
        for name in preferredNames {
            if let object = byName[name] { return unsafeBitCast(object, to: DCSDictionary.self) }
        }
        return nil
    }()

    private static func preferredDictionary() -> DCSDictionary? { cachedDictionary }
}
