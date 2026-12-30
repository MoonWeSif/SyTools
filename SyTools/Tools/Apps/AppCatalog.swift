import AppKit
import CoreServices

/// 本机的一个应用。
nonisolated struct AppEntry: Sendable, Identifiable, Equatable {
    /// 解析过符号链接的路径（同一个应用从两处链接过来只算一个）。
    let id: String
    let url: URL
    let bundleID: String?
    /// 显示的名字，和访达里一样（中文系统显示「微信」「系统设置」）。
    let title: String
    /// 另一个常用名字（通常是英文名），和标题不同时显示在副标题。
    let alternateName: String?
    /// 能搜到它的所有名字：显示名、中文名、英文名、文件名。
    let names: [String]
    /// 系统记录的使用次数和最近使用时间（Spotlight 元数据；没有记录为 0 / nil）。
    let systemUseCount: Int
    let lastUsed: Date?

    static func == (lhs: AppEntry, rhs: AppEntry) -> Bool { lhs.id == rhs.id && lhs.names == rhs.names }
}

/// 扫描本机的应用：几个固定的应用文件夹（「应用程序」再往下看一层子文件夹），不依赖 Spotlight 索引。
/// 本机约 170 个，扫一遍加读名字约 0.1 秒，在后台做。
nonisolated enum AppScanner {
    /// （文件夹，是否再看一层子文件夹）
    static func roots(home: String = NSHomeDirectory()) -> [(path: String, nested: Bool)] {
        [
            ("/Applications", true),                          // 含「实用工具」、厂商文件夹、Setapp
            ("/System/Applications", true),                   // 系统应用和系统的「实用工具」
            (home + "/Applications", true),                   // 个人的应用程序文件夹（Chrome 应用、Steam 游戏）
            ("/System/Library/CoreServices/Applications", false), // 钥匙串访问、归档实用工具、无线诊断等
        ]
    }

    static let extraApps = ["/System/Library/CoreServices/Finder.app"]

    static func scan(home: String = NSHomeDirectory()) -> [AppEntry] {
        let fileManager = FileManager.default
        var urls: [URL] = extraApps.map { URL(fileURLWithPath: $0) }
        // 不能用 .skipsHiddenFiles：「应用程序」里的 Safari 是指向系统位置的链接，带着隐藏标记，会被一起跳过。
        func list(_ url: URL) -> [URL] {
            ((try? fileManager.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
                .filter { !$0.lastPathComponent.hasPrefix(".") }
        }
        for root in roots(home: home) {
            for url in list(URL(fileURLWithPath: root.path)) {
                if url.pathExtension == "app" {
                    urls.append(url)
                } else if root.nested, (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    urls += list(url).filter { $0.pathExtension == "app" }
                }
            }
        }
        var seen = Set<String>()
        var entries: [AppEntry] = []
        for url in urls {
            let resolved = url.resolvingSymlinksInPath()
            guard seen.insert(resolved.path).inserted, let entry = entry(for: url, resolved: resolved) else { continue }
            entries.append(entry)
        }
        return entries
    }

    static func entry(for url: URL, resolved: URL) -> AppEntry? {
        let info = NSDictionary(contentsOf: resolved.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
        // 只在后台运行、没有界面的程序不列出来。
        if info["LSBackgroundOnly"] as? Bool == true { return nil }
        let fileName = url.deletingPathExtension().lastPathComponent
        let displayName = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "", options: [.anchored, .backwards])
        let chinese = chineseName(resources: resolved.appendingPathComponent("Contents/Resources"))
        let bundleName = info["CFBundleDisplayName"] as? String ?? info["CFBundleName"] as? String
        let title = [displayName, chinese, fileName].compactMap { $0 }.first { !$0.isEmpty } ?? fileName

        var names: [String] = []
        for name in [title, chinese, fileName, bundleName, displayName].compactMap({ $0?.trimmingCharacters(in: .whitespaces) }) where !name.isEmpty {
            if !names.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) { names.append(name) }
        }
        // 副标题：标题是中文时显示英文名（「微信」下面写 WeChat），反过来也一样。
        let titleIsCJK = FuzzyMatcher.containsCJK(title)
        let alternate = names.dropFirst().first { FuzzyMatcher.containsCJK($0) != titleIsCJK }
        let usage = usage(of: resolved)
        return AppEntry(
            id: resolved.path,
            url: url,
            bundleID: info["CFBundleIdentifier"] as? String,
            title: title,
            alternateName: alternate,
            names: names,
            systemUseCount: usage.count,
            lastUsed: usage.lastUsed
        )
    }

    private static let chineseLocales = ["zh-Hans", "zh_CN", "zh-CN", "zh_Hans", "zh"]

    /// 应用的简体中文名：系统应用写在 InfoPlist.loctable 里，第三方应用写在 zh-Hans.lproj / zh_CN.lproj 的 InfoPlist.strings 里。
    /// 2026-12-10 和 Spotlight 对过 68 个有中文名的应用，67 个一致（TV：Spotlight 是「视频」，访达里的显示名也会收进来）。
    static func chineseName(resources: URL) -> String? {
        if let data = try? Data(contentsOf: resources.appendingPathComponent("InfoPlist.loctable")),
           let table = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            for locale in chineseLocales {
                if let strings = table[locale] as? [String: String], let name = strings["CFBundleDisplayName"] ?? strings["CFBundleName"] {
                    return name
                }
            }
        }
        for locale in chineseLocales {
            let file = resources.appendingPathComponent("\(locale).lproj/InfoPlist.strings")
            if let strings = NSDictionary(contentsOf: file) as? [String: String],
               let name = strings["CFBundleDisplayName"] ?? strings["CFBundleName"] {
                return name
            }
        }
        return nil
    }

    /// 系统记录的使用情况（打开过多少次、最近一次）。你平时用 Spotlight、Dock 打开应用都会记进去。
    static func usage(of url: URL) -> (count: Int, lastUsed: Date?) {
        guard let item = MDItemCreateWithURL(kCFAllocatorDefault, url as CFURL) else { return (0, nil) }
        // kMDItemUseCount 在 Swift 里没有导出常量，直接用属性名。
        let count = (MDItemCopyAttribute(item, "kMDItemUseCount" as CFString) as? NSNumber)?.intValue ?? 0
        let lastUsed = MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
        return (count, lastUsed)
    }
}

