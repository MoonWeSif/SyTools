import AppKit
import Carbon.HIToolbox
import SwiftUI

/// 「Markdown 编辑」窗口：左边改原文，右边是真正的 PDF。
final class MarkdownEditorController: NSObject, NSWindowDelegate {
    static let identifier = NSUserInterfaceItemIdentifier("SyTools.MarkdownEditor")
    static let autosaveName = "SyTools.MarkdownEditor"

    private(set) lazy var model: MarkdownEditorModel = {
        isModelCreated = true
        return MarkdownEditorModel(root: AppPaths.supportDirectory.appendingPathComponent("MarkdownDrafts", isDirectory: true))
    }()
    private var isModelCreated = false
    private var window: NSWindow?
    private var isModelLoaded = false

    #if DEBUG
    var windowIfLoaded: NSWindow? { window }
    #endif

    /// 版式选项（设置同步用）：编辑器还没打开过时直接改存着的，不为这个去建编辑器。
    var options: DocumentOptions {
        get {
            isModelCreated ? model.options
                : UserDefaults.standard.data(forKey: MarkdownEditorModel.optionsKey).flatMap { try? JSONDecoder().decode(DocumentOptions.self, from: $0) } ?? DocumentOptions()
        }
        set {
            if isModelCreated {
                model.options = newValue
            } else if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: MarkdownEditorModel.optionsKey)
            }
        }
    }

    /// 打开窗口，接着改上次的草稿。
    func show() { present() }

    /// 带一段文字打开。
    func show(text: String, base: URL? = nil, sourceName: String? = nil) {
        model.open(text: text, base: base, sourceName: sourceName)
        present()
    }

    /// 把剪贴板里的文字带进去；剪贴板里没有文字就只打开窗口。
    func showWithClipboard() {
        if case let .text(text) = ClipboardContent.read(BookmarkActions.pasteboard) { show(text: text) } else { present() }
    }

    /// 编辑已有文件的一份副本，原文件不动。
    func show(file url: URL) {
        do {
            try model.open(file: url)
        } catch {
            model.notice = MakerNotice(kind: .warning, text: "读不了「\(url.lastPathComponent)」：\(error.localizedDescription)")
        }
        present()
    }

    /// 退出前把没存的草稿存好。
    func saveBeforeTermination() {
        if isModelLoaded { model.saveNow() }
    }

    private func present() {
        isModelLoaded = true
        let window = self.window ?? makeWindow()
        self.window = window
        let wasActive = model.isActive
        model.isActive = true
        AppServices.shared.windows.present(window)
        window.makeFirstResponder(model.textView)
        if !wasActive { model.scheduleRender(after: .zero) }
        // 还没有文字：先把网页引擎热好，第一次粘贴时不用多等一秒。
        if !wasActive, model.isEmpty { Task { await MarkdownRenderer.warmUp() } }
    }

    private func makeWindow() -> NSWindow {
        let hosting = NSHostingController(rootView: MarkdownEditorView(model: model, controller: self))
        hosting.sceneBridgingOptions = [.all]
        let window = ToolWindow(contentViewController: hosting)
        window.identifier = Self.identifier
        window.title = "Markdown 编辑"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.escapeRule = .leaveTextInputFirst
        // 查找栏开着：Esc 先关查找栏。
        window.handleEscape = { [weak self] in self?.model.textView.closeFindBar() ?? false }
        window.handleKeyEquivalent = { [weak self] in self?.handle($0) ?? false }
        window.setContentSize(NSSize(width: 1240, height: 780))
        window.delegate = self
        if !window.setFrameUsingName(Self.autosaveName) { window.center() }
        window.setFrameAutosaveName(Self.autosaveName)
        model.textView.actions.export = { [weak self] in self?.export() }
        model.textView.actions.chooseImages = { [weak self] in self?.chooseImages() }
        return window
    }

    /// 焦点不在编辑区时的快捷键：粘贴放进编辑区，⌘S 导出。
    private func handle(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command else { return false }
        switch Int(event.keyCode) {
        case kVK_ANSI_V:
            window?.makeFirstResponder(model.textView)
            model.textView.paste(nil)
        case kVK_ANSI_S: export()
        default: return false
        }
        return true
    }

    func export() { model.exportPDF(window: window) }
    func export(_ format: MarkdownEditorModel.ExportFormat) { model.export(format, window: window) }
    func chooseImages() { model.chooseImages(window: window) }
    func chooseImageFolder() { model.chooseImageFolder(window: window) }

    /// 点完格式栏里的菜单、弹出框，光标回到编辑区。
    func focusEditor() { window?.makeFirstResponder(model.textView) }

    func windowWillClose(_ notification: Notification) {
        model.saveNow()
        model.store.prune(keeping: model.draft.id)
        model.isActive = false
    }
}

