import AppKit
import Carbon.HIToolbox
import SwiftUI
import UniformTypeIdentifiers

/// 「图片转 PDF」窗口：左边管理图片，右边是真正的 PDF。
final class ImagePDFController: NSObject, NSWindowDelegate {
    static let identifier = NSUserInterfaceItemIdentifier("SyTools.ImagePDF")
    static let autosaveName = "SyTools.ImagePDF"

    private(set) lazy var model: ImagePDFModel = {
        isModelCreated = true
        return ImagePDFModel()
    }()
    private var isModelCreated = false
    private var window: NSWindow?

    #if DEBUG
    var windowIfLoaded: NSWindow? { window }
    #endif

    /// 版式（设置同步用）：窗口还没打开过时直接改存着的。
    var settings: ImagePDFSettings {
        get {
            isModelCreated ? model.settings
                : UserDefaults.standard.data(forKey: ImagePDFModel.settingsKey).flatMap { try? JSONDecoder().decode(ImagePDFSettings.self, from: $0) } ?? ImagePDFSettings()
        }
        set {
            if isModelCreated {
                model.settings = newValue
            } else if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: ImagePDFModel.settingsKey)
            }
        }
    }

    func show(_ urls: [URL] = []) {
        if !urls.isEmpty { model.add(urls) }
        present()
    }

    func show(pasted images: [ClipboardContent.Image]) {
        model.add(images)
        present()
    }

    /// 把剪贴板里的图片带进去；没有图片就只打开窗口。
    func showWithClipboard() {
        switch ClipboardContent.read(BookmarkActions.pasteboard) {
        case let .images(images): show(pasted: images)
        case let .files(urls): show(urls.filter { InputClassifier.category(of: $0) == .image })
        case .text, .empty: present()
        }
    }

    private func present() {
        let window = self.window ?? makeWindow()
        self.window = window
        let wasActive = model.isActive
        model.isActive = true
        AppServices.shared.windows.present(window)
        if !wasActive { model.scheduleRender() }
    }

    private func makeWindow() -> NSWindow {
        let hosting = NSHostingController(rootView: ImagePDFView(model: model, controller: self))
        hosting.sceneBridgingOptions = [.all]
        let window = ToolWindow(contentViewController: hosting)
        window.identifier = Self.identifier
        window.title = "图片转 PDF"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.escapeRule = .closeImmediately
        window.handleKeyEquivalent = { [weak self] in self?.handle($0) ?? false }
        window.setContentSize(NSSize(width: 1180, height: 760))
        window.delegate = self
        if !window.setFrameUsingName(Self.autosaveName) { window.center() }
        window.setFrameAutosaveName(Self.autosaveName)
        return window
    }

    func handle(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch (flags, Int(event.keyCode)) {
        case (.command, kVK_ANSI_V): model.paste(from: BookmarkActions.pasteboard)
        case (.command, kVK_ANSI_A): model.selectAll()
        case (.command, kVK_ANSI_D): model.duplicateSelection()
        case (.command, kVK_ANSI_O): chooseFiles()
        case (.command, kVK_ANSI_S): export()
        case (.command, kVK_ANSI_L): model.rotate(clockwise: false)
        case (.command, kVK_ANSI_R): model.rotate(clockwise: true)
        case (.command, kVK_ANSI_Z): model.undoManager.undo()
        case ([.command, .shift], kVK_ANSI_Z): model.undoManager.redo()
        case ([.command, .option], kVK_LeftArrow): model.moveSelection(by: -1)
        case ([.command, .option], kVK_RightArrow): model.moveSelection(by: 1)
        case (.command, kVK_Delete): model.removeSelection()
        default: return false
        }
        return true
    }

    func export() { model.exportPDF(window: window) }

    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [.image, .folder]
        panel.message = "选择图片，或者装着图片的文件夹"
        panel.prompt = "添加"
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            if response == .OK { self?.model.add(panel.urls) }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: handler) } else { handler(panel.runModal()) }
    }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { model.undoManager }
    func windowWillClose(_ notification: Notification) { model.isActive = false }
}

// MARK: - 窗口内容