/// 应用的搜索和排序。纯函数，方便测试。
nonisolated enum AppRanking {
    /// 名字匹配得好时加的分：让应用排在书签前面（书签最高约 130 分）。
    /// 「匹配得好」：从开头、从某个词开头、首字母、跨词拼音（72 分以上），或者中文的包含（「设置」→「系统设置」）。
    /// 英文名中间连上几个字母不算（「git」碰上 Di**git**al Color Meter）。
    static let strongMatchBonus = 30.0

    struct Keys: Sendable {
        let names: [TextKeys]
        let lowerNames: [String]
    }

    static func keys(for app: AppEntry) -> Keys {
        Keys(names: app.names.map(TextKeys.init), lowerNames: app.names.map { $0.lowercased() })
    }

    /// 没匹配上返回 nil。
    static func score(query: String, app: AppEntry, keys: Keys, launchCount: Int, now: Date = Date()) -> Double? {
        let tokens = FuzzyMatcher.tokens(of: query)
        guard !tokens.isEmpty else { return nil }
        var total = 0.0
        var allStrong = true
        for token in tokens {
            guard let best = keys.names.compactMap({ FuzzyMatcher.score(token: token, in: $0) }).max() else { return nil }
            total += best
            if !(best >= 72 || (best >= 70 && FuzzyMatcher.containsCJK(token))) { allStrong = false }
        }
        var score = total / Double(tokens.count)
        if allStrong { score += strongMatchBonus }

        // 完整输入了名字（「微信」「wechat」「weixin」）：最前面。首字母打全（「wx」）也加一点。
        let lower = query.lowercased().trimmingCharacters(in: .whitespaces)
        let compact = lower.filter { !$0.isWhitespace }
        if keys.lowerNames.contains(lower) || keys.names.contains(where: { !$0.joined.isEmpty && $0.joined == compact }) {
            score += 40
        } else if compact.count >= 2, keys.names.contains(where: { $0.initials == compact }) {
            score += 15
        }
        return score + usageBoost(app: app, launchCount: launchCount, now: now)
    }

    /// 常用的排前面：系统记录的使用次数（对数，最多 20 分）、最近用过、在启动器里打开的次数。
    static func usageBoost(app: AppEntry, launchCount: Int, now: Date = Date()) -> Double {
        var boost = min(log2(1 + Double(app.systemUseCount)) * 1.8, 20)
        if let lastUsed = app.lastUsed {
            let age = now.timeIntervalSince(lastUsed)
            if age < 86_400 { boost += 6 } else if age < 7 * 86_400 { boost += 3 }
        }
        boost += Double(min(launchCount, 20)) * 0.5
        return boost
    }
}

