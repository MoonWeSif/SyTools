import AppKit
import Foundation
import Testing
@testable import SyTools

private func app(_ names: [String], uses: Int = 0, lastUsed: Date? = nil, id: String? = nil) -> AppEntry {
    AppEntry(
        id: id ?? "/Applications/\(names.last!).app",
        url: URL(fileURLWithPath: "/Applications/\(names.last!).app"),
        bundleID: nil,
        title: names[0],
        alternateName: names.count > 1 ? names[1] : nil,
        names: names,
        systemUseCount: uses,
        lastUsed: lastUsed
    )
}

private func score(_ query: String, _ entry: AppEntry, launches: Int = 0) -> Double? {
    AppRanking.score(query: query, app: entry, keys: AppRanking.keys(for: entry), launchCount: launches)
}

/// 临时目录里造一个 .app（只有 Info.plist 和可选的本地化名字）。
private func makeBundle(in directory: URL, name: String, info: [String: Any], loctable: [String: [String: String]]? = nil, lproj: (String, String)? = nil) throws -> URL {
    let app = directory.appendingPathComponent("\(name).app")
    let contents = app.appendingPathComponent("Contents")
    let resources = contents.appendingPathComponent("Resources")
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
    if let loctable {
        try PropertyListSerialization.data(fromPropertyList: loctable, format: .binary, options: 0).write(to: resources.appendingPathComponent("InfoPlist.loctable"))
    }
    if let (locale, displayName) = lproj {
        let folder = resources.appendingPathComponent("\(locale).lproj")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "\"CFBundleDisplayName\" = \"\(displayName)\";\n".write(to: folder.appendingPathComponent("InfoPlist.strings"), atomically: true, encoding: .utf8)
    }
    return app
}

@Suite("应用：扫描和名字")
struct AppScannerTests {
    @Test func readsChineseNamesFromLoctableAndLproj() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sytools-apps-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        // 系统应用的写法：InfoPlist.loctable。
        let notes = try makeBundle(in: directory, name: "Notes", info: ["CFBundleName": "Notes", "CFBundleIdentifier": "com.apple.Notes"],
                                   loctable: ["en": ["CFBundleName": "Notes"], "zh_CN": ["CFBundleDisplayName": "备忘录"]])
        // 第三方应用的写法：zh-Hans.lproj/InfoPlist.strings。
        let wechat = try makeBundle(in: directory, name: "WeChat", info: ["CFBundleName": "WeChat", "CFBundleIdentifier": "com.tencent.xinWeChat"],
                                    lproj: ("zh-Hans", "微信"))
        #expect(AppScanner.chineseName(resources: notes.appendingPathComponent("Contents/Resources")) == "备忘录")
        #expect(AppScanner.chineseName(resources: wechat.appendingPathComponent("Contents/Resources")) == "微信")

        let entry = try #require(AppScanner.entry(for: wechat, resolved: wechat))
        #expect(entry.names.contains("微信"))
        #expect(entry.names.contains("WeChat"))
        #expect(entry.bundleID == "com.tencent.xinWeChat")
        // 标题是中文时，副标题是英文名，反过来也一样。
        #expect(FuzzyMatcher.containsCJK(entry.title) != FuzzyMatcher.containsCJK(entry.alternateName ?? entry.title))
    }

    @Test func skipsBackgroundOnlyPrograms() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sytools-apps-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let helper = try makeBundle(in: directory, name: "Helper", info: ["CFBundleName": "Helper", "LSBackgroundOnly": true])
        #expect(AppScanner.entry(for: helper, resolved: helper) == nil)
    }

    /// 本机实测：访达、系统设置、Safari（「应用程序」里是带隐藏标记的链接）都要扫到。
    @Test func findsSystemAppsOnThisMac() {
        let apps = AppScanner.scan()
        let ids = Set(apps.compactMap(\.bundleID))
        #expect(ids.contains("com.apple.finder"))
        #expect(ids.contains("com.apple.systempreferences"))
        #expect(ids.contains("com.apple.Safari"))
        // 同一个应用经链接出现两次只算一个。
        #expect(Set(apps.map(\.id)).count == apps.count)
    }
}

@Suite("应用：搜索和排序")
struct AppRankingTests {
    let wechat = app(["微信", "WeChat"], uses: 3314)
    let settings = app(["系统设置", "System Settings"], uses: 143)
    let colorMeter = app(["数码测色计", "Digital Color Meter"])
    let wireless = app(["无线诊断", "Wireless Diagnostics"])

