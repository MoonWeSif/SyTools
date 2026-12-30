import Foundation

/// 内容区的显示方式。快捷键与 Finder 一致按位置排：列表 ⌘1、网格 ⌘2（第 2 期）、表格 ⌘3。
nonisolated enum BookmarkViewMode: String, Codable, CaseIterable, Sendable {
    case list
    case table

    var title: String {
        switch self {
        case .list: "列表"
        case .table: "表格"
        }
    }

    var symbol: String {
        switch self {
        case .list: "list.bullet"
        case .table: "tablecells"
        }
    }

    var shortcutKey: Character {
        switch self {
        case .list: "1"
        case .table: "3"
        }
    }
}

nonisolated enum BookmarkSortKey: String, Codable, CaseIterable, Sendable {
    case created
    case lastOpened
    case openCount
    case title
    case host

    var title: String {
        switch self {
        case .created: "添加时间"
        case .lastOpened: "上次打开"
        case .openCount: "打开次数"
        case .title: "名称"
        case .host: "网站"
        }
    }

    /// 时间和次数默认从大到小，文字默认从 A 到 Z。
    var defaultAscending: Bool {
        switch self {
        case .created, .lastOpened, .openCount: false
        case .title, .host: true
        }
    }
}

nonisolated struct BookmarkSort: Codable, Equatable, Hashable, Sendable {
    var key: BookmarkSortKey
    var ascending: Bool

    init(_ key: BookmarkSortKey, ascending: Bool? = nil) {
        self.key = key
        self.ascending = ascending ?? key.defaultAscending
    }

    func sorted(_ bookmarks: [Bookmark]) -> [Bookmark] {
        bookmarks.sorted(by: areInIncreasingOrder)
    }

    /// 主键相同时按添加时间（新的在前）、再按 ID 排，保证顺序稳定。
    func areInIncreasingOrder(_ a: Bookmark, _ b: Bookmark) -> Bool {
        let primary: ComparisonResult
        switch key {
        case .created: primary = Self.compare(a.createdAt, b.createdAt)
        case .lastOpened: primary = Self.compare(a.lastOpenedSortDate, b.lastOpenedSortDate)
        case .openCount: primary = Self.compare(a.openCount, b.openCount)
        case .title: primary = a.displayTitle.localizedStandardCompare(b.displayTitle)
        case .host: primary = a.displayHost.localizedStandardCompare(b.displayHost)
        }
        if primary != .orderedSame {
            return ascending ? primary == .orderedAscending : primary == .orderedDescending
        }
        if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
        return a.id < b.id
    }

    private static func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
        a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame)
    }
}

nonisolated enum BookmarkGrouping: String, Codable, CaseIterable, Sendable {
    case none
    case folder
    case site
    case dateAdded

    var title: String {
        switch self {
        case .none: "不分组"
        case .folder: "文件夹"
        case .site: "网站"
        case .dateAdded: "添加日期"
        }
    }
}

/// 每个侧边栏项各自记住的显示偏好（只存在本机）。
nonisolated struct ListPreferences: Codable, Equatable, Sendable {
    var viewMode: BookmarkViewMode
    var sort: BookmarkSort
    var grouping: BookmarkGrouping

    init(viewMode: BookmarkViewMode = .list, sort: BookmarkSort = BookmarkSort(.created), grouping: BookmarkGrouping = .none) {
        self.viewMode = viewMode
        self.sort = sort
        self.grouping = grouping
    }

    private enum CodingKeys: String, CodingKey { case viewMode, sort, grouping }

    /// 宽容解码：更新版本存的值（例如以后的网格视图）在这里不认识时用默认值。
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        viewMode = (try? c.decode(BookmarkViewMode.self, forKey: .viewMode)) ?? .list
        sort = (try? c.decode(BookmarkSort.self, forKey: .sort)) ?? BookmarkSort(.created)
        grouping = (try? c.decode(BookmarkGrouping.self, forKey: .grouping)) ?? .none
    }

    static func defaults(for item: SidebarItem) -> ListPreferences {
        switch item {
        case .recent:
            ListPreferences(sort: BookmarkSort(.created), grouping: .dateAdded)
        case .frequent:
            ListPreferences(sort: BookmarkSort(.openCount))
        case .all, .starred, .unfiled, .folder:
            ListPreferences()
        }
    }

    /// 这个列表里有意义的分组方式：单个文件夹里不按文件夹分组。
    static func groupings(for item: SidebarItem) -> [BookmarkGrouping] {
        if case .folder = item { return [.none, .site, .dateAdded] }
        if item == .unfiled { return [.none, .site, .dateAdded] }
        return BookmarkGrouping.allCases
    }
}