/// 应用目录：后台扫描，呼出启动器时如果超过一分钟没扫就重扫（装了、删了应用会跟着变）。
final class AppCatalog {
    private(set) var apps: [AppEntry] = []
    private var keys: [String: AppRanking.Keys] = [:]
    private(set) var lastScan: Date?
    private var isScanning = false
    /// 扫描完成、列表有变化时调用（刷新启动器）。
    var onUpdate: () -> Void = {}

    private let storage: LaunchCountStorage
    private let scanner: @Sendable () -> [AppEntry]

    init(storage: LaunchCountStorage = .userDefaults, scanner: @escaping @Sendable () -> [AppEntry] = { AppScanner.scan() }) {
        self.storage = storage
        self.scanner = scanner
    }

    /// 超过 maxAge 秒没扫就在后台重扫一次。
    func refreshIfStale(maxAge: TimeInterval = 60) {
        guard !isScanning else { return }
        if let lastScan, Date().timeIntervalSince(lastScan) < maxAge { return }
        Task { await reload() }
    }

    func reload() async {
        guard !isScanning else { return }
        isScanning = true
        let scanner = self.scanner
        let scanned = await Task.detached(priority: .utility) { () -> [(AppEntry, AppRanking.Keys)] in
            scanner().map { ($0, AppRanking.keys(for: $0)) }
        }.value
        isScanning = false
        lastScan = Date()
        let entries = scanned.map(\.0)
        guard entries != apps else { return }
        apps = entries
        keys = Dictionary(scanned.map { ($0.0.id, $0.1) }, uniquingKeysWith: { first, _ in first })
        onUpdate()
    }

    /// 按匹配程度和常用程度排序的结果。
    func search(_ query: String, now: Date = Date()) -> [(app: AppEntry, score: Double)] {
        let counts = launchCounts
        return apps.compactMap { app -> (app: AppEntry, score: Double)? in
            guard let keys = keys[app.id],
                  let score = AppRanking.score(query: query, app: app, keys: keys, launchCount: counts[app.id] ?? 0, now: now)
            else { return nil }
            return (app, score)
        }
        .sorted { $0.score == $1.score ? $0.app.title.localizedStandardCompare($1.app.title) == .orderedAscending : $0.score > $1.score }
    }

    /// 全部应用，按名称排（进入「应用」工具、没输入时）。
    var allByName: [AppEntry] {
        apps.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    // MARK: - 在启动器里打开的次数

    var launchCounts: [String: Int] { storage.load() }

    func recordLaunch(_ app: AppEntry) {
        var counts = launchCounts
        counts[app.id, default: 0] += 1
        storage.save(counts)
    }
}

/// 在启动器里打开各应用的次数存在哪：平时在偏好设置里，测试时只在内存里（不留下设置文件）。
struct LaunchCountStorage {
    var load: () -> [String: Int]
    var save: ([String: Int]) -> Void

    static let key = "apps.launchCounts"

    static var userDefaults: LaunchCountStorage {
        LaunchCountStorage(
            load: { UserDefaults.standard.dictionary(forKey: key) as? [String: Int] ?? [:] },
            save: { UserDefaults.standard.set($0, forKey: key) }
        )
    }

    static func memory() -> LaunchCountStorage {
        final class Box { var counts: [String: Int] = [:] }
        let box = Box()
        return LaunchCountStorage(load: { box.counts }, save: { box.counts = $0 })
    }
}