struct ImagePDFView: View {
    @Bindable var model: ImagePDFModel
    let controller: ImagePDFController
    @State private var isDropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            HSplitView {
                images.frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
                if model.showsPreview {
                    preview.frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(minWidth: 760, minHeight: 480)
        .navigationTitle("图片转 PDF")
        .toolbar { toolbar }
        .sheet(item: $model.cropping) { image in
            ImageCropView(image: image) { model.finishCropping(image.id, crop: $0) } cancel: { model.cropping = nil }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button { controller.chooseFiles() } label: { Label("添加图片", systemImage: "plus") }.help("选择图片或文件夹（⌘O）；也可以直接粘贴、拖进来")
            Button { model.showsPreview.toggle() } label: { Label(model.showsPreview ? "隐藏预览" : "显示预览", systemImage: "sidebar.trailing") }
                .help(model.showsPreview ? "隐藏右边的预览" : "显示右边的预览")
        }
        if #available(macOS 26, *) { ToolbarSpacer(.fixed, placement: .primaryAction) }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button("导出 PDF…") { controller.export() }
                Button("拷贝 PDF") { model.copyPDF() }
                Divider()
                Button("转成图片格式…") { model.convertToImages(model.images) }
            } label: {
                Label("导出 PDF", systemImage: "square.and.arrow.up").labelStyle(.titleAndIcon)
            } primaryAction: {
                controller.export()
            }
            .help("导出 PDF（⌘S）；点箭头可以改成转图片格式")
            .disabled(model.images.isEmpty)
        }
    }

    // MARK: 图片

    private var images: some View {
        VStack(spacing: 0) {
            editBar
            Divider()
            if model.images.isEmpty { emptyState } else { ImageGridView(model: model) }
        }
    }

    private var editBar: some View {
        HStack(spacing: 2) {
            Group {
                BarButton(help: "向左转（⌘L）", symbol: "rotate.left") { model.rotate(clockwise: false) }
                BarButton(help: "向右转（⌘R）", symbol: "rotate.right") { model.rotate(clockwise: true) }
                BarButton(help: "左右翻转", symbol: "arrow.trianglehead.left.and.right.righttriangle.left.righttriangle.right") { model.flip() }
                BarButton(help: "裁剪（双击图片，或回车）", symbol: "crop") { model.beginCropping() }
                Menu {
                    ForEach(ImageEdit.Filter.allCases, id: \.self) { filter in
                        Toggle(filter == .document ? "文稿增强（拍的纸质文件更清楚）" : filter.title,
                               isOn: Binding(get: { model.commonFilter == filter }, set: { _ in model.setFilter(filter) }))
                    }
                } label: { Image(systemName: "camera.filters") }
                    .modifier(ImageBarMenu(help: "颜色：原色、灰度、文稿增强"))
                divider
                BarButton(help: "往前移（⌥⌘←）", symbol: "arrow.left") { model.moveSelection(by: -1) }
                BarButton(help: "往后移（⌥⌘→）", symbol: "arrow.right") { model.moveSelection(by: 1) }
            }
            .disabled(model.selection.isEmpty)
            Menu {
                Button("按文件名") { model.sort(.name) }
                Button("按拍摄时间") { model.sort(.date) }
                Button("倒过来") { model.sort(.reversed) }
            } label: { Image(systemName: "arrow.up.arrow.down") }
                .modifier(ImageBarMenu(help: "排序"))
                .disabled(model.images.count < 2)
            divider
            BarButton(help: "删除选中的（⌫，不会删除原文件）", symbol: "trash") { model.removeSelection() }.disabled(model.selection.isEmpty)
            Spacer(minLength: 8)
            if !model.images.isEmpty {
                Text(model.selection.isEmpty ? "共 \(model.images.count) 张" : "选中 \(model.selection.count) / \(model.images.count) 张")
                    .font(AppFont.secondary)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 38)
    }

    private var divider: some View { Divider().frame(height: 16).padding(.horizontal, 5) }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)
            Text("粘贴或拖入图片")
                .font(.title3.weight(.semibold))
            Text("截图后按 ⌘V 就能加进来，可以连续粘贴。\n也可以拖图片文件或整个文件夹。原文件不会被修改。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button("粘贴图片") { model.paste(from: BookmarkActions.pasteboard) }
                Button("选择图片…") { controller.chooseFiles() }
            }
            .controlSize(.large)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            model.add(files)
            return !files.isEmpty
        } isTargeted: { isDropTargeted = $0 }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: 预览和版式

    private var preview: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                PreviewSummary(document: model.preview, isUpdating: model.isRendering, makeShareCopy: model.shareCopy)
                    .layoutPriority(1)
                Spacer(minLength: 8)
                layoutMenu
            }
            .padding(.horizontal, 14)
            .frame(height: 38)
            Divider()
            LivePDFView(document: model.preview, target: model.target)
                .overlay {
                    if model.preview == nil {
                        ContentUnavailableView {
                            Label(model.images.isEmpty ? "还没有图片" : "正在生成…", systemImage: "doc.richtext")
                        } description: {
                            if model.images.isEmpty { Text("加进图片后，这里显示排好的 PDF。").font(AppFont.secondary) }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(nsColor: .underPageBackgroundColor))
                    }
                }
                .overlay(alignment: .top) {
                    if let error = model.renderError {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(AppFont.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(.regularMaterial, in: Capsule())
                            .padding(.top, 10)
                    }
                }
        }
    }

    /// 版式：弹出一块面板，改了右边马上变。
    private var layoutMenu: some View {
        LayoutButton(settings: $model.settings)
    }

    private var footer: some View {
        HStack(spacing: 14) {
            Text(model.images.isEmpty ? "⌘V 粘贴图片" : "拖动图片调整顺序；关窗后图片还在，退出 SyTools 后清空")
            Spacer(minLength: 12)
            if let notice = model.notice { MakerNoticeView(notice: notice) { model.notice = nil } }
        }
        .font(AppFont.secondary)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 14)
        .frame(height: 32)
    }
}