// MARK: - 窗口内容

struct MarkdownEditorView: View {
    @Bindable var model: MarkdownEditorModel
    let controller: MarkdownEditorController

    var body: some View {
        VStack(spacing: 0) {
            // 两栏都写明撑满：分栏的宽度跟着内容走，内容变少时会被压窄（翻译窗口踩过）。
            HSplitView {
                if model.viewMode != .preview {
                    editor.frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
                }
                if model.viewMode != .editor {
                    preview.frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(minWidth: 760, minHeight: 480)
        .navigationTitle(model.isEmpty ? "Markdown 编辑" : model.title)
        .toolbar { toolbar }
    }

    // MARK: 工具栏

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) { DraftsMenu(model: model) }
        ToolbarItem(placement: .primaryAction) {
            Picker("显示", selection: $model.viewMode) {
                Image(systemName: "doc.plaintext").help("只看原文").tag(MarkdownEditorModel.ViewMode.editor)
                Image(systemName: "rectangle.split.2x1").help("原文和预览").tag(MarkdownEditorModel.ViewMode.both)
                Image(systemName: "doc.richtext").help("只看预览").tag(MarkdownEditorModel.ViewMode.preview)
            }
            .pickerStyle(.segmented)
        }
        if #available(macOS 26, *) { ToolbarSpacer(.fixed, placement: .primaryAction) }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button("导出 PDF…") { controller.export() }
                Button("拷贝 PDF") { model.copyPDF() }
                Divider()
                ForEach(MarkdownEditorModel.ExportFormat.allCases, id: \.self) { format in
                    Button(format.title) { controller.export(format) }
                }
            } label: {
                Label("导出 PDF", systemImage: "square.and.arrow.up").labelStyle(.titleAndIcon)
            } primaryAction: {
                controller.export()
            }
            .help("导出 PDF（⌘S）；按住或点箭头还能导出 Word、网页、Markdown 文件")
            .disabled(model.isEmpty)
        }
    }

    // MARK: 编辑

    private var editor: some View {
        VStack(spacing: 0) {
            MarkdownFormatBar(model: model, controller: controller)
            Divider()
            MarkdownTextHost(scrollView: model.scrollView)
                .background(Color(nsColor: .textBackgroundColor))
                .overlay(alignment: .topLeading) {
                    if model.text.isEmpty {
                        Text("在这里粘贴（⌘V）或输入 Markdown 文字，右边马上看到 PDF。\n图片可以直接粘贴或拖进来。")
                            .font(.system(size: 14))
                            .lineSpacing(5)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 20)
                            .padding(.top, 14)
                            .allowsHitTesting(false)
                    }
                }
        }
    }

    // MARK: 预览

    private var preview: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                PreviewSummary(document: model.preview, isUpdating: model.isRendering, makeShareCopy: model.shareCopy)
                    .layoutPriority(1)
                Spacer(minLength: 8)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) { previewOptions }.toggleStyle(.checkbox).fixedSize()
                    Menu("选项") { previewOptions }.fixedSize()
                }
            }
            .font(AppFont.secondary)
            .lineLimit(1)
            .padding(.horizontal, 14)
            .frame(height: 38)
            Divider()
            LivePDFView(document: model.preview, target: model.target)
                .overlay {
                    if model.preview == nil {
                        ContentUnavailableView {
                            Label(model.isEmpty ? "还没有内容" : "正在排版…", systemImage: "doc.richtext")
                        } description: {
                            if model.isEmpty { Text("左边有文字后，这里显示排好的 PDF。").font(AppFont.secondary) }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(nsColor: .underPageBackgroundColor))
                    }
                }
                .overlay(alignment: .top) {
                    if let error = model.renderError {
                        Label("没排好：\(error)", systemImage: "exclamationmark.triangle.fill")
                            .font(AppFont.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(.regularMaterial, in: Capsule())
                            .padding(.top, 10)
                    }
                }
        }
    }

    @ViewBuilder
    private var previewOptions: some View {
        Toggle("目录页", isOn: $model.options.pdfTableOfContents).help("开头加一页目录，带页码")
        Toggle("段首缩进", isOn: $model.options.pdfIndent).help("正文每段开头空两个字")
        Toggle("跟随光标", isOn: $model.followsCaret).help("光标移到哪里，预览滚到哪里")
    }

    // MARK: 底部

    private var footer: some View {
        HStack(spacing: 14) {
            Text("\(model.characterCount.formatted()) 字")
                .monospacedDigit()
            switch model.saveState {
            case .saved: Text(model.isEmpty ? "" : "草稿已保存在本机")
            case .saving: Text("正在保存…")
            case .failed: Label("草稿没存上，请先导出", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            if let name = model.draft.sourceName {
                Text("「\(name)」的副本，原文件不会改").lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 12)
            if let notice = model.notice {
                MakerNoticeView(notice: notice) { model.notice = nil }
            } else if !model.missingImages.isEmpty {
                missingImages
            }
        }
        .font(AppFont.secondary)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .frame(height: 32)
    }

    private var missingImages: some View {
        HStack(spacing: 6) {
            Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.orange)
            let names = model.missingImages.map { ($0 as NSString).lastPathComponent }
            Text("\(names.count) 张图片找不到：\(names.prefix(2).joined(separator: "、"))\(names.count > 2 ? "…" : "")")
                .lineLimit(1)
                .truncationMode(.middle)
                .help(model.missingImages.joined(separator: "\n"))
            Button("选择图片所在的文件夹…") { controller.chooseImageFolder() }.buttonStyle(.link)
        }
    }
}

