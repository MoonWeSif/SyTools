import AppKit
import Foundation
import Testing
@testable import SyTools

@Suite("排序、分组和列表规则")
struct PresentationTests {
    private func bookmark(_ id: String, title: String = "", url: String = "https://a.com", folder: String? = nil,
                          created: TimeInterval = 0, opened: TimeInterval? = nil, count: Int = 0) -> Bookmark {
        Bookmark(id: id, title: title, url: url, folderID: folder, createdAt: Date(timeIntervalSince1970: created),
                 lastOpenedAt: opened.map { Date(timeIntervalSince1970: $0) }, openCount: count)
    }

    @Test func sortKeysAndStableTies() {
        let items = [
            bookmark("b", title: "beta", url: "https://z.com", created: 100, count: 3),
            bookmark("a", title: "Alpha", url: "https://y.com", created: 200, count: 3),
            bookmark("c", title: "gamma", url: "https://x.com", created: 300, count: 1),
        ]
        #expect(BookmarkSort(.created).sorted(items).map(\.id) == ["c", "a", "b"])
        #expect(BookmarkSort(.created, ascending: true).sorted(items).map(\.id) == ["b", "a", "c"])
        #expect(BookmarkSort(.title).sorted(items).map(\.id) == ["a", "b", "c"])
        #expect(BookmarkSort(.host).sorted(items).map(\.id) == ["c", "a", "b"])
        // 次数相同：添加时间新的在前。
        #expect(BookmarkSort(.openCount).sorted(items).map(\.id) == ["a", "b", "c"])
    }

    @Test func tableHeaderComparatorsRoundTrip() {
        for key in BookmarkSortKey.allCases {
            for ascending in [true, false] {
                let comparator = BookmarkSortColumns.comparator(for: BookmarkSort(key, ascending: ascending))
                #expect(BookmarkSortColumns.key(for: comparator) == key)
                #expect((comparator.order == .forward) == ascending)
            }
        }
    }

    @Test func groupByFolderFollowsTreeOrderWithUnfiledLast() {
        let items = [
            bookmark("1", folder: "f2"), bookmark("2"), bookmark("3", folder: "f1"),
            bookmark("4", folder: "gone"), bookmark("5", folder: "f2"),
        ]
        let sections = BookmarkGrouper.sections(items, grouping: .folder, sort: BookmarkSort(.created),
                                                folderOrder: ["f1", "f2"], folderTitle: { "名称\($0)" })
        #expect(sections.map(\.title) == ["名称f1", "名称f2", "未归类"])
        #expect(sections.map { $0.bookmarks.map(\.id) } == [["3"], ["1", "5"], ["2", "4"]])
    }

    @Test func groupBySiteIsAlphabetical() {
        let items = [bookmark("1", url: "https://www.b.com/x"), bookmark("2", url: "https://a.com"), bookmark("3", url: "https://b.com/y")]
        let sections = BookmarkGrouper.sections(items, grouping: .site, sort: BookmarkSort(.created), folderOrder: [], folderTitle: { $0 })
        #expect(sections.map(\.title) == ["a.com", "b.com"])
        #expect(sections[1].bookmarks.map(\.id) == ["1", "3"])
    }

