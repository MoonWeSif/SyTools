#if DEBUG
import AppKit

/// --app-search <输入,输入,…>：扫一遍本机应用，再把每个输入交给启动器的根搜索，打出排在前面的分组和结果（不打开任何东西）。
@MainActor
enum DebugAppSearch {
    static func run(_ services: AppServices, queries: [String]) async {
        let started = Date()
        await services.apps.reload()
        let apps = services.apps.apps
        let chinese = apps.filter { FuzzyMatcher.containsCJK($0.title) }.count
        let used = apps.filter { $0.systemUseCount > 0 }.count
        NSLog("SyTools app-search: 扫描 \(apps.count) 个应用，用时 \(String(format: "%.2f", Date().timeIntervalSince(started))) 秒；中文显示名 \(chinese) 个；有系统使用记录 \(used) 个")
        let model = services.launcher.model
        for query in queries {
            model.query = query
            var lines: [String] = []
            for section in model.sections.prefix(3) {
                let items = section.items.prefix(3).map { item in
                    "\(item.title)\(item.subtitle.map { "（\($0.prefix(24))）" } ?? "") \(Int(item.score))\(item.badge.map { " [\($0)]" } ?? "")"
                }
                lines.append("\(section.title ?? "—")：\(items.joined(separator: " / "))")
            }
            NSLog("SyTools app-search: 「\(query)」→ \(lines.joined(separator: "  ‖  "))")
        }
        model.query = ""
        NSLog("SyTools app-search: 结束")
    }
}
#endif
