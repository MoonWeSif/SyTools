import SwiftUI

/// 一次性从旧版 D 书签的 WebDAV 同步目录导入最新快照（DBookmarks-*.json），用于搬家。
struct LegacyImportView: View {
    @Environment(BookmarkStore.self) private var store
    @AppStorage(SettingsKey.legacyWebDAVURL) private var serverURL = ""
    @AppStorage(SettingsKey.legacyWebDAVUsername) private var username = ""
    @AppStorage(SettingsKey.legacyWebDAVFolder) private var folder = "/bookmarks"
    @State private var password = Keychain.password(account: Self.keychainAccount) ?? ""
    @State private var isWorking = false
    @State private var result: Result?

    var onClose: () -> Void

    static let keychainAccount = "legacy-dbookmarks"

    private struct Result {
        var message: String
        var isError: Bool
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("服务器地址", text: $serverURL, prompt: Text("https://dav.jianguoyun.com/dav/"))
                    TextField("用户名", text: $username)
                    SecureField("密码", text: $password, prompt: Text("坚果云等服务请使用应用密码"))
                    TextField("远程目录", text: $folder, prompt: Text("/bookmarks"))
                } header: {
                    Text("旧版 D 书签的 WebDAV 设置")
                } footer: {
                    Text("会导入目录里最新的一份快照。已有的网址会跳过，导入后可以撤销。")
                        .foregroundStyle(.secondary)
                }
                if let result {
                    Section {
                        Label(result.message, systemImage: result.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(result.isError ? Color.orange : Color.green)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(isWorking)

            HStack {
                if isWorking { ProgressView().controlSize(.small) }
                Spacer()
                Button(result?.isError == false ? "完成" : "取消") { onClose() }
                    .keyboardShortcut(.cancelAction)
                Button("导入") { Task { await runImport() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isWorking || serverURL.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 460)
    }

    private func runImport() async {
        isWorking = true
        result = nil
        defer { isWorking = false }
        Keychain.setPassword(password, account: Self.keychainAccount)
        let config = WebDAVConfig(serverURL: serverURL, username: username, password: password, folder: folder)
        do {
            let message = try await LegacyImport.run(config: config, into: store, undoManager: AppServices.shared.windows.bookmarksUndoManager)
            result = Result(message: message, isError: false)
        } catch {
            result = Result(message: "导入失败：\(CloudSyncController.describe(error))", isError: true)
        }
    }
}

enum LegacyImport {
    enum Failure: LocalizedError {
        case noSnapshot

        var errorDescription: String? { "这个目录里没有找到 D 书签的快照（DBookmarks-*.json）。" }
    }

    /// 下载目录里最新的快照并导入。返回给用户看的结果说明。
    static func run(config: WebDAVConfig, into store: BookmarkStore, undoManager: UndoManager?) async throws -> String {
        let client = WebDAVClient(config: config)
        let snapshots = try await client.list()
            .filter { !$0.isDirectory && $0.name.lowercased().hasPrefix("dbookmarks-") && $0.name.lowercased().hasSuffix(".json") }
            .sorted { lhs, rhs in
                switch (lhs.lastModified, rhs.lastModified) {
                case let (l?, r?) where l != r: return l > r
                default: return lhs.name > rhs.name
                }
            }
        guard let latest = snapshots.first else { throw Failure.noSnapshot }
        let data = try await client.download(latest.url)
        let library = try BookmarkImporter.parseJSON(data)
        let summary = store.merge(library, undoManager: undoManager)
        var message = "已从 \(latest.name) 导入 \(summary.addedBookmarks) 个书签、\(summary.addedFolders) 个文件夹"
        if summary.skippedDuplicates > 0 { message += "，跳过已有的 \(summary.skippedDuplicates) 个" }
        return message + "。"
    }
}