nonisolated extension SidebarItem {
    /// 存偏好用的键。
    var preferenceKey: String {
        switch self {
        case .all: "all"
        case .starred: "starred"
        case .recent: "recent"
        case .frequent: "frequent"
        case .unfiled: "unfiled"
        case .folder(let id): "folder:\(id)"
        }
    }
}

/// 列表里的一个分区。不分组时只有一个没有标题的分区。
nonisolated struct BookmarkSection: Identifiable, Sendable {
    var id: String
    var title: String?
    var bookmarks: [Bookmark]
}

nonisolated enum BookmarkGrouper {
    /// 按分组方式切成分区。分区内的顺序沿用传入的顺序（已排好序）。
    static func sections(
        _ bookmarks: [Bookmark],
        grouping: BookmarkGrouping,
        sort: BookmarkSort,
        folderOrder: [String],
        folderTitle: (String) -> String,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [BookmarkSection] {
        switch grouping {
        case .none:
            return [BookmarkSection(id: "all", title: nil, bookmarks: bookmarks)]

        case .folder:
            let validFolders = Set(folderOrder)
            var buckets: [String: [Bookmark]] = [:]
            for bookmark in bookmarks {
                let key = bookmark.folderID.flatMap { validFolders.contains($0) ? $0 : nil } ?? ""
                buckets[key, default: []].append(bookmark)
            }
            var result = folderOrder.compactMap { id in
                buckets[id].map { BookmarkSection(id: "folder:\(id)", title: folderTitle(id), bookmarks: $0) }
            }
            if let unfiled = buckets[""] {
                result.append(BookmarkSection(id: "folder:", title: "未归类", bookmarks: unfiled))
            }
            return result

        case .site:
            var buckets: [String: [Bookmark]] = [:]
            var order: [String] = []
            for bookmark in bookmarks {
                let host = bookmark.displayHost
                if buckets[host] == nil { order.append(host) }
                buckets[host, default: []].append(bookmark)
            }
            return order
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                .map { BookmarkSection(id: "site:\($0)", title: $0.isEmpty ? "其他" : $0, bookmarks: buckets[$0] ?? []) }

        case .dateAdded:
            var buckets: [DateBucket: [Bookmark]] = [:]
            for bookmark in bookmarks {
                buckets[DateBucket(bookmark.createdAt, now: now, calendar: calendar), default: []].append(bookmark)
            }
            var keys = DateBucket.allCases.filter { buckets[$0] != nil }
            if sort.key == .created, sort.ascending { keys.reverse() }
            return keys.map { BookmarkSection(id: "date:\($0.rawValue)", title: $0.title, bookmarks: buckets[$0] ?? []) }
        }
    }

    enum DateBucket: Int, CaseIterable {
        case today, yesterday, thisWeek, thisMonth, earlier

        init(_ date: Date, now: Date, calendar: Calendar) {
            if calendar.isDate(date, inSameDayAs: now) {
                self = .today
            } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
                self = .yesterday
            } else if calendar.isDate(date, equalTo: now, toGranularity: .weekOfYear) {
                self = .thisWeek
            } else if calendar.isDate(date, equalTo: now, toGranularity: .month) {
                self = .thisMonth
            } else {
                self = .earlier
            }
        }

        var title: String {
            switch self {
            case .today: "今天"
            case .yesterday: "昨天"
            case .thisWeek: "本周"
            case .thisMonth: "本月"
            case .earlier: "更早"
            }
        }
    }
}

/// 「常用」：按打开次数和最近打开时间综合打分。30 天前打开的分量减半，越久越轻。
nonisolated enum FrequentRanking {
    static let limit = 50

    static func score(_ bookmark: Bookmark, now: Date = Date()) -> Double {
        guard bookmark.openCount > 0 else { return 0 }
        let days = bookmark.lastOpenedAt.map { max(0, now.timeIntervalSince($0) / 86_400) } ?? 365
        return Double(bookmark.openCount) / (1 + days / 30)
    }

    static func top(_ bookmarks: [Bookmark], now: Date = Date()) -> [Bookmark] {
        let scored = bookmarks.compactMap { bookmark -> (Bookmark, Double)? in
            let value = score(bookmark, now: now)
            return value > 0 ? (bookmark, value) : nil
        }
        return scored
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.id < $1.0.id }
            .prefix(limit)
            .map(\.0)
    }
}