    @Test func matchesChineseEnglishPinyinAndInitials() throws {
        for query in ["微信", "wechat", "weixin", "wx", "we"] {
            #expect(score(query, wechat) != nil, "「\(query)」应该搜到微信")
        }
        for query in ["系统设置", "settings", "system", "xtsz", "ss", "设置"] {
            #expect(score(query, settings) != nil, "「\(query)」应该搜到系统设置")
        }
        #expect(score("qq", wechat) == nil)
    }

    @Test func goodNameMatchesOutrankBookmarks() throws {
        // 书签最高约 130 分（100 匹配 + 打开次数 24 + 最近打开 6）。应用名从开头匹配、没用过也要排在它前面。
        #expect(try #require(score("wire", wireless)) >= 130)
        #expect(try #require(score("设置", settings)) > 100)
        // 英文名中间连上几个字母不算匹配得好：「git」碰上 Digital，不加分。
        #expect(try #require(score("git", colorMeter)) < 100)
    }

    @Test func typingTheFullNameWins() throws {
        let wechatScore = try #require(score("wx", wechat))
        let wirelessScore = try #require(score("wx", wireless))
        #expect(wechatScore > wirelessScore)
        #expect(try #require(score("微信", wechat)) > (try #require(score("微", wechat))))
        #expect(try #require(score("weixin", wechat)) > (try #require(score("weix", wechat))))
    }

    @Test func frequentlyUsedAppsComeFirst() throws {
        let calculator = app(["计算器", "Calculator"], uses: 2)
        let calendar = app(["日历", "Calendar"], uses: 400, lastUsed: Date().addingTimeInterval(-3_600))
        #expect(try #require(score("cal", calendar)) > (try #require(score("cal", calculator))))
        // 在启动器里多开几次也会往前排。
        #expect(try #require(score("cal", calculator, launches: 20)) > (try #require(score("cal", calculator))))
        #expect(AppRanking.usageBoost(app: app(["X"], uses: 1_000_000), launchCount: 0) <= 20)
    }
}

@Suite("应用：目录和启动器", .serialized)
struct AppCatalogTests {
    /// 打开次数只存在内存里：不碰真实的设置，也不留下设置文件。
    private func catalog(_ apps: [AppEntry]) -> AppCatalog {
        AppCatalog(storage: .memory(), scanner: { apps })
    }

    @Test func searchesAfterReloadAndRemembersLaunches() async {
        let calculator = app(["计算器", "Calculator"])
        let calendar = app(["日历", "Calendar"])
        let catalog = catalog([calculator, calendar])
        var updates = 0
        catalog.onUpdate = { updates += 1 }

        await catalog.reload()
        #expect(updates == 1)
        #expect(catalog.search("cal").map(\.app.title) == ["计算器", "日历"])

        // 在启动器里打开日历几次，「cal」时日历排前面。
        for _ in 0..<6 { catalog.recordLaunch(calendar) }
        #expect(catalog.search("cal").first?.app.title == "日历")
        #expect(catalog.allByName.count == 2)

        // 再扫一遍没有变化：不通知刷新。
        await catalog.reload()
        #expect(updates == 1)
    }

    @Test func launcherShowsAppsAndOffersFinderAndCopyPath() async throws {
        let notes = app(["备忘录", "Notes"], uses: 50)
        let catalog = catalog([notes])
        await catalog.reload()
        let tool = AppLauncherTool(catalog: catalog)
        #expect(tool.rootSections(for: "", context: LauncherContext()).isEmpty)

        let item = try #require(tool.rootSections(for: "bwl", context: LauncherContext()).first?.items.first)
        #expect(item.title == "备忘录")
        #expect(item.subtitle == "Notes")
        #expect(item.copyText == "/Applications/Notes.app")
        #expect(item.reveal != nil)
        #expect(item.actions.map(\.title).starts(with: ["打开", "在访达中显示", "复制路径"]))

        // 进入「应用」工具、没输入：列出全部应用。
        #expect(tool.toolSections(for: "", context: LauncherContext()).first?.items.count == 1)
        // 不用「app」当关键词：「app store」不能被当成「进入应用工具」。
        #expect(!tool.keywords.contains("app"))
    }
}
