import AppKit
import UniformTypeIdentifiers

nonisolated enum BookmarkImportError: LocalizedError {
    case unsupportedFormat
    case empty

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat: "无法识别这个文件的格式。支持 D 书签导出的 JSON 和浏览器导出的 HTML 书签文件。"
        case .empty: "文件里没有找到书签。"
        }
    }
}

/// 读取外部书签文件：D 书签 JSON（v2）、SyTools 自身数据文件、浏览器 Netscape HTML。
nonisolated enum BookmarkImporter {
    static func parse(fileURL: URL) throws -> ImportedLibrary {
        let data = try Data(contentsOf: fileURL)
        switch fileURL.pathExtension.lowercased() {
        case "json":
            return try parseJSON(data)
        case "html", "htm":
            return try parseHTMLData(data)
        default:
            if let library = try? parseJSON(data) { return library }
            return try parseHTMLData(data)
        }
    }

    private static func parseHTMLData(_ data: Data) throws -> ImportedLibrary {
        let library = parseNetscapeHTML(HTMLFetcher.decode(data, contentType: nil))
        guard !library.bookmarks.isEmpty else { throw BookmarkImportError.empty }
        return library
    }

    // MARK: JSON

    static func parseJSON(_ data: Data) throws -> ImportedLibrary {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw BookmarkImportError.unsupportedFormat
        }
        let root: [String: Any]
        if let dictionary = object as? [String: Any] {
            root = dictionary
        } else if let array = object as? [[String: Any]] {
            root = ["bookmarks": array]
        } else {
            throw BookmarkImportError.unsupportedFormat
        }

        let folderDicts = root["folders"] as? [[String: Any]] ?? []
        let bookmarkDicts = root["bookmarks"] as? [[String: Any]] ?? []
        guard !folderDicts.isEmpty || !bookmarkDicts.isEmpty else { throw BookmarkImportError.empty }

        let folders: [BookmarkFolder] = folderDicts.compactMap { dict in
            guard let id = string(dict["_id"]) ?? string(dict["id"]),
                  let name = string(dict["name"]) ?? string(dict["title"]), !name.isEmpty
            else { return nil }
            return BookmarkFolder(
                id: id,
                name: name,
                parentID: nonEmpty(string(dict["parentId"]) ?? string(dict["parentID"]) ?? string(dict["parent_id"])),
                symbol: nonEmpty(string(dict["symbol"])),
                color: nonEmpty(string(dict["color"])),
                createdAt: DateParsing.parse(dict["createdAt"] ?? dict["created"]) ?? Date()
            )
        }

        let bookmarks: [Bookmark] = bookmarkDicts.compactMap { dict in
            guard let url = string(dict["url"])?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty else { return nil }
            let created = DateParsing.parse(dict["createdAt"] ?? dict["created"]) ?? Date()
            return Bookmark(
                id: nonEmpty(string(dict["_id"]) ?? string(dict["id"])) ?? Bookmark.makeID(),
                title: string(dict["title"]) ?? string(dict["name"]) ?? "",
                url: url,
                notes: string(dict["notes"]) ?? string(dict["description"]) ?? "",
                folderID: nonEmpty(string(dict["folderID"]) ?? string(dict["folderId"])),
                tags: dict["tags"] as? [String] ?? [],
                starred: (dict["starred"] as? NSNumber)?.boolValue ?? false,
                createdAt: created,
                updatedAt: DateParsing.parse(dict["updatedAt"] ?? dict["updated"]) ?? created,
                lastOpenedAt: DateParsing.parse(dict["lastOpenedAt"]),
                openCount: (dict["openCount"] as? NSNumber)?.intValue ?? 0
            )
        }
        return ImportedLibrary(folders: folders, bookmarks: bookmarks)
    }

    /// 读取快照里的 snapshotId（同步用）。
    static func snapshotID(in data: Data) -> String? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return nonEmpty(string(root["snapshotId"]))
    }

    private static func string(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value != "null" else { return nil }
        return value
    }

    // MARK: Netscape HTML（Chrome / Safari / Firefox / Edge / Dia 导出的格式）

    static func parseNetscapeHTML(_ html: String) -> ImportedLibrary {
        guard let regex = try? NSRegularExpression(pattern: #"<(/?)(dl|h3|a)\b([^>]*)>"#, options: .caseInsensitive) else {
            return ImportedLibrary(folders: [], bookmarks: [])
        }
        let ns = html as NSString
        var folders: [BookmarkFolder] = []
        var bookmarks: [Bookmark] = []
        var stack: [String?] = [nil]
        var pendingFolder: String?
        var consumedUpTo = 0

        for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            guard match.range.location >= consumedUpTo else { continue }
            let isClosing = ns.substring(with: match.range(at: 1)) == "/"
            let tag = ns.substring(with: match.range(at: 2)).lowercased()
            let attributes = HTMLText.attributes(inTag: ns.substring(with: match.range))
            let current = stack.last ?? nil

            switch (tag, isClosing) {
            case ("dl", false):
                stack.append(pendingFolder ?? current)
                pendingFolder = nil
            case ("dl", true):
                if stack.count > 1 { stack.removeLast() }
                pendingFolder = nil
            case ("h3", false):
                let (text, end) = innerText(after: match.range, closingTag: "</h3>", in: ns)
                let folder = BookmarkFolder(
                    name: text.isEmpty ? "未命名文件夹" : text,
                    parentID: current,
                    createdAt: DateParsing.parse(attributes["add_date"]) ?? Date()
                )
                folders.append(folder)
                pendingFolder = folder.id
                consumedUpTo = end
            case ("a", false):
                let (text, end) = innerText(after: match.range, closingTag: "</a>", in: ns)
                consumedUpTo = end
                guard let rawHref = attributes["href"] else { continue }
                let href = HTMLText.decodeEntities(rawHref).trimmingCharacters(in: .whitespacesAndNewlines)
                let lower = href.lowercased()
                guard !href.isEmpty, !lower.hasPrefix("javascript:"), !lower.hasPrefix("place:") else { continue }
                let created = DateParsing.parse(attributes["add_date"]) ?? Date()
                bookmarks.append(Bookmark(
                    title: text,
                    url: href,
                    folderID: current,
                    createdAt: created,
                    updatedAt: DateParsing.parse(attributes["last_modified"]) ?? created
                ))
            default:
                break
            }
        }
        return ImportedLibrary(folders: folders, bookmarks: bookmarks)
    }

    private static func innerText(after range: NSRange, closingTag: String, in ns: NSString) -> (String, Int) {
        let start = range.location + range.length
        let searchRange = NSRange(location: start, length: ns.length - start)
        let close = ns.range(of: closingTag, options: .caseInsensitive, range: searchRange)
        guard close.location != NSNotFound else { return ("", start) }
        let raw = ns.substring(with: NSRange(location: start, length: close.location - start))
        let stripped = raw.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        let text = HTMLText.collapseWhitespace(HTMLText.decodeEntities(stripped))
        return (text, close.location + close.length)
    }
}

