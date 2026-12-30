import AppKit
import SwiftUI

/// 启动器里的「照片信息」：输入 exif、zp、照片信息……访达在前台时第一行是「查看访达所选照片的信息」。
struct ExifLauncherTool: LauncherTool {
    static let toolID = "exif"
    let controller: ExifWindowController

    var id: String { Self.toolID }
    var name: String { "照片信息" }
    var icon: LauncherItem.Icon { .symbol("camera.aperture", .orange) }
    var keywords: [String] { ["exif", "zp", "zpxx", "zhaopian", "c2pa", "metadata", "元数据", "照片信息", "内容凭证"] }
    var summary: String { "查看照片的 EXIF、位置、内容凭证等全部信息（只读）" }

    func rootSections(for query: String, context: LauncherContext) -> [LauncherSection] {
        guard !query.isEmpty else { return [] }
        let tokens = FuzzyMatcher.tokens(of: query)
        let keys = ([name] + keywords + ["查看照片信息", "EXIF 查看器"]).map(TextKeys.init)
        var total = 0.0
        for token in tokens {
            guard let best = keys.compactMap({ FuzzyMatcher.score(token: token, in: $0) }).max() else { return [] }
            total += best
        }
        let score = total / Double(tokens.count)
        var items: [LauncherItem] = []
        if context.frontmostApp?.bundleIdentifier == "com.apple.finder" {
            items.append(LauncherItem(
                id: "exif:finder",
                title: "查看访达所选照片的信息",
                subtitle: "EXIF、位置、内容凭证（C2PA）",
                icon: icon,
                score: score + 1,
                perform: { [controller] in controller.showFinderSelection() },
                primaryHint: "查看"
            ))
        }
        items.append(LauncherItem(
            id: "exif:open",
            title: "打开照片信息查看器",
            subtitle: "把照片拖进去，或者 ⌘O 选择照片",
            icon: icon,
            score: score,
            perform: { [controller] in controller.show() },
            primaryHint: "打开"
        ))
        return [LauncherSection(id: "exif", title: "照片信息", items: items)]
    }
}

/// 访达里选中的文件（AppleScript）。第一次会弹「SyTools 想要控制访达」，要等用户点同意，所以超时设得长一些。
enum FinderSelection {
    enum Result {
        case files([URL])
        /// 没选中，或者没有权限（用户拒绝了「控制访达」）。
        case unavailable
    }

    static func read() async -> Result {
        await Task.detached(priority: .userInitiated) { () -> Result in
            let script = """
            tell application "Finder"
                set output to ""
                repeat with theItem in (selection as alias list)
                    set output to output & POSIX path of theItem & linefeed
                end repeat
                return output
            end tell
            """
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return .unavailable }
            let deadline = Date().addingTimeInterval(60)
            while process.isRunning, Date() < deadline { usleep(20_000) }
            if process.isRunning {
                process.terminate()
                return .unavailable
            }
            guard process.terminationStatus == 0 else { return .unavailable }
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let urls = text.split(separator: "\n").map { URL(fileURLWithPath: String($0)) }
            return .files(urls)
        }.value
    }
}

extension ExifWindowController {
    /// 查看访达里选中的照片（启动器、全局快捷键）。没选中照片时打开空的查看器并说明。
    func showFinderSelection() {
        Task {
            switch await FinderSelection.read() {
            case let .files(urls):
                let images = urls.filter { ExifViewerModel.isSupported($0) }
                if images.isEmpty {
                    model.notice = urls.isEmpty ? "访达里没有选中文件。选中照片后再试，或者直接把照片拖进来。" : "访达里选中的不是照片。"
                } else {
                    model.notice = nil
                }
                show(images)
            case .unavailable:
                model.notice = "没有读到访达里选中的文件。如果之前拒绝了「SyTools 想要控制访达」，可以在 系统设置 › 隐私与安全性 › 自动化 里打开。"
                show()
            }
        }
    }
}
