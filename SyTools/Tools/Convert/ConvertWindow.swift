import AppKit
import Carbon.HIToolbox
import SwiftUI
import UniformTypeIdentifiers

/// 格式转换窗口：普通窗口，⌘Tab 可切换，点 Dock 能回到它，Esc 关窗。
final class ConvertWindowController: NSObject, NSWindowDelegate {
    static let identifier = NSUserInterfaceItemIdentifier("SyTools.Convert")
    /// 加了预览栏后默认窗口变大，换个名字，不沿用以前存下的小尺寸。
    static let autosaveName = "SyTools.Convert.2"

    let model = ConvertModel()
    /// 预览效果（临时文件，关窗时清掉）。
    let previewStore = ConvertPreviewStore()
    /// 空格键的快速查看。
    let quickLook = ConvertQuickLook()
    private var window: NSWindow?

    override init() {
        super.init()
        Task.detached(priority: .background) { ConvertPreviewStore.removeLeftovers() }
        model.onBatchFinished = { [weak self] outputs, failed, format in
            guard let self else { return }
            // 窗口不在前台（或者是启动器里的快捷转换）：发一条通知。
            if self.window?.isKeyWindow != true {
                ConvertNotifier.shared.notify(outputs: outputs, failed: failed, format: format)
            }
        }
    }

    var isVisible: Bool { window?.isVisible == true }

    #if DEBUG
    var windowIfLoaded: NSWindow? { window }
    #endif

    /// 打开窗口；带文件时加进列表。
    func show(_ urls: [URL] = []) {
        if !urls.isEmpty { model.add(urls) }
        let window = self.window ?? makeWindow()
        self.window = window
        AppServices.shared.windows.present(window)
    }

    /// ⌘O：选文件。
    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.message = "选择要转换的文件（图片、视频、音频、文档）"
        panel.prompt = "添加"
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            if response == .OK { self?.model.add(panel.urls) }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: handler) } else { handler(panel.runModal()) }
    }

    /// ⌘V：文件和截图都加进列表，再选转成什么；文字在 Markdown 编辑里打开。
    func paste(from pasteboard: NSPasteboard) {
        switch ClipboardContent.read(pasteboard) {
        case let .files(urls): model.add(urls)
        case let .text(text): AppServices.shared.markdownEditor.show(text: text)
        case let .images(images): model.add(images)
        case .empty: model.notice = "剪贴板里没有能转换的内容。"
        }
    }

    /// 「粘贴图片」按钮、启动器的「把剪贴板里的图片转格式…」：只要图片。
    func showWithClipboardImages() {
        switch ClipboardContent.read(BookmarkActions.pasteboard) {
        case let .files(urls): model.add(urls)
        case let .images(images): model.add(images)
        case .text: model.notice = "剪贴板里是文字，不是图片。"
        case .empty: model.notice = "剪贴板里没有图片。"
        }
        show()
    }

    /// 从「图片转 PDF」带图片过来转成图片格式。
    func show(processed images: [ConvertModel.Processed]) {
        model.add(processed: images)
        show()
    }

    /// 图片组转 PDF 时「排序和版式…」：把这组图片带到图片转 PDF 窗口。
    func arrangeImages(_ items: [ConvertItem]) { AppServices.shared.imagePDF.show(items.map(\.source)) }

    /// 保存到：选文件夹。
    func chooseOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "保存到这里"
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            if response == .OK, let url = panel.url { self?.model.outputFolder = url }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: handler) } else { handler(panel.runModal()) }
    }

    private func makeWindow() -> NSWindow {
        let hosting = NSHostingController(rootView: ConvertWindowView(model: model, controller: self))
        hosting.sceneBridgingOptions = [.all]
        let window = ToolWindow(contentViewController: hosting)
        window.identifier = Self.identifier
        window.title = "格式转换"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.escapeRule = .leaveTextInputFirst
        window.handleKeyEquivalent = { [weak self] event in
            guard event.keyCode == UInt16(kVK_ANSI_V), event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command else { return false }
            self?.paste(from: BookmarkActions.pasteboard)
            return true
        }
        window.setContentSize(NSSize(width: 1240, height: 760))
        window.delegate = self
        if !window.setFrameUsingName(Self.autosaveName) { window.center() }
        window.setFrameAutosaveName(Self.autosaveName)
        // 快速查看面板顺着响应链找提供内容的对象：接在窗口后面。
        quickLook.nextResponder = window.nextResponder
        window.nextResponder = quickLook
        return window
    }

    func windowWillClose(_ notification: Notification) {
        quickLook.close()
        previewStore.clear()
    }
}

