import SwiftUI

/// 表单里的「文件夹」一行：点开是可搜索的文件夹选择框。
struct FolderPicker: View {
    let title: String
    @Binding var selection: String?
    /// 多选且所在文件夹不同时显示的文字。
    var mixedTitle: String?

    var body: some View {
        LabeledContent(title) {
            FolderPickerButton(selection: $selection, mixedTitle: mixedTitle)
        }
    }
}

/// 显示当前文件夹的按钮，点开弹出 `FolderPickerPopover`。
struct FolderPickerButton: View {
    @Binding var selection: String?
    var mixedTitle: String?
    @Environment(BookmarkStore.self) private var store
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: 5) {
                if mixedTitle == nil {
                    if let folder = store.folder(id: selection) {
                        FolderIcon(folder: folder)
                    } else {
                        Image(systemName: "tray")
                    }
                }
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .imageScale(.small)
                    .foregroundStyle(.secondary)
            }
        }
        .help(store.folderPath(selection).isEmpty ? "未归类" : store.folderPath(selection))
        #if DEBUG
        .onAppear {
            if ProcessInfo.processInfo.environment["SYTOOLS_OPEN_FOLDER_PICKER"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { isPresented = true }
            }
        }
        #endif
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            FolderPickerPopover(selection: selection) { picked in
                selection = picked
                RecentFolders.note(picked)
                isPresented = false
            }
        }
    }

    private var title: String {
        if let mixedTitle { return mixedTitle }
        return store.folder(id: selection)?.name ?? "未归类"
    }
}

/// 可搜索的文件夹选择框：按名称和路径匹配（支持拼音），最近用过的排在前面，可以直接新建。
/// ↑↓ 移动，↩ 选择，Esc 关闭。
struct FolderPickerPopover: View {
    let selection: String?
    let onPick: (String?) -> Void

    @Environment(BookmarkStore.self) private var store
    @Environment(\.undoManager) private var undoManager
    @State private var query = ""
    /// 高亮的行（按行，不按文件夹：同一个文件夹可能同时出现在「最近使用」和「文件夹」里）。
    @State private var highlighted: String?
    @FocusState private var searchFocused: Bool

    enum Option: Hashable {
        case unfiled
        case folder(String)
        case create(String)
    }

    private struct Row: Identifiable {
        var option: Option
        var title: String
        var detail: String?
        var depth: Int
        /// 同一个文件夹可能同时出现在「最近使用」和「全部」里。
        var section: Int
        var id: String { "\(section)-\(option)" }
    }

    private struct RowGroup: Identifiable {
        var title: String?
        var rows: [Row]
        var id: String { title ?? "" }
    }

