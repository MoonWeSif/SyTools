import AppKit
import SwiftUI
import UserNotifications

/// 启动器里的「格式转换」：
/// - 输入「转换」「zh」「geshi」：打开格式转换窗口；访达在前台时多一行「转换访达所选的文件」。
/// - 剪贴板里是图片时（截图、网页里复制的图），多一行「把剪贴板里的图片转格式…」；输入 tp、粘贴也有，和「转成 PDF」排在一起。
/// - 访达在前台时输入目标格式（「jpg」「mp4」「pdf」「mp3」……）：一步把选中的文件转成这个格式，不开窗口，完成后发通知。
struct ConvertLauncherTool: LauncherTool {
    static let toolID = "convert"
    let controller: ConvertWindowController
    /// 剪贴板里有什么（只看类型，不读内容）。
    var clipboard: () -> ClipboardContent.Kind = ClipboardContent.Kind.current

    var id: String { Self.toolID }
    var name: String { "格式转换" }
    var icon: LauncherItem.Icon { .symbol("arrow.triangle.2.circlepath", .teal) }
    var keywords: [String] { ["zh", "zhuanhuan", "geshi", "gszh", "convert", "转换", "转格式"] }
    var summary: String { "图片、视频、音频、文档转格式" }

    /// 输入的词 → 目标格式。
    static let formatWords: [(words: [String], format: OutputFormat)] = [
        (["jpg", "jpeg"], .jpeg), (["png"], .png), (["heic", "heif"], .heic), (["webp"], .webp), (["avif"], .avif),
        (["mp4"], .mp4H264), (["mov"], .movH264), (["gif"], .animatedGIF), (["webm"], .webm),
        (["mp3"], .mp3), (["m4a", "aac"], .m4aAAC), (["wav"], .wav), (["flac"], .flac),
        (["pdf"], .docPDF), (["docx", "word"], .docx), (["txt"], .txt), (["md", "markdown"], .markdown),
    ]

    /// 剪贴板里是图片时才认的词。
    static let clipboardWords = ["图片转格式", "图片格式转换", "截图转格式", "tp", "tupian", "粘贴", "zhantie"]

    func rootSections(for query: String, context: LauncherContext) -> [LauncherSection] {
        guard !query.isEmpty else { return [] }
        let finderFront = context.frontmostApp?.bundleIdentifier == "com.apple.finder"
        var items: [LauncherItem] = []
        let lower = query.lowercased().trimmingCharacters(in: .whitespaces)
        let target = lower.hasPrefix("转") ? String(lower.dropFirst()).trimmingCharacters(in: .whitespaces) : lower

        if finderFront, let match = Self.formatWords.first(where: { $0.words.contains(target) }) {
            let format = match.format
            let available = controller.model.tools.isAvailable(format)
            items.append(LauncherItem(
                id: "convert:quick:\(format.id)",
                title: "把访达所选的文件转成 \(format.title)",
                subtitle: available ? "原文件不动，新文件放在旁边；选项沿用上次的" : "需要 \(format.requiredTool?.title ?? "")（\(format.requiredTool?.installHint ?? "")）",
                icon: icon,
                score: 150,
                perform: { [controller] in
                    guard available else { controller.show(); return }
                    Task { await ConvertQuickAction.run(format: format, controller: controller) }
                },
                primaryHint: "转换"
            ))
        }

        let tokens = FuzzyMatcher.tokens(of: query)
        /// 正好输入了关键词（「zh」「转换」）：排在应用前面（应用名匹配得好时约 130–170 分）。
        func score(_ words: [String], also others: [String] = []) -> Double? {
            guard !tokens.isEmpty else { return nil }
            let keys = (words + others).map(TextKeys.init)
            var total = 0.0
            for token in tokens {
                guard let best = keys.compactMap({ FuzzyMatcher.score(token: token, in: $0) }).max() else { return nil }
                total += best
            }
            return words.contains { $0.lowercased() == lower } ? 180 : total / Double(tokens.count)
        }
        let openScore = score([name] + keywords, also: ["格式转换器", "转换格式"])
        var clipboardItem: LauncherItem?
        if let score = score([name] + keywords + Self.clipboardWords), clipboard() == .image {
            // 比「把剪贴板里的图片转成 PDF」高一点：进了格式转换还能选 PDF，选错了好改。
            clipboardItem = LauncherItem(
                id: "convert:clipboard", title: "把剪贴板里的图片转格式…", subtitle: "在格式转换里打开，选 JPEG、PNG、WebP……", icon: icon, score: score + 1.5,
                perform: { [controller] in controller.showWithClipboardImages() }, primaryHint: "打开"
            )
        }
        // 访达在前台时多半是要转选中的文件，剪贴板那行排在它后面。
        if let clipboardItem, !finderFront || openScore == nil { items.append(clipboardItem) }
        if let score = openScore {
            if finderFront {
                items.append(LauncherItem(
                    id: "convert:finder", title: "转换访达所选的文件…", subtitle: "在格式转换里打开，可以选格式和选项",
                    icon: icon, score: score + 1,
                    perform: { [controller] in
                        Task {
                            if case let .files(urls) = await FinderSelection.read(), !urls.isEmpty { controller.show(urls) } else { controller.show() }
                        }
                    },
                    primaryHint: "打开"
                ))
                if let clipboardItem { items.append(clipboardItem) }
            }
            items.append(LauncherItem(
                id: "convert:open", title: "打开格式转换", subtitle: summary, icon: icon, score: score,
                perform: { [controller] in controller.show() }, primaryHint: "打开"
            ))
        }
        return items.isEmpty ? [] : [LauncherSection(id: "convert", title: "格式转换", items: items)]
    }
}