/// 「最近的草稿」菜单。
private struct DraftsMenu: View {
    @Bindable var model: MarkdownEditorModel
    @State private var confirmsDeletion = false

    var body: some View {
        Menu {
            Button("新的空白草稿") { model.newDraft() }.disabled(model.isEmpty)
            let others = model.otherDrafts
            if !others.isEmpty {
                Section("最近的草稿") {
                    ForEach(others) { draft in
                        Button("\(String(draft.title.prefix(30)))　\(draft.updatedAt.formatted(.relative(presentation: .named)))") { model.open(draft) }
                    }
                }
                Divider()
                Menu("删除") {
                    ForEach(others) { draft in
                        Button(String(draft.title.prefix(30))) { model.delete(draft) }
                    }
                    Divider()
                    Button("删除全部其他草稿…", role: .destructive) { confirmsDeletion = true }
                }
            }
        } label: {
            Label("草稿", systemImage: "clock.arrow.circlepath")
        }
        .help("新的草稿，或者打开最近的草稿")
        .confirmationDialog("删除其他 \(model.otherDrafts.count) 份草稿？", isPresented: $confirmsDeletion) {
            Button("删除", role: .destructive) { model.deleteOtherDrafts() }
        } message: {
            Text("删掉后找不回来。正在编辑的这份会留着。")
        }
    }
}

// MARK: - 格式栏

struct MarkdownFormatBar: View {
    @Bindable var model: MarkdownEditorModel
    let controller: MarkdownEditorController
    #if DEBUG
    @State private var showsTablePicker = DebugPDFMaker.opensPopovers
    #else
    @State private var showsTablePicker = false
    #endif

    private typealias Format = MarkdownFormatting

    static let languages: [(String, String)] = [
        ("不指定", ""), ("Bash", "bash"), ("C", "c"), ("C++", "cpp"), ("CSS", "css"), ("Go", "go"), ("HTML", "html"), ("Java", "java"),
        ("JavaScript", "javascript"), ("JSON", "json"), ("Kotlin", "kotlin"), ("PHP", "php"), ("Python", "python"), ("Ruby", "ruby"),
        ("Rust", "rust"), ("SQL", "sql"), ("Swift", "swift"), ("TypeScript", "typescript"), ("YAML", "yaml"),
    ]
    static let alerts = [("注意", "NOTE"), ("提示", "TIP"), ("重要", "IMPORTANT"), ("警告", "WARNING"), ("小心", "CAUTION")]

