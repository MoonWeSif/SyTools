import AppKit

struct BrowserApp: Identifiable, Hashable {
    let bundleID: String
    let name: String
    let url: URL
    var id: String { bundleID }

    var icon: NSImage {
        let image = NSWorkspace.shared.icon(forFile: url.path)
        image.size = NSSize(width: 16, height: 16)
        return image
    }
}

/// 打开、复制等对书签的常用操作。
enum BookmarkActions {
    static func open(_ bookmarks: [Bookmark], store: BookmarkStore, with browser: BrowserApp? = nil) {
        guard !bookmarks.isEmpty else { return }
        #if DEBUG
        if ProcessInfo.processInfo.environment["SYTOOLS_DRY_OPEN"] == "1" {
            NSLog("SyTools DRY OPEN: \(bookmarks.map(\.displayTitle))")
            return
        }
        #endif
        let target = browser?.url ?? preferredBrowserURL()
        var webURLs: [URL] = []
        for bookmark in bookmarks {
            guard let url = URL(string: bookmark.url) else { continue }
            let scheme = url.scheme?.lowercased()
            if scheme == "http" || scheme == "https" {
                webURLs.append(url)
            } else {
                // 非网页链接（如 obsidian://、mailto:）交给系统默认应用。
                NSWorkspace.shared.open(url)
            }
            store.recordOpen(bookmark.id)
        }
        guard !webURLs.isEmpty else { return }
        if let target {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.open(webURLs, withApplicationAt: target, configuration: configuration)
        } else {
            webURLs.forEach { NSWorkspace.shared.open($0) }
        }
    }

    /// 设置里指定的浏览器；未指定则返回 nil（使用系统默认浏览器）。
    static func preferredBrowserURL() -> URL? {
        guard let bundleID = UserDefaults.standard.string(forKey: SettingsKey.openWithBundleID), !bundleID.isEmpty else { return nil }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
    }

    static func installedBrowsers() -> [BrowserApp] {
        guard let probe = URL(string: "https://example.com") else { return [] }
        var seen = Set<String>()
        return NSWorkspace.shared.urlsForApplications(toOpen: probe).compactMap { url in
            guard let bundle = Bundle(url: url), let bundleID = bundle.bundleIdentifier,
                  seen.insert(bundleID).inserted
            else { return nil }
            let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            return BrowserApp(bundleID: bundleID, name: name, url: url)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// 拷贝用的剪贴板。调试版设了 SYTOOLS_DRY_OPEN=1（自动化检查）时写到单独的剪贴板，不覆盖用户的系统剪贴板。
    static var pasteboard: NSPasteboard {
        #if DEBUG
        if ProcessInfo.processInfo.environment["SYTOOLS_DRY_OPEN"] == "1" {
            return NSPasteboard(name: NSPasteboard.Name("com.syferie.SyTools.debug.dry-run"))
        }
        #endif
        return .general
    }

    static func copyLinks(_ bookmarks: [Bookmark]) {
        guard !bookmarks.isEmpty else { return }
        let pasteboard = Self.pasteboard
        pasteboard.clearContents()
        if bookmarks.count == 1, let url = URL(string: bookmarks[0].url) {
            pasteboard.writeObjects([url as NSURL])
        }
        pasteboard.setString(bookmarks.map(\.url).joined(separator: "\n"), forType: .string)
    }

    enum CopyFormat: CaseIterable {
        case markdown
        case title
        case titleAndLink
        case html

        var title: String {
            switch self {
            case .markdown: "Markdown 链接"
            case .title: "标题"
            case .titleAndLink: "标题和链接"
            case .html: "HTML 链接"
            }
        }
    }

    static func copy(_ bookmarks: [Bookmark], as format: CopyFormat) {
        guard !bookmarks.isEmpty else { return }
        let pasteboard = Self.pasteboard
        pasteboard.clearContents()
        switch format {
        case .markdown:
            pasteboard.setString(bookmarks.map(markdown).joined(separator: "\n"), forType: .string)
        case .title:
            pasteboard.setString(bookmarks.map(\.displayTitle).joined(separator: "\n"), forType: .string)
        case .titleAndLink:
            pasteboard.setString(bookmarks.map { "\($0.displayTitle)\n\($0.url)" }.joined(separator: "\n\n"), forType: .string)
        case .html:
            // 富文本：粘贴到邮件、备忘录里是可点的链接；纯文本处粘贴出 HTML 源码。
            let html = bookmarks.map { "<a href=\"\(escapeHTML($0.url))\">\(escapeHTML($0.displayTitle))</a>" }.joined(separator: "<br>\n")
            pasteboard.setString(html, forType: .html)
            pasteboard.setString(html, forType: .string)
        }
    }

    static func markdown(_ bookmark: Bookmark) -> String {
        let title = bookmark.displayTitle
            .replacingOccurrences(of: "[", with: "\\[")
            .replacingOccurrences(of: "]", with: "\\]")
        let url = bookmark.url
            .replacingOccurrences(of: "(", with: "%28")
            .replacingOccurrences(of: ")", with: "%29")
            .replacingOccurrences(of: " ", with: "%20")
        return "[\(title)](\(url))"
    }

    private static func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

/// 文件夹选择器里「最近使用」的文件夹（本机偏好，不同步）。
enum RecentFolders {
    static let limit = 4

    static func note(_ folderID: String?) {
        guard let folderID else { return }
        var ids = UserDefaults.standard.stringArray(forKey: SettingsKey.recentFolderIDs) ?? []
        ids.removeAll { $0 == folderID }
        ids.insert(folderID, at: 0)
        UserDefaults.standard.set(Array(ids.prefix(limit)), forKey: SettingsKey.recentFolderIDs)
    }

    static func ids(in store: BookmarkStore) -> [String] {
        (UserDefaults.standard.stringArray(forKey: SettingsKey.recentFolderIDs) ?? []).filter { store.folder(id: $0) != nil }
    }
}