    @Test func groupByDateAdded() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        calendar.firstWeekday = 2
        // 2026-12-10 是星期四。
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 15)))
        func daysAgo(_ days: Double) -> TimeInterval { now.timeIntervalSince1970 - days * 86_400 }
        let items = [
            bookmark("today", created: daysAgo(0.1)),
            bookmark("yesterday", created: daysAgo(1)),
            bookmark("monday", created: daysAgo(3)),
            bookmark("december", created: daysAgo(8)),
            bookmark("november", created: daysAgo(15)),
        ]
        let sections = BookmarkGrouper.sections(items, grouping: .dateAdded, sort: BookmarkSort(.created),
                                                folderOrder: [], folderTitle: { $0 }, now: now, calendar: calendar)
        #expect(sections.map(\.title) == ["今天", "昨天", "本周", "本月", "更早"])
        #expect(sections.map { $0.bookmarks.map(\.id) } == [["today"], ["yesterday"], ["monday"], ["december"], ["november"]])
        // 按添加时间升序时，分区也从旧到新。
        let ascending = BookmarkGrouper.sections(items.reversed(), grouping: .dateAdded, sort: BookmarkSort(.created, ascending: true),
                                                 folderOrder: [], folderTitle: { $0 }, now: now, calendar: calendar)
        #expect(ascending.first?.title == "更早")
    }

    @Test func frequentRankingPrefersRecentAndCapsAtLimit() {
        let now = Date(timeIntervalSince1970: 10_000_000)
        let old = bookmark("old", opened: now.timeIntervalSince1970 - 300 * 86_400, count: 20)
        let fresh = bookmark("fresh", opened: now.timeIntervalSince1970 - 86_400, count: 5)
        let never = bookmark("never", count: 0)
        #expect(FrequentRanking.top([old, fresh, never], now: now).map(\.id) == ["fresh", "old"])
        let many = (0..<80).map { bookmark("b\($0)", opened: now.timeIntervalSince1970, count: $0 + 1) }
        let top = FrequentRanking.top(many, now: now)
        #expect(top.count == FrequentRanking.limit)
        #expect(top.first?.id == "b79")
    }

    @Test func libraryListsUseNewRules() {
        let library = TestLibrary()
        let store = library.makeStore()
        let now = Date()
        var imported = [
            bookmark("new", url: "https://new.com", created: now.timeIntervalSince1970 - 2 * 86_400),
            bookmark("edge", url: "https://edge.com", created: now.timeIntervalSince1970 - 31 * 86_400),
        ]
        imported[0].starred = true
        store.merge(ImportedLibrary(folders: [], bookmarks: imported))
        #expect(store.bookmarks(for: .recent, now: now).map(\.id) == ["new"])
        #expect(store.bookmarks(for: .starred).map(\.id) == ["new"])
    }

    @Test func preferencesDecodeToleratesUnknownValues() throws {
        let json = #"{"viewMode": "grid", "sort": {"key": "created", "ascending": false}, "grouping": "tags"}"#
        let decoded = try JSONDecoder().decode(ListPreferences.self, from: Data(json.utf8))
        #expect(decoded.viewMode == .list)
        #expect(decoded.sort == BookmarkSort(.created))
        #expect(decoded.grouping == BookmarkGrouping.none)
        #expect(!ListPreferences.groupings(for: .folder("x")).contains(.folder))
        #expect(ListPreferences.defaults(for: .recent).grouping == .dateAdded)
    }

    @Test func curatedFolderSymbolsExist() {
        for symbol in FolderSymbols.all {
            #expect(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, "缺少符号 \(symbol)")
        }
        #expect(Set(FolderSymbols.all).count == FolderSymbols.all.count)
        #expect(FolderSymbols.resolved("not.a.real.symbol.xyz") == FolderSymbols.defaultSymbol)
        #expect(FolderSymbols.resolved(nil) == FolderSymbols.defaultSymbol)
    }

    @Test func markdownLinksAreEscaped() {
        let item = Bookmark(title: "A [draft] title", url: "https://en.wikipedia.org/wiki/Swift_(language)")
        #expect(BookmarkActions.markdown(item) == #"[A \[draft\] title](https://en.wikipedia.org/wiki/Swift_%28language%29)"#)
    }

    @Test func manifestIconsAreParsed() throws {
        let manifest = """
        {"icons": [
          {"src": "/icons/192.png", "sizes": "192x192", "type": "image/png"},
          {"src": "icon.svg", "sizes": "any", "type": "image/svg+xml"},
          {"src": "/mono.png", "sizes": "512x512", "purpose": "monochrome"},
          {"src": "/maskable.png", "sizes": "48x48 512x512", "purpose": "any maskable"}
        ]}
        """
        let base = try #require(URL(string: "https://example.com/app/manifest.json"))
        let icons = FaviconFetcher.manifestIcons(in: Data(manifest.utf8), baseURL: base)
        #expect(icons.map(\.url.absoluteString) == ["https://example.com/icons/192.png", "https://example.com/maskable.png"])
        #expect(icons.map(\.size) == [192, 512])
        let html = #"<head><link rel="manifest" href="/site.webmanifest"></head>"#
        #expect(FaviconFetcher.manifestURL(in: html, baseURL: base)?.absoluteString == "https://example.com/site.webmanifest")
    }

    @Test func opaqueLargeIconsFillTheTile() throws {
        func png(size: Int, opaque: Bool) throws -> Data {
            let context = try #require(CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
            if opaque {
                context.fill(CGRect(x: 0, y: 0, width: size, height: size))
            } else {
                context.fillEllipse(in: CGRect(x: 0, y: 0, width: size, height: size))
            }
            let image = try #require(context.makeImage())
            return try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        }
        #expect(try #require(Favicon(data: png(size: 128, opaque: true))).fillsTile)
        #expect(try !#require(Favicon(data: png(size: 128, opaque: false))).fillsTile)
        #expect(try !#require(Favicon(data: png(size: 32, opaque: true))).fillsTile)
    }
}
