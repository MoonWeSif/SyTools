import SwiftUI

/// 右侧检查器：单选时查看和编辑，多选时批量操作。
/// 用系统检查器，不加背景；检查器本身在玻璃层上，里面的按钮用普通的小号按钮，不再加玻璃。
struct BookmarkInspector: View {
    @Environment(BookmarkStore.self) private var store
    @Environment(BookmarksUIState.self) private var ui

    var body: some View {
        let selected = store.bookmarks(withIDs: ui.selection)
        if selected.count == 1, let bookmark = selected.first {
            BookmarkDetailForm(bookmark: bookmark)
                .id(bookmark.id)
        } else if selected.count > 1 {
            MultiSelectionForm(bookmarks: selected)
        } else {
            ContentUnavailableView("未选择书签", systemImage: "sidebar.trailing", description: Text("选择一个书签来查看和编辑。"))
        }
    }
}

private struct BookmarkDetailForm: View {
    let bookmark: Bookmark
    @Environment(BookmarkStore.self) private var store
    @Environment(BookmarksUIState.self) private var ui
    @Environment(\.undoManager) private var undoManager

    @State private var draft: BookmarkDraft
    /// 表单载入（或上次保存）时书签的值，用来判断用户改了哪些字段。
    @State private var baseline: BookmarkDraft
    /// 输入的网址无效：保留输入内容并提示，不保存。
    @State private var invalidURL = false
    /// 加星标时星形轻弹一下（不论是从这里、菜单还是快捷键加的）。
    @State private var starBounce = 0
    @FocusState private var focus: Field?

    private enum Field { case title, url, notes }

    init(bookmark: Bookmark) {
        self.bookmark = bookmark
        _draft = State(initialValue: BookmarkDraft(bookmark))
        _baseline = State(initialValue: BookmarkDraft(bookmark))
    }