    var body: some View {
        // 放得下就全摆出来；窗口窄时先把整块插入的收进「＋」菜单，再把列表收成一个菜单。
        ViewThatFits(in: .horizontal) {
            bar(.full)
            bar(.medium)
            bar(.narrow)
        }
        .padding(.horizontal, 10)
        .frame(height: 38)
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(model.viewMode == .preview)
    }

    private enum Width { case full, medium, narrow }

    private func bar(_ width: Width) -> some View {
        HStack(spacing: width == .narrow ? 0 : 2) {
            headingMenu.frame(width: width == .narrow ? 66 : 76, alignment: .leading)
            separator
            button("加粗（⌘B）", "bold", isOn: model.format.inline.contains(.bold)) { Format.toggle(.bold, in: $0, selection: $1) }
            button("斜体（⌘I）", "italic", isOn: model.format.inline.contains(.italic)) { Format.toggle(.italic, in: $0, selection: $1) }
            button("删除线（⇧⌘X）", "strikethrough", isOn: model.format.inline.contains(.strikethrough)) { Format.toggle(.strikethrough, in: $0, selection: $1) }
            button("行内代码（⌘E）", "chevron.left.forwardslash.chevron.right", isOn: model.format.inline.contains(.code)) { Format.toggle(.code, in: $0, selection: $1) }
            separator
            if width == .narrow {
                Menu {
                    Button("无序列表　⇧⌘8") { perform { Format.toggleList(.bullet, in: $0, selection: $1) } }
                    Button("有序列表　⇧⌘7") { perform { Format.toggleList(.ordered, in: $0, selection: $1) } }
                    Button("任务列表　⇧⌘9") { perform { Format.toggleList(.task, in: $0, selection: $1) } }
                    Button("引用　⇧⌘.") { perform { Format.toggleQuote(in: $0, selection: $1) } }
                } label: { Image(systemName: "list.bullet") }
                    .modifier(BarMenu(help: "列表和引用", isOn: model.format.list != nil || model.format.isQuote))
            } else {
                button("无序列表（⇧⌘8）", "list.bullet", isOn: model.format.list == .bullet) { Format.toggleList(.bullet, in: $0, selection: $1) }
                button("有序列表（⇧⌘7）", "list.number", isOn: model.format.list == .ordered) { Format.toggleList(.ordered, in: $0, selection: $1) }
                button("任务列表（⇧⌘9）", "checklist", isOn: model.format.list == .task) { Format.toggleList(.task, in: $0, selection: $1) }
                button("引用（⇧⌘.）", "text.quote", isOn: model.format.isQuote) { Format.toggleQuote(in: $0, selection: $1) }
            }
            separator
            action("链接（⌘K）", "link") { model.textView.insertLink() }
            action("图片…（也可以直接粘贴、拖进来）", "photo") { controller.chooseImages() }
            tableButton
            if width != .full {
                Menu {
                    codeMenuItems("代码块")
                    alertMenuItems("提示框")
                    Button("公式") { perform(Format.insertMath) }
                    Button("脚注") { perform(Format.insertFootnote) }
                    Button("分隔线") { perform(Format.insertRule) }
                    if width == .narrow {
                        Divider()
                        Button("查找和替换　⌥⌘F") { model.textView.find(.showReplaceInterface) }
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .fixedSize()
                .help("插入代码块、提示框、公式、脚注、分隔线")
                .padding(.horizontal, 5)
            } else {
                Menu { languageItems } label: { Image(systemName: "curlybraces") }
                    .modifier(BarMenu(help: "代码块", isOn: model.format.isInCodeBlock))
                Menu { alertItems } label: { Image(systemName: "exclamationmark.bubble") }
                    .modifier(BarMenu(help: "提示框"))
                action("公式", "function") { perform(Format.insertMath) }
                action("脚注", "textformat.superscript") { perform(Format.insertFootnote) }
                action("分隔线", "minus") { perform(Format.insertRule) }
            }
            if width != .narrow {
                separator
                action("查找和替换（⌘F，⌥⌘F）", "magnifyingglass") { model.textView.find(.showReplaceInterface) }
            }
        }
        .fixedSize()
    }

    private var headingMenu: some View {
        Menu {
            Button("正文　⌘0") { perform { Format.setHeading(0, in: $0, selection: $1) } }
            Divider()
            ForEach(1...4, id: \.self) { level in
                Button("\(level) 级标题　⌘\(level)") { perform { Format.setHeading(level, in: $0, selection: $1) } }
            }
        } label: {
            Text(model.format.heading > 0 ? "\(model.format.heading) 级标题" : "正文")
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .fixedSize()
        .help("标题级别")
    }

    private var tableButton: some View {
        BarButton(help: model.format.isInTable ? "表格：对齐竖线，或插入新表格" : "插入表格", symbol: "tablecells", isOn: model.format.isInTable) { showsTablePicker = true }
            .popover(isPresented: $showsTablePicker, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    if model.format.isInTable {
                        Button("对齐当前表格的竖线") {
                            showsTablePicker = false
                            controller.focusEditor()
                            model.textView.alignTable()
                        }
                        Divider()
                    }
                    TableSizePicker { rows, columns in
                        showsTablePicker = false
                        perform { Format.insertTable(rows: rows, columns: columns, in: $0, selection: $1) }
                    }
                }
                .padding(14)
            }
    }

    private var languageItems: some View {
        ForEach(Self.languages, id: \.1) { name, id in
            Button(name) { perform { Format.insertCodeBlock(in: $0, selection: $1, language: id) } }
        }
    }

    private var alertItems: some View {
        ForEach(Self.alerts, id: \.1) { name, kind in
            Button(name) { perform { Format.insertAlert(kind, in: $0, selection: $1) } }
        }
    }

    private func codeMenuItems(_ title: String) -> some View { Menu(title) { languageItems } }
    private func alertMenuItems(_ title: String) -> some View { Menu(title) { alertItems } }

    private var separator: some View { Divider().frame(height: 16).padding(.horizontal, 4) }

    private func perform(_ operation: @escaping (String, NSRange) -> TextEdit?) {
        controller.focusEditor()
        model.textView.perform(operation)
    }

    private func button(_ help: String, _ symbol: String, isOn: Bool, _ operation: @escaping (String, NSRange) -> TextEdit?) -> some View {
        BarButton(help: help, symbol: symbol, isOn: isOn) { perform(operation) }
    }

    private func action(_ help: String, _ symbol: String, _ run: @escaping () -> Void) -> some View {
        BarButton(help: help, symbol: symbol, isOn: false, action: run)
    }
}

/// 格式栏、图片工具栏上的一个图标按钮。
struct BarButton: View {
    let help: String
    let symbol: String
    var isOn = false
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isOn ? Color.accentColor : Color.primary.opacity(isEnabled ? 0.8 : 0.3))
                .frame(width: 27, height: 25)
                .background(isOn ? Color.accentColor.opacity(0.16) : Color.primary.opacity(isHovering && isEnabled ? 0.08 : 0),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

private struct BarMenu: ViewModifier {
    let help: String
    var isOn = false

    func body(content: Content) -> some View {
        content
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .font(.system(size: 13, weight: .medium))
            .tint(isOn ? Color.accentColor : Color.primary)
            .fixedSize()
            .padding(.horizontal, 3)
            .help(help)
            .accessibilityLabel(help)
    }
}

/// 选表格大小：鼠标划过几行几列就是几行几列。
private struct TableSizePicker: View {
    let choose: (_ rows: Int, _ columns: Int) -> Void
    @State private var rows = 3
    @State private var columns = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(rows) 行 × \(columns) 列").font(AppFont.body).monospacedDigit()
            Grid(horizontalSpacing: 3, verticalSpacing: 3) {
                ForEach(1...8, id: \.self) { row in
                    GridRow {
                        ForEach(1...8, id: \.self) { column in
                            let isOn = row <= rows && column <= columns
                            RoundedRectangle(cornerRadius: 3)
                                .fill(isOn ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.07))
                                .strokeBorder(isOn ? Color.accentColor : Color.primary.opacity(0.15))
                                .frame(width: 20, height: 18)
                                .onHover { if $0 { rows = row; columns = column } }
                                .onTapGesture { choose(row, column) }
                        }
                    }
                }
            }
            Text("第一行是标题行").font(AppFont.secondary).foregroundStyle(.secondary)
        }
    }
}
