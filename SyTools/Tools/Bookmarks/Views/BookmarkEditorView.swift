import SwiftUI

/// 添加 / 编辑书签的表单。既用作主窗口里的 sheet，也用作「收藏当前网页」的独立小窗。
struct BookmarkEditorView: View {
    let request: EditorRequest
    var onFinish: (Bool) -> Void

    @Environment(BookmarkStore.self) private var store
    @Environment(\.undoManager) private var undoManager

    @State private var draft: BookmarkDraft
    /// 编辑模式下书签原来的值，保存时只写回改过的字段。
    @State private var baseline = BookmarkDraft()
    @State private var isFetchingTitle = false
    @FocusState private var focus: Field?

    private enum Field { case url, title, notes }

    init(request: EditorRequest, onFinish: @escaping (Bool) -> Void) {
        self.request = request
        self.onFinish = onFinish
        switch request.mode {
        case .add(let prefill): _draft = State(initialValue: prefill)
        case .edit: _draft = State(initialValue: BookmarkDraft())
        }
    }

    private var editingID: String? {
        if case .edit(let id) = request.mode { return id }
        return nil
    }

    private var normalizedURL: String? { URLHelpers.normalizedInput(draft.url) }

    private var duplicate: Bookmark? {
        guard let url = normalizedURL, let existing = store.existingBookmark(forURL: url), existing.id != editingID else { return nil }
        return existing
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                FaviconTile(urlString: normalizedURL ?? "", title: draft.title, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(editingID == nil ? "添加书签" : "编辑书签")
                        .font(.title3.weight(.semibold))
                    Text(normalizedURL.map(URLHelpers.displayHost(of:)) ?? "输入网址")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Form {
                TextField("网址：", text: $draft.url, prompt: Text("https://"))
                    .focused($focus, equals: .url)
                    .onSubmit(fetchTitleIfNeeded)
                TextField("标题：", text: $draft.title, prompt: Text(isFetchingTitle ? "正在获取网页标题…" : "网页标题"))
                    .focused($focus, equals: .title)
                FolderPicker(title: "文件夹：", selection: $draft.folderID)
                TextField("备注：", text: $draft.notes, prompt: Text("可选"), axis: .vertical)
                    .lineLimit(2...5)
                    .focused($focus, equals: .notes)
            }
            .formStyle(.columns)

            if let duplicate {
                let folder = store.folderPath(duplicate.folderID)
                Label("这个网址已经收藏在「\(folder.isEmpty ? "未归类" : folder)」", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }

            HStack {
                Spacer()
                Button("取消", role: .cancel) { onFinish(false) }
                    .keyboardShortcut(.cancelAction)
                Button(editingID == nil ? "添加" : "保存") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(normalizedURL == nil)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear(perform: prepare)
        .onChange(of: focus) { oldValue, _ in
            if oldValue == .url { fetchTitleIfNeeded() }
        }
    }

    private func prepare() {
        if let editingID, let bookmark = store.bookmark(id: editingID) {
            draft = BookmarkDraft(bookmark)
            baseline = draft
            focus = .title
        } else if draft.url.isEmpty {
            focus = .url
        } else {
            focus = .title
            fetchTitleIfNeeded()
        }
    }

    private func fetchTitleIfNeeded() {
        guard draft.title.trimmingCharacters(in: .whitespaces).isEmpty,
              !isFetchingTitle,
              let string = normalizedURL,
              let url = URL(string: string)
        else { return }
        isFetchingTitle = true
        Task {
            let title = await PageMetadata.fetchTitle(for: url)
            isFetchingTitle = false
            if let title, draft.title.trimmingCharacters(in: .whitespaces).isEmpty {
                draft.title = title
            }
        }
    }

    private func save() {
        guard let url = normalizedURL else { return }
        var cleaned = draft
        cleaned.url = url
        cleaned.title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let editingID {
            let edited = draft
            let base = baseline
            store.updateBookmark(id: editingID, undoManager: undoManager) { bookmark in
                edited.applyChanges(since: base, to: &bookmark)
            }
        } else {
            store.addBookmark(cleaned, undoManager: undoManager)
            UserDefaults.standard.set(cleaned.folderID, forKey: SettingsKey.lastAddFolderID)
        }
        onFinish(true)
    }
}