    var body: some View {
        Form {
            Section {
                header
            }

            Section("信息") {
                TextField("网址", text: $draft.url)
                    .focused($focus, equals: .url)
                    .onSubmit(commit)
                if invalidURL {
                    Label("不是有效的网址，没有保存。", systemImage: "exclamationmark.triangle.fill")
                        .font(AppFont.secondary)
                        .foregroundStyle(.orange)
                        .transition(.opacity)
                }
                FolderPicker(title: "文件夹", selection: $draft.folderID)
            }

            Section("备注") {
                TextField("备注", text: $draft.notes, prompt: Text("添加备注，方便以后找到"), axis: .vertical)
                    .labelsHidden()
                    .lineLimit(3...12)
                    .focused($focus, equals: .notes)
            }

            Section("统计") {
                LabeledContent("添加时间", value: bookmark.createdAt.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("修改时间", value: bookmark.updatedAt.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("上次打开", value: bookmark.lastOpenedAt?.formatted(.relative(presentation: .named)) ?? "从未")
                UsageRow(bookmark: bookmark)
            }
            // 检查器整体用小号控件（紧凑），统计这几行是纯文字，单独放大到 12pt（小号控件的文字只有 11pt，日期看不清）。
            .font(AppFont.secondary)
        }
        .formStyle(.grouped)
        .controlSize(.small)
        .onChange(of: focus) { oldValue, _ in
            if oldValue != nil { commit() }
        }
        .onChange(of: draft.folderID) { commit() }
        .onChange(of: bookmark.starred) { _, starred in
            if starred, !Motion.reduceMotion { starBounce += 1 }
        }
        .onChange(of: bookmark) { _, newValue in
            // 别处（同步、撤销）改了这条书签：没在改的字段换成新值，正在改的保留。
            let newBase = BookmarkDraft(newValue)
            draft.rebase(from: baseline, onto: newBase)
            baseline = newBase
        }
        .onChange(of: ui.inspectorFocusRequest) { _, request in
            if request != nil { focusTitle() }
        }
        .onAppear {
            if ui.inspectorFocusRequest != nil { focusTitle() }
        }
        .onDisappear(perform: commit)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            FaviconTile(bookmark, size: 56)
            TextField("标题", text: $draft.title, prompt: Text(bookmark.displayHost), axis: .vertical)
                .labelsHidden()
                .textFieldStyle(.plain)
                .multilineTextAlignment(.leading)
                .font(.title3.weight(.semibold))
                .controlSize(.regular)
                .lineLimit(1...3)
                .focused($focus, equals: .title)
                .onSubmit(commit)
            Button {
                BookmarkActions.open([bookmark], store: store)
            } label: {
                HStack(spacing: 3) {
                    Text(bookmark.displayHost)
                    Image(systemName: "arrow.up.forward")
                        .imageScale(.small)
                }
            }
            .buttonStyle(.link)
            .help(bookmark.url)

            HStack(spacing: 6) {
                Menu {
                    ForEach(BookmarkActions.installedBrowsers()) { browser in
                        Button {
                            BookmarkActions.open([bookmark], store: store, with: browser)
                        } label: {
                            Label { Text(browser.name) } icon: { Image(nsImage: browser.icon) }
                        }
                    }
                } label: {
                    Label("打开", systemImage: "safari")
                } primaryAction: {
                    BookmarkActions.open([bookmark], store: store)
                }
                .fixedSize()
                .help("在浏览器中打开；点箭头选择浏览器")

                CopyLinksButton(bookmarks: [bookmark])

                if let url = URL(string: bookmark.url) {
                    ShareLink(item: url) {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }
                    .help("分享")
                }

                Button {
                    store.setStarred([bookmark.id], !bookmark.starred, undoManager: undoManager)
                } label: {
                    Label(bookmark.starred ? "取消星标" : "加星标", systemImage: bookmark.starred ? "star.fill" : "star")
                        .foregroundStyle(bookmark.starred ? AnyShapeStyle(.yellow) : AnyShapeStyle(.primary))
                        .contentTransition(.symbolEffect(.replace))
                        .symbolEffect(.bounce, value: starBounce)
                }
                .help(bookmark.starred ? "取消星标（⇧⌘L）" : "加星标（⇧⌘L）")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.bordered)
        }
        .padding(.vertical, 4)
    }

    private func focusTitle() {
        ui.inspectorFocusRequest = nil
        DispatchQueue.main.async { focus = .title }
    }

    private func commit() {
        guard store.bookmark(id: bookmark.id) != nil else { return }
        let edited = draft
        let base = baseline
        store.updateBookmark(id: bookmark.id, undoManager: undoManager) { bookmark in
            edited.applyChanges(since: base, to: &bookmark)
        }
        // 表单显示保存后的结果（规范化后的网址；被拒绝的空标题恢复原值）。无效的网址保留输入内容并提示。
        guard let updated = store.bookmark(id: bookmark.id) else { return }
        let fresh = BookmarkDraft(updated)
        var shown = fresh
        let invalid = edited.url != base.url && URLHelpers.normalizedInput(edited.url) == nil
        if invalid != invalidURL {
            withMotion(Motion.standard) { invalidURL = invalid }
        }
        if invalid { shown.url = edited.url }
        baseline = fresh
        draft = shown
    }
}

/// 「打开次数」：多台 Mac 都打开过时，分设备列出。
private struct UsageRow: View {
    let bookmark: Bookmark
    @Environment(BookmarkStore.self) private var store
    @Environment(CloudSyncController.self) private var sync

