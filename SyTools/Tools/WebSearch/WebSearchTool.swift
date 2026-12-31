import AppKit
import SwiftUI

/// 网页搜索引擎（启动器兜底项用）。
nonisolated enum WebSearchEngine: String, Codable, CaseIterable, Identifiable, Sendable {
    case google, bing, baidu, duckDuckGo

    static let `default` = WebSearchEngine.google

    var id: String { rawValue }

    var name: String {
        switch self {
        case .google: "Google"
        case .bing: "必应"
        case .baidu: "百度"
        case .duckDuckGo: "DuckDuckGo"
        }
    }

    var homepage: String {
        switch self {
        case .google: "https://www.google.com"
        case .bing: "https://www.bing.com"
        case .baidu: "https://www.baidu.com"
        case .duckDuckGo: "https://duckduckgo.com"
        }
    }

    func searchURL(for query: String) -> URL? {
        var components = URLComponents(string: homepage)
        switch self {
        case .google, .bing:
            components?.path = "/search"
            components?.queryItems = [URLQueryItem(name: "q", value: query)]
        case .baidu:
            components?.path = "/s"
            components?.queryItems = [URLQueryItem(name: "wd", value: query)]
        case .duckDuckGo:
            components?.path = "/"
            components?.queryItems = [URLQueryItem(name: "q", value: query)]
        }
        return components?.url
    }

    static var current: WebSearchEngine {
        UserDefaults.standard.string(forKey: SettingsKey.webSearchEngine).flatMap(WebSearchEngine.init(rawValue:)) ?? .default
    }
}

/// 兜底项「用 Google 搜索」：根搜索里有输入时排在最后。
struct WebSearchLauncherTool: LauncherTool {
    let id = "web-search"
    let name = "网页搜索"
    var icon: LauncherItem.Icon { .symbol("magnifyingglass", .gray) }

    func fallbackItems(for query: String, context: LauncherContext) -> [LauncherItem] {
        let engine = WebSearchEngine.current
        guard !query.isEmpty, let url = engine.searchURL(for: query) else { return [] }
        return [
            LauncherItem(
                id: "fallback:web-search",
                title: "用 \(engine.name) 搜索",
                subtitle: query,
                icon: .favicon(url: engine.homepage, title: engine.name),
                perform: { Self.open(url) },
                copyText: url.absoluteString,
                primaryHint: "搜索",
                copyHint: "复制搜索链接"
            ),
        ]
    }

    /// 用设置里指定的浏览器打开（和打开书签一致）。
    static func open(_ url: URL) {
        #if DEBUG
        if ProcessInfo.processInfo.environment["SYTOOLS_DRY_OPEN"] == "1" {
            NSLog("SyTools DRY OPEN: \(url.absoluteString)")
            return
        }
        #endif
        if let browser = BookmarkActions.preferredBrowserURL() {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.open([url], withApplicationAt: browser, configuration: configuration)
        } else {
            NSWorkspace.shared.open(url)
        }
    }
}
