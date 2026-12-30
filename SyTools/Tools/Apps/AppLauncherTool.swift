import AppKit
import SwiftUI

/// 启动器里的「应用」：输入应用名（中文、英文、拼音、首字母都行）打开本机的应用，和 Spotlight 一样。
/// 根搜索里名字匹配得好的应用排在书签前面；进入工具（yy、应用）可以浏览全部应用。
struct AppLauncherTool: LauncherTool {
    static let toolID = "apps"
    /// 根搜索里最多显示几个应用。
    static let rootLimit = 8

    let catalog: AppCatalog

    var id: String { Self.toolID }
    var name: String { "应用" }
    var icon: LauncherItem.Icon { .symbol("square.grid.2x2.fill", .blue) }
    // 不用「app」：输入「app store」时会被当成「进入应用工具，搜 store」。
    var keywords: [String] { ["yy", "yingyong", "applications"] }
    var placeholder: String { "搜索应用" }
    var summary: String { "打开本机的应用" }
    var isEnterable: Bool { true }

    func rootSections(for query: String, context: LauncherContext) -> [LauncherSection] {
        catalog.refreshIfStale()
        guard !query.isEmpty else { return [] }
        let running = Self.runningApps()
        let items = catalog.search(query).prefix(Self.rootLimit).map { item(for: $0.app, score: $0.score, running: running) }
        return [LauncherSection(id: "apps", title: "应用", items: Array(items))]
    }

    func toolSections(for query: String, context: LauncherContext) -> [LauncherSection] {
        catalog.refreshIfStale()
        let running = Self.runningApps()
        if query.isEmpty {
            let all = catalog.allByName
            return [LauncherSection(id: "apps-all", title: "全部应用（\(all.count)）", items: all.map { item(for: $0, score: 0, running: running) })]
        }
        let items = catalog.search(query).map { item(for: $0.app, score: $0.score, running: running) }
        return [LauncherSection(id: "apps", title: "应用", items: items)]
    }

    // MARK: -

    private func item(for app: AppEntry, score: Double, running: [String: NSRunningApplication]) -> LauncherItem {
        let process = running[app.id]
        return LauncherItem(
            id: "app:" + app.id,
            title: app.title,
            subtitle: app.alternateName,
            icon: .file(path: app.url.path),
            badge: process != nil ? "运行中" : nil,
            score: score,
            perform: { [catalog] in
                catalog.recordLaunch(app)
                Self.open(app)
            },
            copyText: app.url.path,
            reveal: { NSWorkspace.shared.activateFileViewerSelecting([app.url]) },
            primaryHint: process != nil ? "切换到" : "打开",
            copyHint: "复制路径",
            revealHint: "在访达中显示",
            extraActions: {
                guard let process = running[app.id], !process.isTerminated else { return [] }
                return [LauncherAction(id: "quit", title: "退出\(app.title)", symbol: "xmark.circle", run: .perform { process.terminate() })]
            }
        )
    }

    /// 打开应用；已经开着的切到前台（没有窗口时会像点 Dock 图标一样打开一个窗口）。
    static func open(_ app: AppEntry) {
        if ProcessInfo.processInfo.environment["SYTOOLS_DRY_OPEN"] == "1" {
            NSLog("SyTools dry-open app: \(app.url.path)")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: app.url, configuration: configuration) { _, error in
            if let error { NSLog("SyTools open app failed: \(app.url.path) \(error.localizedDescription)") }
        }
    }

    /// 正在运行的应用，按（解析过符号链接的）路径。
    static func runningApps() -> [String: NSRunningApplication] {
        var result: [String: NSRunningApplication] = [:]
        for process in NSWorkspace.shared.runningApplications where process.activationPolicy == .regular || process.activationPolicy == .accessory {
            if let url = process.bundleURL { result[url.resolvingSymlinksInPath().path] = process }
        }
        return result
    }
}