    var body: some View {
        LabeledContent("打开次数") {
            VStack(alignment: .trailing, spacing: 2) {
                Text("\(bookmark.openCount) 次")
                if perDevice.count > 1 {
                    Text(perDevice.map { "\($0.name) \($0.count) 次" }.joined(separator: " · "))
                        .font(AppFont.secondary)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
    }

    private var perDevice: [(name: String, count: Int)] {
        let names = Dictionary(sync.devices.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return store.usage
            .compactMap { deviceID, entries -> (name: String, count: Int, isThisMac: Bool)? in
                guard let count = entries[bookmark.id]?.count, count > 0 else { return nil }
                let isThisMac = deviceID == store.device.id
                return (isThisMac ? "这台 Mac" : names[deviceID] ?? "其他 Mac", count, isThisMac)
            }
            .sorted { $0.isThisMac != $1.isThisMac ? $0.isThisMac : $0.count > $1.count }
            .map { ($0.name, $0.count) }
    }
}

private struct MultiSelectionForm: View {
    let bookmarks: [Bookmark]
    @Environment(BookmarkStore.self) private var store
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        Form {
            Section {
                VStack(spacing: 10) {
                    ZStack {
                        ForEach(Array(bookmarks.prefix(3).enumerated().reversed()), id: \.element.id) { index, bookmark in
                            FaviconTile(bookmark, size: 44)
                                .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                                .rotationEffect(.degrees(Double(index) * 8 - 8))
                                .offset(x: CGFloat(index) * 14 - 14)
                        }
                    }
                    .frame(height: 56)
                    .accessibilityHidden(true)
                    Text("已选择 \(bookmarks.count) 个书签")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            Section {
                FolderPicker(title: "移动到", selection: Binding(
                    get: { commonFolderID ?? nil },
                    set: { store.moveBookmarks(Set(bookmarks.map(\.id)), to: $0, undoManager: undoManager) }
                ), mixedTitle: commonFolderID == nil ? "多个文件夹" : nil)
            }
            Section {
                Button("全部打开", systemImage: "safari") {
                    BookmarkActions.open(bookmarks, store: store)
                }
                CopyLinksButton(bookmarks: bookmarks)
                let allStarred = bookmarks.allSatisfy(\.starred)
                Button(allStarred ? "取消星标" : "加星标", systemImage: allStarred ? "star.slash" : "star") {
                    store.setStarred(Set(bookmarks.map(\.id)), !allStarred, undoManager: undoManager)
                }
                Button("删除 \(bookmarks.count) 个书签", systemImage: "trash", role: .destructive) {
                    store.deleteBookmarks(Set(bookmarks.map(\.id)), undoManager: undoManager)
                }
            }
        }
        .formStyle(.grouped)
        .controlSize(.small)
    }

    /// 所选书签都在同一个文件夹时是它（未归类为 .some(nil)），否则为 nil。
    private var commonFolderID: String?? {
        let ids = Set(bookmarks.map { store.validFolderID($0.folderID) })
        return ids.count == 1 ? .some(ids.first!) : nil
    }
}

/// 「复制链接」按钮：点了以后图标变成对勾约 1.5 秒，确认已复制（减弱动态效果时直接切换，不加动画）。
private struct CopyLinksButton: View {
    let bookmarks: [Bookmark]
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button(action: copy) {
            Label(copied ? "已复制" : "复制链接", systemImage: copied ? "checkmark" : "link")
                .contentTransition(.symbolEffect(.replace))
        }
        .help(copied ? "已复制" : "复制链接")
        .onDisappear { resetTask?.cancel() }
        #if DEBUG
        // 动效检查（--motion-check）用：没有辅助功能客户端时按不到 SwiftUI 按钮。
        .onReceive(NotificationCenter.default.publisher(for: .debugPressCopyLinks)) { _ in copy() }
        #endif
    }

    private func copy() {
        BookmarkActions.copyLinks(bookmarks)
        withMotion(Motion.quick) { copied = true }
        AccessibilityNotification.Announcement(bookmarks.count == 1 ? "已复制链接" : "已复制 \(bookmarks.count) 个链接").post()
        resetTask?.cancel()
        resetTask = Task {
            try? await Task.sleep(for: .seconds(Motion.seconds(1.5)))
            guard !Task.isCancelled else { return }
            withMotion(Motion.quick) { copied = false }
        }
    }
}

#if DEBUG
extension Notification.Name {
    static let debugPressCopyLinks = Notification.Name("SyToolsDebugPressCopyLinks")
}
#endif
