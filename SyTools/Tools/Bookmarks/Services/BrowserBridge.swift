import AppKit

nonisolated struct BrowserPage: Equatable, Sendable {
    var url: String
    var title: String
    var browserName: String
}

/// 通过 AppleScript 读取前台浏览器当前标签页的标题和网址。
/// 首次使用时系统会询问是否允许 SyTools 控制该浏览器。
nonisolated enum BrowserBridge {
    private struct Browser {
        let name: String
        let script: String
    }

    private static func chromiumScript(_ bundleID: String) -> String {
        """
        tell application id "\(bundleID)"
            if (count of windows) is 0 then return ""
            set t to active tab of front window
            return (URL of t) & linefeed & (title of t)
        end tell
        """
    }

    private static let browsers: [String: Browser] = [
        "com.apple.Safari": Browser(name: "Safari", script: """
            tell application id "com.apple.Safari"
                if (count of documents) is 0 then return ""
                return (URL of front document) & linefeed & (name of front document)
            end tell
            """),
        "com.apple.SafariTechnologyPreview": Browser(name: "Safari", script: """
            tell application id "com.apple.SafariTechnologyPreview"
                if (count of documents) is 0 then return ""
                return (URL of front document) & linefeed & (name of front document)
            end tell
            """),
        "company.thebrowser.dia": Browser(name: "Dia", script: chromiumScript("company.thebrowser.dia")),
        "company.thebrowser.Browser": Browser(name: "Arc", script: chromiumScript("company.thebrowser.Browser")),
        "com.google.Chrome": Browser(name: "Chrome", script: chromiumScript("com.google.Chrome")),
        "com.google.Chrome.beta": Browser(name: "Chrome Beta", script: chromiumScript("com.google.Chrome.beta")),
        "com.microsoft.edgemac": Browser(name: "Edge", script: chromiumScript("com.microsoft.edgemac")),
        "com.brave.Browser": Browser(name: "Brave", script: chromiumScript("com.brave.Browser")),
        "com.vivaldi.Vivaldi": Browser(name: "Vivaldi", script: chromiumScript("com.vivaldi.Vivaldi")),
        "org.chromium.Chromium": Browser(name: "Chromium", script: chromiumScript("org.chromium.Chromium")),
    ]

    static func isSupported(_ app: NSRunningApplication?) -> Bool {
        guard let bundleID = app?.bundleIdentifier else { return false }
        return browsers[bundleID] != nil
    }

    static func currentPage(of app: NSRunningApplication?) async -> BrowserPage? {
        guard let bundleID = app?.bundleIdentifier, let browser = browsers[bundleID] else { return nil }
        let output = await Task.detached(priority: .userInitiated) {
            runAppleScript(browser.script)
        }.value
        guard let output, !output.isEmpty else { return nil }
        let parts = output.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let url = parts.first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
        guard let scheme = URL(string: url)?.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return BrowserPage(url: url, title: title.isEmpty ? URLHelpers.displayHost(of: url) : title, browserName: browser.name)
    }

    /// 用 osascript 子进程执行，避免阻塞主线程；最多等 3 秒。
    private static func runAppleScript(_ source: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let deadline = Date().addingTimeInterval(3)
        while process.isRunning && Date() < deadline {
            usleep(15_000)
        }
        if process.isRunning {
            process.terminate()
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .newlines)
    }
}
