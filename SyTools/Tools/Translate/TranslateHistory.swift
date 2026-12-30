import Foundation

nonisolated struct TranslateHistoryEntry: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var text: String
    var result: String
    var source: String?
    var target: String
    var date: Date
    /// 翻译、润色还是解释（旧记录没有，按翻译算）。
    var mode: TranslateMode?
}

/// 最近翻译（只存在本机，最多 100 条，同一段原文在同一种模式下只留最新一条）。
/// 10 分钟内接着改同一段话（开头大半相同）时，替换最新那条，不新增。
@Observable
final class TranslateHistory {
    static let limit = 100
    /// 多久之内接着改的算同一段话。
    static let revisionWindow: TimeInterval = 10 * 60

    private(set) var entries: [TranslateHistoryEntry] = []
    @ObservationIgnored private let fileURL: URL?

    init(fileURL: URL?) {
        self.fileURL = fileURL
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder.history.decode([TranslateHistoryEntry].self, from: data) {
            entries = Array(decoded.prefix(Self.limit))
        }
    }

    func add(text: String, result: String, source: String?, target: String, mode: TranslateMode = .translate, date: Date = Date()) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !result.isEmpty else { return }
        entries.removeAll { $0.text == trimmed && ($0.mode ?? .translate) == mode }
        if let latest = entries.first, (latest.mode ?? .translate) == mode,
           abs(date.timeIntervalSince(latest.date)) < Self.revisionWindow,
           Self.isRevision(latest.text, of: trimmed) {
            entries.removeFirst()
        }
        entries.insert(TranslateHistoryEntry(text: trimmed, result: result, source: source, target: target, date: date, mode: mode), at: 0)
        if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
        save()
    }

    /// 两段原文是不是同一段话改出来的：共同开头至少 4 个字，并且占较短那段的六成以上。
    static func isRevision(_ old: String, of new: String) -> Bool {
        let common = zip(old, new).prefix { $0 == $1 }.count
        let shorter = min(old.count, new.count)
        return common >= 4 && Double(common) >= Double(shorter) * 0.6
    }

    func remove(_ id: UUID) {
        entries.removeAll { $0.id == id }
        save()
    }

    func clear() {
        entries = []
        save()
    }

    private func save() {
        guard let fileURL else { return }
        guard let data = try? JSONEncoder.history.encode(entries) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}

private extension JSONDecoder {
    /// 日期按默认方式存（带小数的秒数），读回来和写进去完全一样。
    nonisolated static var history: JSONDecoder { JSONDecoder() }
}

private extension JSONEncoder {
    nonisolated static var history: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        return encoder
    }
}