private struct ImageBarMenu: ViewModifier {
    let help: String

    func body(content: Content) -> some View {
        content
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .font(.system(size: 13, weight: .medium))
            .tint(.primary)
            .fixedSize()
            .padding(.horizontal, 3)
            .help(help)
            .accessibilityLabel(help)
    }
}

private struct LayoutButton: View {
    @Binding var settings: ImagePDFSettings
    #if DEBUG
    @State private var isShown = DebugPDFMaker.opensPopovers
    #else
    @State private var isShown = false
    #endif

    var body: some View {
        Button { isShown.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: "slider.horizontal.3")
                Text(summary).lineLimit(1)
            }
        }
        .controlSize(.small)
        .help("纸张、边距、每页几张、画质")
        .popover(isPresented: $isShown, arrowEdge: .bottom) { ImagePDFSettingsForm(settings: $settings) }
    }

    private var summary: String {
        var parts = [settings.paper.title]
        if settings.paper != .image, settings.perPage > 1 { parts.append("每页 \(settings.perPage) 张") }
        parts.append(settings.margin.title)
        parts.append(settings.quality.title)
        return parts.joined(separator: " · ")
    }
}

struct ImagePDFSettingsForm: View {
    @Binding var settings: ImagePDFSettings

    var body: some View {
        let hasPaper = settings.paper != .image
        Form {
            Picker("纸张", selection: $settings.paper) { ForEach(ImagePDFSettings.Paper.allCases, id: \.self) { Text($0.title).tag($0) } }
            Picker("方向", selection: $settings.orientation) { ForEach(ImagePDFSettings.Orientation.allCases, id: \.self) { Text($0.title).tag($0) } }.disabled(!hasPaper)
            Picker("边距", selection: $settings.margin) { ForEach(ImagePDFSettings.Margin.allCases, id: \.self) { Text($0.title).tag($0) } }
            Picker("每页", selection: $settings.perPage) { ForEach(ImagePDFSettings.perPageChoices, id: \.self) { Text("\($0) 张").tag($0) } }.disabled(!hasPaper)
            Picker("图片", selection: $settings.fills) {
                Text("完整显示").tag(false)
                Text("铺满（裁掉超出的）").tag(true)
            }
            .disabled(!hasPaper)
            Picker("画质", selection: $settings.quality) {
                Text("原画质").tag(ImagePDFSettings.Quality.original)
                Text("标准（200 DPI）").tag(ImagePDFSettings.Quality.standard)
                Text("小文件（120 DPI）").tag(ImagePDFSettings.Quality.small)
            }
            Toggle("长截图自动分成几页", isOn: $settings.splitsTall).disabled(!hasPaper || settings.perPage > 1)
            Toggle("页码", isOn: $settings.pageNumbers)
        }
        .formStyle(.columns)
        .font(AppFont.body)
        .padding(18)
        .frame(width: 300)
    }
}
