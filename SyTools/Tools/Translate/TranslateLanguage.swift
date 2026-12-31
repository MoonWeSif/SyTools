import Foundation
import NaturalLanguage

/// 翻译用到的语言（BCP-47 标识，例如 zh-Hans、en）。
nonisolated enum TranslateLanguage {
    /// 设置和语言菜单里列出的语言，按中文用户常用程度排。
    static let common = ["zh-Hans", "en", "zh-Hant", "ja", "ko", "fr", "de", "es", "ru", "it", "pt", "ar", "th", "vi"]

    static func name(_ identifier: String) -> String {
        switch identifier {
        case "zh-Hans": return "简体中文"
        case "zh-Hant": return "繁体中文"
        default:
            return Locale(identifier: "zh-Hans").localizedString(forLanguageCode: identifier) ?? identifier
        }
    }

    /// 朗读用的语音语言。
    static func speechLanguage(_ identifier: String) -> String {
        switch identifier {
        case "zh-Hans": return "zh-CN"
        case "zh-Hant": return "zh-TW"
        case "en": return "en-US"
        case "ja": return "ja-JP"
        case "ko": return "ko-KR"
        default: return identifier
        }
    }

    /// 同一种语言的不同写法算同一种（简体、繁体中文都算中文），决定目标语言时用。
    static func family(_ identifier: String) -> String {
        String(identifier.split(separator: "-").first ?? Substring(identifier))
    }
}

/// 识别一段文字的语言，决定往哪个方向翻（见 `TranslateSettings.target`：中文译成英文，其他译成中文）。
///
/// 系统的语言识别（NLLanguageRecognizer）对整句很准，但有几种情况要先自己判断（2026-12-10 实测，见 docs §14）：
/// - 中英混写（「这个 PR 的 CI 跑挂了」）：按字母数系统会认成英文。改成比汉字数和英文单词数。
/// - 单个英文单词、很短的英文短语：系统常认成别的欧洲语言（die → 德语，fine → 意大利语）。
/// - 不能给系统设「优先中文、英文」的权重：权重会把法语、德语等全压成英语，繁体压成简体。
nonisolated enum LanguageDetector {
    static func detect(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var han = 0, kana = 0, hangul = 0, ascii = 0, letters = 0
        var hanText = String.UnicodeScalarView()
        for scalar in trimmed.unicodeScalars where scalar.properties.isAlphabetic {
            letters += 1
            switch scalar.value {
            case 0x4E00...0x9FFF, 0x3400...0x4DBF, 0xF900...0xFAFF:
                han += 1
                hanText.append(scalar)
            case 0x3040...0x30FF, 0x31F0...0x31FF: kana += 1
            case 0xAC00...0xD7AF, 0x1100...0x11FF, 0x3130...0x318F: hangul += 1
            case 0x41...0x5A, 0x61...0x7A: ascii += 1
            default: break
            }
        }
        guard letters > 0 else { return nil }
        if kana > 0 { return "ja" }
        if hangul > 0 { return "ko" }

        // 含英文字母的词（「build」「API」「don't」）。
        let englishWords = trimmed
            .split { !$0.isLetter && $0 != "'" && $0 != "’" }
            .filter { word in word.unicodeScalars.contains { (0x41...0x5A).contains($0.value) || (0x61...0x7A).contains($0.value) } }
            .count

        // 有汉字，且汉字不少于英文单词：中文（中英混写也算）。英文里夹个中文人名仍按英文。
        if han > 0, han >= 2 || englishWords == 0, han >= englishWords {
            if let top = topLanguage(String(hanText), among: ["zh-Hans", "zh-Hant"]),
               top.language == "zh-Hant", top.confidence >= 0.8 {
                return "zh-Hant"
            }
            return "zh-Hans"
        }

        // 除了（少量）汉字，只有英文字母：默认英语，系统很有把握时才认成别的语言。
        if ascii == letters - han {
            if englishWords <= 1 { return "en" }
            let isShort = trimmed.count <= 24 || englishWords <= 3
            if let top = topLanguage(trimmed, among: TranslateLanguage.common),
               top.language != "en", top.confidence >= (isShort ? 0.9 : 0.6) {
                return top.language
            }
            return "en"
        }

        // 带重音字母（é ñ ü ß）、西里尔字母、阿拉伯字母等：交给系统。
        return topLanguage(trimmed, among: TranslateLanguage.common)?.language
    }

    /// 系统识别出的最可能的语言和把握（0～1）。
    private static func topLanguage(_ text: String, among candidates: [String]) -> (language: String, confidence: Double)? {
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = candidates.compactMap(Self.nlLanguage)
        recognizer.processString(text)
        guard let best = recognizer.languageHypotheses(withMaximum: 1).first,
              let identifier = Self.identifier(best.key) else { return nil }
        return (identifier, best.value)
    }

    private static func nlLanguage(_ identifier: String) -> NLLanguage? {
        switch identifier {
        case "zh-Hans": return .simplifiedChinese
        case "zh-Hant": return .traditionalChinese
        default: return NLLanguage(rawValue: identifier)
        }
    }

    private static func identifier(_ language: NLLanguage) -> String? {
        switch language {
        case .simplifiedChinese: return "zh-Hans"
        case .traditionalChinese: return "zh-Hant"
        case .undetermined: return nil
        default: return language.rawValue
        }
    }
}