    var body: some View {
        let groups = makeGroups()
        let rows = groups.flatMap(\.rows)
        VStack(spacing: 0) {
            TextField("搜索文件夹", text: $query, prompt: Text("搜索文件夹"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.leading)
                .focused($searchFocused)
                .padding(10)
                .onKeyPress(.downArrow) { move(1, in: rows); return .handled }
                .onKeyPress(.upArrow) { move(-1, in: rows); return .handled }
                .onSubmit {
                    if let row = rows.first(where: { $0.id == highlighted }) ?? rows.first { choose(row.option) }
                }
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(groups) { group in
                            if let title = group.title {
                                Text(title)
                                    .font(AppFont.meta.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 12)
                                    .padding(.top, 8)
                                    .padding(.bottom, 2)
                            }
                            ForEach(group.rows) { row in
                                rowView(row)
                                    .id(row.id)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .onChange(of: highlighted) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
            .frame(height: 300)
        }
        .frame(width: 280)
        // 弹出框会继承检查器表单的样式（小号控件、右对齐），这里恢复成普通样式。
        .controlSize(.regular)
        .formStyle(.automatic)
        .onAppear {
            let current = selection.map(Option.folder) ?? .unfiled
            highlighted = rows.last(where: { $0.option == current })?.id
            searchFocused = true
        }
        .onChange(of: query) {
            highlighted = makeGroups().first?.rows.first?.id
        }
    }

    private func rowView(_ row: Row) -> some View {
        let isHighlighted = highlighted == row.id
        let isCurrent = row.option == (selection.map(Option.folder) ?? .unfiled)
        return Button {
            choose(row.option)
        } label: {
            HStack(spacing: 6) {
                rowIcon(row.option, highlighted: isHighlighted)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.title)
                        .lineLimit(1)
                    if let detail = row.detail {
                        Text(detail)
                            .font(AppFont.secondary)
                            .foregroundStyle(isHighlighted ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary))
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                Spacer(minLength: 4)
                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                }
            }
            .padding(.leading, 12 + CGFloat(row.depth) * 14)
            .padding(.trailing, 12)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(isHighlighted ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .background {
                if isHighlighted {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.accentColor)
                        .padding(.horizontal, 5)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { if $0 { highlighted = row.id } }
    }

    @ViewBuilder
    private func rowIcon(_ option: Option, highlighted: Bool) -> some View {
        switch option {
        case .unfiled:
            Image(systemName: "tray")
        case .folder(let id):
            if let folder = store.folder(id: id) {
                FolderIcon(folder: folder)
                    .foregroundStyle(highlighted ? AnyShapeStyle(.white) : AnyShapeStyle(.tint))
            }
        case .create:
            Image(systemName: "folder.badge.plus")
        }
    }

    private func makeGroups() -> [RowGroup] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            var groups: [RowGroup] = [RowGroup(title: nil, rows: [Row(option: .unfiled, title: "未归类", depth: 0, section: 0)])]
            let recents = RecentFolders.ids(in: store)
            if !recents.isEmpty, store.folders.count > 6 {
                groups.append(RowGroup(title: "最近使用", rows: recents.compactMap { id in
                    guard let folder = store.folder(id: id) else { return nil }
                    return Row(option: .folder(id), title: folder.name, detail: parentPath(of: id), depth: 0, section: 1)
                }))
            }
            let all = store.flattenedFolders().map { entry in
                Row(option: .folder(entry.folder.id), title: entry.folder.name, depth: entry.depth, section: 2)
            }
            if !all.isEmpty { groups.append(RowGroup(title: "文件夹", rows: all)) }
            return groups
        }

        let tokens = FuzzyMatcher.tokens(of: trimmed)
        var scored: [(row: Row, score: Double)] = []
        for entry in store.flattenedFolders() {
            let name = TextKeys(entry.folder.name)
            let path = TextKeys(store.folderPath(entry.folder.id))
            var total = 0.0
            var matched = true
            for token in tokens {
                guard let score = FuzzyMatcher.score(token: token, in: name) ?? FuzzyMatcher.score(token: token, in: path).map({ $0 * 0.6 }) else {
                    matched = false
                    break
                }
                total += score
            }
            if matched {
                scored.append((Row(option: .folder(entry.folder.id), title: entry.folder.name, detail: parentPath(of: entry.folder.id), depth: 0, section: 0), total))
            }
        }
        var rows = scored.sorted { $0.score > $1.score }.map(\.row)
        if tokens.allSatisfy({ FuzzyMatcher.score(token: $0, in: TextKeys("未归类")) != nil }) {
            rows.append(Row(option: .unfiled, title: "未归类", depth: 0, section: 0))
        }
        let exists = store.folders.contains { $0.name.compare(trimmed, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame }
        if !exists {
            rows.append(Row(option: .create(trimmed), title: "新建文件夹「\(trimmed)」", depth: 0, section: 0))
        }
        return [RowGroup(title: nil, rows: rows)]
    }

    private func parentPath(of id: String) -> String? {
        guard let parent = store.folder(id: id)?.parentID, store.folder(id: parent) != nil else { return nil }
        return store.folderPath(parent)
    }

    private func move(_ delta: Int, in rows: [Row]) {
        guard !rows.isEmpty else { return }
        let ids = rows.map(\.id)
        let current = highlighted.flatMap { ids.firstIndex(of: $0) } ?? (delta > 0 ? -1 : ids.count)
        highlighted = ids[min(max(current + delta, 0), ids.count - 1)]
    }

    private func choose(_ option: Option) {
        switch option {
        case .unfiled:
            onPick(nil)
        case .folder(let id):
            onPick(id)
        case .create(let name):
            let folder = store.addFolder(name: name, parentID: nil, undoManager: undoManager)
            onPick(folder.id)
        }
    }
}