// MARK: - 窗口内容

struct ConvertWindowView: View {
    @Bindable var model: ConvertModel
    let controller: ConvertWindowController
    @State private var isDropTargeted = false
    #if DEBUG
    @State private var previewSide: ConvertPreviewSide = DebugConvertPreview.side
    #else
    @State private var previewSide: ConvertPreviewSide = .output
    #endif
    @AppStorage("convert.showsPreview") private var showsPreview = true

    var body: some View {
        VStack(spacing: 0) {
            if model.items.isEmpty {
                emptyState
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let notice = model.notice {
                            Label(notice, systemImage: "info.circle")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(model.groups, id: \.category) { group in
                            GroupCard(category: group.category, items: group.items, model: model, arrangeImages: controller.arrangeImages)
                        }
                    }
                    .padding(18)
                }
            }
            Divider()
            footer
        }
        .frame(minWidth: 600, minHeight: 480)
        .navigationTitle("格式转换")
        .inspector(isPresented: $showsPreview) {
            ConvertPreviewPane(model: model, store: controller.previewStore, side: $previewSide)
                .inspectorColumnWidth(min: 320, ideal: 480, max: 900)
        }
        .onChange(of: quickLookURLs) { _, urls in controller.quickLook.update(urls) }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { controller.chooseFiles() } label: { Label("添加文件", systemImage: "plus") }
                    .help("添加文件（⌘O）")
                    .keyboardShortcut("o", modifiers: .command)
            }
            ToolbarItem(placement: .primaryAction) {
                Button { model.clearAll() } label: { Label("全部清空", systemImage: "trash") }
                    .help("清空列表（不会删除任何文件）")
                    .disabled(model.items.isEmpty)
            }
            ToolbarItem(placement: .primaryAction) {
                Button { controller.quickLook.toggle(quickLookURLs) } label: { Label("快速查看", systemImage: "eye") }
                    .help("用「快速查看」放大看当前预览（空格）")
                    .keyboardShortcut(.space, modifiers: [])
                    .disabled(quickLookURLs.isEmpty)
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showsPreview.toggle() } label: { Label(showsPreview ? "隐藏预览" : "显示预览", systemImage: "sidebar.trailing") }
                    .help(showsPreview ? "隐藏右边的预览栏" : "显示右边的预览栏")
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            !model.add(urls.filter(\.isFileURL)).isEmpty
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

    /// 空格键快速查看的内容：预览栏当前那一边（PDF 拆成的图片文件夹就是里面每一张）。
    private var quickLookURLs: [URL] {
        guard let item = model.selectedItem else { return [] }
        let url: URL?
        switch previewSide {
        case .source:
            url = item.source
        case .output:
            switch model.previewPlan(for: item) {
            case let .saved(saved, _): url = saved
            case let .draft(key):
                if case let .ready(ready, _)? = controller.previewStore.draft(for: key) { url = ready } else { url = nil }
            default: url = nil
            }
        }
        guard let url else { return [] }
        return PreviewFileInfo.isDirectory(url) ? PreviewFileInfo.pages(in: url) : [url]
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "arrow.triangle.2.circlepath.doc.on.clipboard")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)
            Text("把文件拖到这里，或按 ⌘V 粘贴")
                .font(.title3.weight(.semibold))
            Text("图片、视频、音频、文档都行，可以混在一起；截图也能直接粘贴。\n原文件不会被修改，转好的文件默认放在原文件旁边，截图放在「下载」。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let notice = model.notice {
                Label(notice, systemImage: "info.circle")
                    .font(.callout)
            }
            Button("选择文件…") { controller.chooseFiles() }
                .controlSize(.large)
            HStack(spacing: 10) {
                Button("粘贴 Markdown 文字") { AppServices.shared.markdownEditor.showWithClipboard() }
                    .help("把剪贴板里的文字带到 Markdown 编辑窗口，改好再转成 PDF")
                Button("粘贴图片") { controller.showWithClipboardImages() }
                    .help("把剪贴板里的图片加进来，再选转成 JPEG、PNG、PDF……")
            }
            ToolsHint(tools: model.tools)
                .padding(.top, 8)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Text("保存到")
                .foregroundStyle(.secondary)
            Menu(model.outputFolder.map { "「\($0.lastPathComponent)」" } ?? model.defaultFolderTitle) {
                Button("原文件旁边（截图放「下载」）") { model.outputFolder = nil }
                Button("选择文件夹…") { controller.chooseOutputFolder() }
                if let folder = model.outputFolder {
                    Divider()
                    Button("在访达中打开「\(folder.lastPathComponent)」") { NSWorkspace.shared.open(folder) }
                }
            }
            .fixedSize()
            Spacer()
            if let summary = model.summary {
                Text(summary)
                    .foregroundStyle(.secondary)
            }
            if model.items.contains(where: { $0.state.isFinished }) {
                Button("清除已完成") { model.clearFinished() }
            }
            if model.isRunning {
                Button("全部停止") { model.cancelAll() }
                    .keyboardShortcut(.cancelAction)
            } else {
                Button("开始转换（\(model.pendingCount) 个）") { model.start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.pendingCount == 0)
            }
        }
        .controlSize(.large)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }
}