/// 不开窗口的快捷转换：读访达所选的文件，挑出能转成这个格式的，开始转换；完成后发通知。
enum ConvertQuickAction {
    static func run(format: OutputFormat, controller: ConvertWindowController) async {
        guard case let .files(urls) = await FinderSelection.read(), !urls.isEmpty else {
            ConvertNotifier.shared.post(title: "格式转换", body: "访达里没有选中文件。选中文件后再试，或者直接把文件拖进格式转换窗口。", reveal: [])
            return
        }
        ConvertNotifier.shared.requestAuthorizationIfNeeded()
        let count = controller.model.quickConvert(urls, to: format)
        if count == 0 {
            ConvertNotifier.shared.post(title: "格式转换", body: "选中的文件里没有能转成 \(format.title) 的。", reveal: [])
        }
    }
}

/// 转换完成的系统通知。点通知在访达中显示新文件。
final class ConvertNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = ConvertNotifier()

    private var asked = false

    func install() {
        UNUserNotificationCenter.current().delegate = self
    }

    func requestAuthorizationIfNeeded() {
        guard !asked else { return }
        asked = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func notify(outputs: [URL], failed: Int, format: OutputFormat?) {
        guard !outputs.isEmpty || failed > 0 else { return }
        var body = outputs.count == 1 ? "已转好：\(outputs[0].lastPathComponent)" : "已转好 \(outputs.count) 个文件"
        if let format, outputs.count > 1 { body += "（\(format.title)）" }
        if failed > 0 { body += "，\(failed) 个失败（打开格式转换看原因）" }
        post(title: "格式转换完成", body: body, reveal: outputs)
    }

    func post(title: String, body: String, reveal: [URL]) {
        requestAuthorizationIfNeeded()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.userInfo = ["reveal": reveal.map(\.path)]
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            // 没有通知权限：直接在访达里显示结果，好歹看得到。
            if error != nil, !reveal.isEmpty {
                DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting(reveal) }
            }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let paths = response.notification.request.content.userInfo["reveal"] as? [String] ?? []
        guard !paths.isEmpty else {
            await MainActor.run { AppServices.shared.convert.show() }
            return
        }
        await MainActor.run { NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) }) }
    }
}