/// 翻译设置。存在本机；打开「同步设置」后在几台 Mac 之间同步（App/SyncedSettings.swift）。
nonisolated enum TranslateSettings {
    static let firstLanguageKey = "translate.firstLanguage"
    static let secondLanguageKey = "translate.secondLanguage"
    static let appleEnabledKey = "translate.engine.apple"
    static let appleQualityKey = "translate.engine.apple.highFidelity"
    static let dictionaryEnabledKey = "translate.engine.dictionary"
    static let llmEnabledKey = "translate.engine.llm"
    static let llmBaseURLKey = "translate.llm.baseURL"
    static let llmModelKey = "translate.llm.model"
    static let autoCopyKey = "translate.autoCopy"
    static let autoSpeakKey = "translate.autoSpeak"
    static let panelPositionKey = "translate.panelPosition"
    static let historyEnabledKey = "translate.history"
    static let llmTriggerKey = "translate.llmTrigger"
    /// 大模型服务列表（JSON）。下面几个 llm 开头的是旧版只有一个服务时的设置，只用来迁移。
    static let llmServicesKey = "translate.llm.services"

    static let keychainService = "com.syferie.SyTools.translate"
    static let llmKeyAccount = "llm.apiKey"

    static var defaults: UserDefaults { .standard }

    static var firstLanguage: String { defaults.string(forKey: firstLanguageKey) ?? "zh-Hans" }
    static var secondLanguage: String { defaults.string(forKey: secondLanguageKey) ?? "en" }

    static func flag(_ key: String, default value: Bool) -> Bool {
        defaults.object(forKey: key) == nil ? value : defaults.bool(forKey: key)
    }

    static var appleEnabled: Bool { flag(appleEnabledKey, default: true) }
    static var appleHighFidelity: Bool { flag(appleQualityKey, default: true) }
    static var dictionaryEnabled: Bool { flag(dictionaryEnabledKey, default: true) }
    static var llmEnabled: Bool { flag(llmEnabledKey, default: false) }
    static var autoCopy: Bool { flag(autoCopyKey, default: false) }
    static var autoSpeak: Bool { flag(autoSpeakKey, default: false) }
    static var historyEnabled: Bool { flag(historyEnabledKey, default: true) }
    /// 打字时大模型什么时候翻（系统翻译一直边打边翻）。
    static var llmTrigger: TranslateLLMTrigger {
        defaults.string(forKey: llmTriggerKey).flatMap(TranslateLLMTrigger.init(rawValue:)) ?? .pause
    }
    static var llmBaseURL: String { defaults.string(forKey: llmBaseURLKey) ?? "https://api.deepseek.com/v1" }
    static var llmModel: String { defaults.string(forKey: llmModelKey) ?? "deepseek-chat" }
    static var llmAPIKey: String { Keychain.password(account: llmKeyAccount, service: keychainService) ?? "" }

    static func setLLMAPIKey(_ key: String) {
        Keychain.setPassword(key, account: llmKeyAccount, service: keychainService, label: "SyTools 翻译 API Key")
    }

    /// 原文是第一语言（同一种语言的不同写法也算）就译成第二语言，否则译成第一语言。
    static func target(for source: String?, first: String = firstLanguage, second: String = secondLanguage) -> String {
        guard let source else { return first }
        return TranslateLanguage.family(source) == TranslateLanguage.family(first) ? second : first
    }
}

/// 划词翻译窗出现在哪。
nonisolated enum TranslatePanelPosition: String, Codable, CaseIterable, Identifiable {
    case nearMouse, topCenter
    var id: String { rawValue }
    var title: String {
        switch self {
        case .nearMouse: "鼠标旁边"
        case .topCenter: "屏幕上方居中"
        }
    }

    static var current: TranslatePanelPosition {
        UserDefaults.standard.string(forKey: TranslateSettings.panelPositionKey).flatMap(Self.init(rawValue:)) ?? .nearMouse
    }
}

/// 判断启动器里输入的文字值不值得出现「翻译」兜底项。
nonisolated enum TranslateHeuristics {
    static func looksLikeText(_ query: String) -> Bool {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !URLHelpers.looksLikeURL(text) else { return false }
        if FuzzyMatcher.containsCJK(text) {
            return text.unicodeScalars.filter { (0x4E00...0x9FFF).contains($0.value) }.count >= 2
        }
        let words = text.split(whereSeparator: \.isWhitespace).filter { $0.contains(where: \.isLetter) }
        return words.count >= 2
    }

    /// 单个英文单词（查词典）。
    static func isSingleWord(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (2...40).contains(trimmed.count) else { return false }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            (0x41...0x5A).contains(scalar.value) || (0x61...0x7A).contains(scalar.value) || scalar == "-" || scalar == "'"
        }
    }
}
