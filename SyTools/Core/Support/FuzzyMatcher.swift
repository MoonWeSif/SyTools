import Foundation

/// 一段文本的搜索键：小写原文、分词，以及中文的拼音全拼 / 首字母。
nonisolated struct TextKeys: Sendable {
    let lower: String
    let words: [String]
    let joined: String
    let initials: String

    static let empty = TextKeys(lower: "", words: [], joined: "", initials: "")

    init(lower: String, words: [String], joined: String, initials: String) {
        self.lower = lower
        self.words = words
        self.joined = joined
        self.initials = initials
    }

    init(_ text: String) {
        let lower = text.lowercased()
        let latin = FuzzyMatcher.containsCJK(text) ? FuzzyMatcher.latinized(text) : lower
        let words = latin.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        self.init(
            lower: lower,
            words: words,
            joined: words.joined(),
            initials: words.compactMap(\.first).map(String.init).joined()
        )
    }
}

/// 启动器和书签列表共用的模糊匹配：支持多关键词、拼音全拼、拼音首字母、域名。
nonisolated enum FuzzyMatcher {
    static func tokens(of query: String) -> [String] {
        query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
    }

    static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value)
        }
    }

    /// 「书签 GitHub」→「shu qian github」
    static func latinized(_ text: String) -> String {
        let mutable = NSMutableString(string: text) as CFMutableString
        CFStringTransform(mutable, nil, kCFStringTransformMandarinLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripCombiningMarks, false)
        return (mutable as String).lowercased()
    }

    /// 对一段文本打分，没有匹配返回 nil。
    static func score(token: String, in keys: TextKeys) -> Double? {
        guard !token.isEmpty, !keys.lower.isEmpty else { return nil }
        if keys.lower.hasPrefix(token) { return 100 }
        if keys.words.contains(where: { $0.hasPrefix(token) }) { return 85 }
        if keys.lower.contains(token) { return 70 }
        if token.count >= 2 {
            if keys.initials.hasPrefix(token) { return 78 }
            if startsAtWordBoundary(token, words: keys.words) { return 72 }
            if keys.initials.contains(token) { return 55 }
        }
        if keys.joined.contains(token) { return 45 }
        // 容错匹配（少打/打错个别字母）：只在原文里找，并且字母要挨得够近，避免长标题里零散命中。
        if token.count >= 3, let span = compactSubsequenceSpan(token, in: keys.lower), span <= token.count * 2 {
            return 15
        }
        return nil
    }

    /// 支持跨词连续输入，例如「shuqian」匹配「shu qian」。
    private static func startsAtWordBoundary(_ token: String, words: [String]) -> Bool {
        guard words.count > 1 else { return false }
        for start in words.indices {
            var remaining = Substring(token)
            for word in words[start...] {
                if remaining.isEmpty { break }
                if remaining.hasPrefix(word) {
                    remaining = remaining.dropFirst(word.count)
                } else if word.hasPrefix(remaining) {
                    remaining = ""
                } else {
                    break
                }
            }
            if remaining.isEmpty { return true }
        }
        return false
    }

    /// 在 haystack 中按顺序找到 needle 的所有字符，返回最短跨度（字符数）；找不到返回 nil。
    private static func compactSubsequenceSpan(_ needle: String, in haystack: String) -> Int? {
        let target = Array(needle)
        let text = Array(haystack)
        guard let first = target.first, target.count <= text.count else { return nil }
        var best: Int?
        for start in text.indices where text[start] == first {
            var matched = 1
            var position = start + 1
            while matched < target.count, position < text.count {
                if text[position] == target[matched] { matched += 1 }
                position += 1
            }
            guard matched == target.count else { break }
            let span = position - start
            if best == nil || span < best! { best = span }
        }
        return best
    }
}