nonisolated enum BookmarkExporter {
    /// 与旧版 D 书签兼容的 JSON（version 2）。同步快照也用这个格式。
    static func legacyJSON(_ library: ImportedLibrary, snapshotID: String? = nil) throws -> Data {
        let folders: [[String: Any]] = library.folders.map { folder in
            var dict: [String: Any] = [
                "_id": folder.id,
                "name": folder.name,
                "parentId": folder.parentID ?? NSNull(),
                "createdAt": DateParsing.legacyString(folder.createdAt),
            ]
            if let symbol = folder.symbol { dict["symbol"] = symbol }
            if let color = folder.color { dict["color"] = color }
            return dict
        }
        let bookmarks: [[String: Any]] = library.bookmarks.map { bookmark in
            var dict: [String: Any] = [
                "_id": bookmark.id,
                "title": bookmark.title,
                "url": bookmark.url,
                "description": bookmark.notes,
                "folderId": bookmark.folderID ?? NSNull(),
                "createdAt": DateParsing.legacyString(bookmark.createdAt),
                "updatedAt": DateParsing.legacyString(bookmark.updatedAt),
                "openCount": bookmark.openCount,
            ]
            if !bookmark.tags.isEmpty { dict["tags"] = bookmark.tags }
            if bookmark.starred { dict["starred"] = true }
            if let opened = bookmark.lastOpenedAt { dict["lastOpenedAt"] = DateParsing.legacyString(opened) }
            return dict
        }
        var root: [String: Any] = [
            "version": 2,
            "generator": "SyTools",
            "exportDate": DateParsing.legacyString(Date()),
            "folders": folders,
            "bookmarks": bookmarks,
        ]
        if let snapshotID { root["snapshotId"] = snapshotID }
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    /// 浏览器通用的 Netscape 书签格式，保留完整的文件夹层级。
    static func netscapeHTML(_ library: ImportedLibrary) -> String {
        let folderIDs = Set(library.folders.map(\.id))
        var childFolders: [String?: [BookmarkFolder]] = [:]
        for folder in library.folders {
            let parent = folder.parentID.flatMap { folderIDs.contains($0) && $0 != folder.id ? $0 : nil }
            childFolders[parent, default: []].append(folder)
        }
        var childBookmarks: [String?: [Bookmark]] = [:]
        for bookmark in library.bookmarks {
            let folder = bookmark.folderID.flatMap { folderIDs.contains($0) ? $0 : nil }
            childBookmarks[folder, default: []].append(bookmark)
        }

        var lines = [
            "<!DOCTYPE NETSCAPE-Bookmark-file-1>",
            "<!-- This is an automatically generated file.",
            "     It will be read and overwritten.",
            "     DO NOT EDIT! -->",
            "<META HTTP-EQUIV=\"Content-Type\" CONTENT=\"text/html; charset=UTF-8\">",
            "<TITLE>Bookmarks</TITLE>",
            "<H1>Bookmarks</H1>",
            "<DL><p>",
        ]
        var visited = Set<String>()

        func write(folder parent: String?, indent: Int) {
            let pad = String(repeating: "    ", count: indent)
            let folders = (childFolders[parent] ?? []).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            for folder in folders where visited.insert(folder.id).inserted {
                let date = Int(folder.createdAt.timeIntervalSince1970)
                lines.append("\(pad)<DT><H3 ADD_DATE=\"\(date)\" LAST_MODIFIED=\"\(date)\">\(HTMLText.escape(folder.name))</H3>")
                lines.append("\(pad)<DL><p>")
                write(folder: folder.id, indent: indent + 1)
                lines.append("\(pad)</DL><p>")
            }
            for bookmark in (childBookmarks[parent] ?? []).sorted(by: { $0.createdAt < $1.createdAt }) {
                let added = Int(bookmark.createdAt.timeIntervalSince1970)
                let modified = Int(bookmark.updatedAt.timeIntervalSince1970)
                lines.append("\(pad)<DT><A HREF=\"\(HTMLText.escape(bookmark.url))\" ADD_DATE=\"\(added)\" LAST_MODIFIED=\"\(modified)\">\(HTMLText.escape(bookmark.displayTitle))</A>")
            }
        }
        write(folder: nil, indent: 1)
        lines.append("</DL><p>")
        return lines.joined(separator: "\n") + "\n"
    }
}

/// 导入、导出、恢复的交互流程（文件面板 + 结果提示）。
enum DataTransfer {
    enum ExportFormat {
        case html
        case json
    }

    static func importInteractively(into store: BookmarkStore, undoManager: UndoManager? = nil) {
        let panel = NSOpenPanel()
        panel.title = "导入书签"
        panel.message = "选择 D 书签导出的 JSON 文件，或浏览器导出的 HTML 书签文件。"
        panel.prompt = "导入"
        panel.allowedContentTypes = [.json, .html]
        panel.allowsMultipleSelection = false
        WindowCoordinator.activateForeground()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let library = try BookmarkImporter.parse(fileURL: url)
            let summary = store.merge(library, undoManager: undoManager)
            var message = "新增 \(summary.addedBookmarks) 个书签、\(summary.addedFolders) 个文件夹。"
            if summary.skippedDuplicates > 0 {
                message += "\n跳过了 \(summary.skippedDuplicates) 个已经存在的网址。"
            }
            showAlert(title: "导入完成", message: message)
        } catch {
            showAlert(title: "导入失败", message: error.localizedDescription, style: .warning)
        }
    }

    static func exportInteractively(_ store: BookmarkStore, format: ExportFormat) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let panel = NSSavePanel()
        panel.title = "导出书签"
        panel.allowedContentTypes = [format == .html ? .html : .json]
        panel.nameFieldStringValue = "SyTools 书签 \(formatter.string(from: Date())).\(format == .html ? "html" : "json")"
        WindowCoordinator.activateForeground()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let library = store.currentLibrary
            let data: Data
            switch format {
            case .html: data = Data(BookmarkExporter.netscapeHTML(library).utf8)
            case .json: data = try BookmarkExporter.legacyJSON(library)
            }
            try data.write(to: url, options: .atomic)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            showAlert(title: "导出失败", message: error.localizedDescription, style: .warning)
        }
    }

    static func restoreFromBackup(into store: BookmarkStore) {
        let panel = NSOpenPanel()
        panel.title = "从备份恢复"
        panel.message = "选择一个备份文件。当前的书签会先自动备份，再被替换。"
        panel.prompt = "恢复"
        panel.directoryURL = AppPaths.backupsDirectory
        panel.allowedContentTypes = [.json]
        WindowCoordinator.activateForeground()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let library = try BookmarkImporter.parse(fileURL: url)
            let alert = NSAlert()
            alert.messageText = "用这个备份替换当前全部书签？"
            alert.informativeText = "备份里有 \(library.bookmarks.count) 个书签、\(library.folders.count) 个文件夹。当前数据会先保存到备份目录。"
            alert.addButton(withTitle: "替换")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            store.makeBackup(label: "before-restore")
            store.replaceLibrary(with: library)
        } catch {
            showAlert(title: "恢复失败", message: error.localizedDescription, style: .warning)
        }
    }

    static func showAlert(title: String, message: String, style: NSAlert.Style = .informational) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = message
        WindowCoordinator.activateForeground()
        alert.runModal()
    }
}