/// 外部工具的提示：装了哪些、没装的能补上什么。
private struct ToolsHint: View {
    let tools: ToolAvailability

    var body: some View {
        let missing = ExternalTool.allCases.filter { !tools.has($0) }
        VStack(spacing: 4) {
            let installed = ExternalTool.allCases.filter { tools.has($0) }
            if !installed.isEmpty {
                Text("已启用：" + installed.map { "\($0.title) \(tools.versions[$0] ?? "")" }.joined(separator: "、"))
            }
            ForEach(missing, id: \.self) { tool in
                Text("没装 \(tool.title)：装了可以多出 \(tool.unlocks)（\(tool.installHint)）")
            }
        }
        .font(AppFont.secondary)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
    }
}

// MARK: - 一组

private struct GroupCard: View {
    let category: ConvertCategory
    let items: [ConvertItem]
    @Bindable var model: ConvertModel
    let arrangeImages: ([ConvertItem]) -> Void
    #if DEBUG
    @State private var showsMore = DebugConvertPreview.expandOptions
    #else
    @State private var showsMore = false
    #endif

    private var format: OutputFormat { model.formats[category] ?? OutputFormat.defaultFormat(for: category) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: category.symbol)
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                Text("\(category.title)（\(items.count)）")
                    .font(AppFont.sectionTitle)
                Spacer()
                Text("转成")
                    .foregroundStyle(.secondary)
                formatMenu
                inlineOptions
            }
            ExpandableOptionsRow(isExpanded: $showsMore) {
                moreOptions
            }
            VStack(spacing: 2) {
                ForEach(items) { item in
                    FileRow(item: item, model: model)
                }
            }
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var formatMenu: some View {
        Menu(format.title) {
            ForEach(OutputFormat.choices(for: category)) { choice in
                let available = model.tools.isAvailable(choice)
                Button {
                    model.formats[category] = choice
                } label: {
                    Text(label(for: choice, available: available))
                }
                .disabled(!available)
                if category == .video, choice == .animatedGIF { Divider() }
            }
        }
        .fixedSize()
        .disabled(model.isRunning)
    }

    private func label(for format: OutputFormat, available: Bool) -> String {
        var text = format.category == .audio && category == .video ? "提取声音：\(format.title)" : format.title
        if !available, let tool = format.requiredTool { text += "（需要 \(tool.title)）" } else if let note = format.note { text += "（\(note)）" }
        return text
    }

    /// 常用选项：放在组标题右边。
    @ViewBuilder
    private var inlineOptions: some View {
        switch category {
        case .image:
            if format == .imagePDF {
                Button("排序和版式…") { arrangeImages(items) }
                    .help("在「图片转 PDF」里调顺序、裁剪、选纸张和边距")
            }
            if [OutputFormat.jpeg, .heic, .avif, .webp, .keepImage].contains(format) {
                HStack(spacing: 6) {
                    Text("画质").foregroundStyle(.secondary).fixedSize()
                    Slider(value: Binding(get: { Double(model.options.image.quality) }, set: { model.options.image.quality = Int($0) }), in: 10...100, step: 5)
                        .frame(width: 110)
                    Text("\(model.options.image.quality)")
                        .monospacedDigit()
                        .frame(width: 26, alignment: .trailing)
                }
            }
            Menu(model.options.image.resize.title) {
                ForEach(ImageResize.presets, id: \.self) { preset in
                    Button(preset.title) { model.options.image.resize = preset }
                }
            }
            .fixedSize()
        case .video where format.category == .video:
            if format == .animatedGIF {
                Menu("\(model.options.video.gifFPS) 帧/秒") {
                    ForEach([10, 15, 24], id: \.self) { fps in Button("\(fps) 帧/秒") { model.options.video.gifFPS = fps } }
                }
                .fixedSize()
                Menu(model.options.video.gifWidth > 0 ? "宽 \(model.options.video.gifWidth)" : "原始宽度") {
                    ForEach([320, 480, 640, 0], id: \.self) { width in
                        Button(width > 0 ? "宽 \(width) 像素" : "原始宽度") { model.options.video.gifWidth = width }
                    }
                }
                .fixedSize()
            } else {
                Menu(model.options.video.resolution.title) {
                    ForEach(VideoResolution.allCases, id: \.self) { resolution in
                        Button(resolution.title) { model.options.video.resolution = resolution }
                    }
                }
                .fixedSize()
                if format != .movProRes {
                    Picker("压缩", selection: $model.options.video.compression) {
                        ForEach(VideoCompression.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
            }
        case .audio, .video:
            if [OutputFormat.m4aAAC, .mp3, .opus].contains(format) {
                Menu("\(model.options.audio.bitrate) kbps") {
                    ForEach([128, 192, 256, 320], id: \.self) { rate in Button("\(rate) kbps") { model.options.audio.bitrate = rate } }
                }
                .fixedSize()
            }
        case .document:
            if items.contains(where: { InputClassifier.isPDF($0.source) }) {
                Menu("PDF 每页：\(model.options.document.pageImageFormat.uppercased()) \(model.options.document.pageDPI) DPI") {
                    ForEach(["png", "jpeg"], id: \.self) { kind in
                        ForEach([150, 300], id: \.self) { dpi in
                            Button("\(kind.uppercased())，\(dpi) DPI") {
                                model.options.document.pageImageFormat = kind
                                model.options.document.pageDPI = dpi
                            }
                        }
                    }
                }
                .fixedSize()
            }
        }
    }

    /// 更多选项：收起来，点「更多选项」整行展开。
    @ViewBuilder
    private var moreOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch category {
            case .image:
                Picker("元数据", selection: $model.options.image.metadata) {
                    ForEach(MetadataPolicy.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .fixedSize()
                Toggle("转成 sRGB 色彩（网页、手机上颜色更一致）", isOn: $model.options.image.convertToSRGB)
                HStack {
                    Text("转成 JPEG、BMP 时透明的地方填成")
                    ColorPicker("", selection: backgroundColor, supportsOpacity: false)
                        .labelsHidden()
                }
                if format == .imagePDF {
                    Toggle("所有图片合成一个 PDF（按列表顺序，每张一页，页面跟图片一样大）", isOn: $model.options.image.mergeIntoPDF)
                }
                Text("像素会按照片的方向转正；GIF、动态 HEIC 转成别的格式时只取第一帧。")
                    .font(AppFont.secondary)
                    .foregroundStyle(.secondary)
            case .video where format.category == .video:
                Toggle("去掉声音", isOn: $model.options.video.removeAudio)
                Toggle("去掉位置信息", isOn: $model.options.video.removeLocation)
                if format == .animatedGIF {
                    Picker("GIF 只转前", selection: $model.options.video.gifMaxSeconds) {
                        ForEach([5, 10, 30, 0], id: \.self) { Text($0 > 0 ? "\($0) 秒" : "整段").tag($0) }
                    }
                    .fixedSize()
                }
                Text("HDR 视频（iPhone 拍的）按系统的方式转换以保留正确的颜色，「压缩」只影响分辨率。")
                    .font(AppFont.secondary)
                    .foregroundStyle(.secondary)
            case .audio, .video:
                Picker("采样率", selection: $model.options.audio.sampleRate) {
                    Text("保持原来的").tag(0)
                    Text("44.1 kHz").tag(44_100)
                    Text("48 kHz").tag(48_000)
                }
                .fixedSize()
                Toggle("转成单声道", isOn: $model.options.audio.mono)
            case .document:
                let hasOffice = items.contains { InputClassifier.isStructured($0.source) }
                let hasMarkdown = items.contains { InputClassifier.isMarkdown($0.source) }
                let keepsFonts = model.options.document.pdfKeepsFonts && format == .docPDF && !hasMarkdown
                if hasOffice, format == .docPDF {
                    Toggle("Word 转 PDF：保留文档自己的字体字号（图片、编号、脚注可能会丢）", isOn: $model.options.document.pdfKeepsFonts)
                }
                if hasOffice || hasMarkdown, [OutputFormat.docPDF, .html].contains(format) {
                    if format == .docPDF {
                        Toggle("开头加目录页（带页码）", isOn: $model.options.document.pdfTableOfContents)
                            .disabled(keepsFonts)
                    }
                    Toggle("正文段首缩进两字", isOn: $model.options.document.pdfIndent)
                        .disabled(keepsFonts)
                }
                Text("Markdown、Word 转 PDF 和网页用内置的版式重新排（A4、页码、书签目录），预览里看到的就是最终效果。\n"
                     + "Word 的标题、编号、表格、图片、脚注都会带过去；页眉页脚、分栏、原来的字体颜色和纸张大小不保留。要和 Word 里一模一样，请用 Word 或 Pages 自己导出。\n"
                     + "转换全在本机进行，网上的图片不会下载到 Word、ODT、EPUB 里。")
                    .font(AppFont.secondary)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(model.isRunning)
    }

    private var backgroundColor: Binding<Color> {
        Binding(
            get: {
                let rgb = model.options.image.background
                return Color(red: rgb[0], green: rgb[1], blue: rgb[2])
            },
            set: { color in
                guard let converted = NSColor(color).usingColorSpace(.sRGB) else { return }
                model.options.image.background = [converted.redComponent, converted.greenComponent, converted.blueComponent]
            }
        )
    }
}

/// 「更多选项」：整行都能点。
private struct ExpandableOptionsRow<Content: View>: View {
    @Binding var isExpanded: Bool
    @ViewBuilder let content: () -> Content
    @State private var isHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.snappy(duration: 0.2)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 12)
                    Text("更多选项")
                    Spacer()
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.vertical, 4)
                .padding(.horizontal, 6)
                .contentShape(Rectangle())
                .background(isHovering ? Color.primary.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { isHovering = $0 }
            if isExpanded {
                content()
                    .padding(.leading, 24)
                    .padding(.bottom, 4)
            }
        }
    }
}

// MARK: - 一个文件

private struct FileRow: View {
    let item: ConvertItem
    @Bindable var model: ConvertModel
    @State private var isHovering = false

    private var isSelected: Bool { model.selectedID == item.id }

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let thumbnail = item.thumbnail {
                    Image(nsImage: thumbnail).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Image(systemName: item.category.symbol).foregroundStyle(.secondary)
                }
            }
            .frame(width: 32, height: 32)

            VStack(alignment: .leading, spacing: 1) {
                Text(item.name).lineLimit(1).truncationMode(.middle)
                Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                    .font(AppFont.secondary)
                    .foregroundStyle(.secondary)
            }
            .frame(minWidth: 84, maxWidth: .infinity, alignment: .leading)

            Image(systemName: "arrow.right")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)

            VStack(alignment: .leading, spacing: 1) {
                Text(outputName).lineLimit(1).truncationMode(.middle)
                if item.formatOverride != nil {
                    Text("单独设置：\(model.format(for: item).title)")
                        .font(AppFont.secondary)
                        .foregroundStyle(.secondary)
                }
                if let note = item.note, item.state.isFinished {
                    Text(note)
                        .font(AppFont.secondary)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                        .help(note)
                }
            }
            .frame(minWidth: 84, maxWidth: .infinity, alignment: .leading)

            status
                .frame(width: 210, alignment: .trailing)

            Button { model.remove(item) } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.borderless)
                .foregroundStyle(.tertiary)
                .opacity(isHovering ? 1 : 0)
                .help("从列表中移除（不会删除文件）")
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 8)
        .background(rowBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onTapGesture { model.selectedID = item.id }
        .contextMenu { contextMenu }
    }

    private var rowBackground: Color {
        if isSelected { return Color.accentColor.opacity(0.16) }
        return isHovering ? Color.primary.opacity(0.04) : .clear
    }

    private var outputName: String {
        if case let .done(url, _) = item.state { return url.lastPathComponent }
        return model.expectedName(for: item)
    }

    @ViewBuilder
    private var status: some View {
        switch item.state {
        case .waiting:
            if let problem = model.problem(for: item) {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
            } else {
                Text(model.isRunning ? "等待中" : "").foregroundStyle(.secondary).font(.callout)
            }
        case let .running(progress):
            if let progress {
                ProgressView(value: progress).frame(width: 150)
            } else {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("转换中").foregroundStyle(.secondary).font(.callout)
                }
            }
        case let .done(url, size):
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(PreviewFileInfo.sizeChange(from: item.size, to: size, category: item.category)).font(.callout.monospacedDigit())
                CopyFileButton(url: url)
                Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.borderless)
                    .help("在访达中显示")
            }
        case let .failed(message):
            Label(message, systemImage: "xmark.octagon.fill")
                .foregroundStyle(.red)
                .font(.callout)
                .lineLimit(2)
                .help(message)
        case .cancelled:
            Text("已取消").foregroundStyle(.secondary).font(.callout)
        }
    }

    @ViewBuilder
    private var contextMenu: some View {
        Menu("单独转成") {
            ForEach(InputClassifier.formats(for: item.source, category: item.category)) { format in
                Button(format.title + (model.tools.isAvailable(format) ? "" : "（需要 \(format.requiredTool?.title ?? "")）")) {
                    item.formatOverride = format
                }
                .disabled(!model.tools.isAvailable(format))
            }
            if item.formatOverride != nil {
                Divider()
                Button("跟着组的设置") { item.formatOverride = nil }
            }
        }
        .disabled(model.isActive(item))
        if item.state.isFinished, item.state != .waiting {
            Button("重新转换") { item.state = .waiting }
        }
        if InputClassifier.isMarkdown(item.source) {
            Button("编辑后再转换…") { AppServices.shared.markdownEditor.show(file: item.source) }
        }
        Divider()
        if item.hasOriginal {
            Button("在访达中显示原文件") { NSWorkspace.shared.activateFileViewerSelecting([item.origin]) }
        }
        if case let .done(url, _) = item.state {
            Button("拷贝转好的文件") { PDFExport.copy(url) }
            Button("在访达中显示转好的文件") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        Divider()
        if model.isActive(item) {
            Button("取消") { model.cancel(item) }
        }
        Button("从列表中移除") { model.remove(item) }
    }
}

/// 拷贝转好的文件：可以直接粘贴到聊天窗口、邮件、访达里。点了变成对勾，过一会儿变回来。
struct CopyFileButton: View {
    let url: URL
    @State private var copied = false

    var body: some View {
        Button {
            PDFExport.copy(url)
            copied = true
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 16)
        }
        .buttonStyle(.borderless)
        .help(copied ? "已拷贝" : "拷贝文件，可以直接粘贴到聊天窗口、邮件里")
        .accessibilityLabel("拷贝文件")
        .task(id: copied) {
            guard copied, (try? await Task.sleep(for: .seconds(1.5))) != nil else { return }
            copied = false
        }
    }
}
