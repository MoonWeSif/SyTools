import AppKit
import MapKit
import SwiftUI
import UniformTypeIdentifiers

/// 照片信息（EXIF）查看器窗口：普通窗口，⌘Tab 可切换，点 Dock 能回到它；Esc 先清空搜索再关窗。
final class ExifWindowController: NSObject, NSWindowDelegate {
    static let identifier = NSUserInterfaceItemIdentifier("SyTools.Exif")
    static let autosaveName = "SyTools.Exif"

    let model = ExifViewerModel()
    private var window: NSWindow?

    /// 打开查看器；带文件时加进列表并选中。
    func show(_ urls: [URL] = []) {
        if !urls.isEmpty { model.open(urls) }
        let window = self.window ?? makeWindow()
        self.window = window
        AppServices.shared.windows.present(window)
    }

    #if DEBUG
    var windowIfLoaded: NSWindow? { window }
    #endif

    /// ⌘O：选照片。
    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image]
        panel.message = "选择要查看信息的照片"
        panel.prompt = "查看"
        if let window {
            panel.beginSheetModal(for: window) { [weak self] response in
                if response == .OK { self?.model.open(panel.urls) }
            }
        } else if panel.runModal() == .OK {
            show(panel.urls)
        }
    }

    private func makeWindow() -> NSWindow {
        let root = ExifWindowView(model: model, controller: self)
        let hosting = NSHostingController(rootView: root)
        hosting.sceneBridgingOptions = [.all]
        let window = ToolWindow(contentViewController: hosting)
        window.identifier = Self.identifier
        window.title = "照片信息"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        // 有搜索框：Esc 先清空搜索、退出输入框，再关窗。
        window.escapeRule = .leaveTextInputFirst
        window.setContentSize(NSSize(width: 1040, height: 760))
        window.delegate = self
        if !window.setFrameUsingName(Self.autosaveName) { window.center() }
        window.setFrameAutosaveName(Self.autosaveName)
        return window
    }
}

// MARK: - 窗口内容

struct ExifWindowView: View {
    @Bindable var model: ExifViewerModel
    let controller: ExifWindowController
    @State private var isDropTargeted = false

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 340)
        } detail: {
            Group {
                if let document = model.selected {
                    ExifDocumentView(document: document, model: model)
                        .id(document.id)
                } else {
                    emptyState
                }
            }
            .frame(minWidth: 560, minHeight: 420)
            .safeAreaInset(edge: .top) {
                if let notice = model.notice {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle").foregroundStyle(.tint)
                        Text(notice).font(.callout)
                        Spacer()
                        Button { model.notice = nil } label: { Image(systemName: "xmark") }
                            .buttonStyle(.borderless)
                    }
                    .padding(10)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                }
            }
        }
        .navigationTitle("照片信息")
        .navigationSubtitle(model.selected?.name ?? "")
        .searchable(text: $model.query, placement: .toolbar, prompt: "搜索字段、值")
        .toolbar { toolbar }
        .dropDestination(for: URL.self) { urls, _ in
            model.open(urls.filter(\.isFileURL)) > 0 || !urls.isEmpty
        } isTargeted: { isDropTargeted = $0 }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .onPasteCommand(of: [.fileURL]) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    DispatchQueue.main.async { model.open([url]) }
                }
            }
        }
        .onCopyCommand {
            _ = model.copySelectedRow()
            return []
        }
    }

    private var sidebar: some View {
        List(selection: $model.selectedID) {
            ForEach(model.documents) { document in
                DocumentRow(document: document)
                    .tag(document.id)
                    .contextMenu {
                        Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([document.url]) }
                        Button("从列表中移除") { model.remove(document.id) }
                    }
            }
        }
        .onDeleteCommand {
            if let id = model.selectedID { model.remove(id) }
        }
        .overlay {
            if model.documents.isEmpty {
                Text("还没有打开照片")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "photo.badge.magnifyingglass")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)
            Text("把照片拖到这里")
                .font(.title3.weight(.semibold))
            Text("也可以按 ⌘O 选择照片，或者在访达里选中照片后右键 › 打开方式 › SyTools。\n支持 JPEG、HEIC、PNG、TIFF、WebP、AVIF 和各家 RAW。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("选择照片…") { controller.chooseFiles() }
                .controlSize(.large)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                controller.chooseFiles()
            } label: {
                Label("打开", systemImage: "plus")
            }
            .help("打开照片（⌘O）")
            .keyboardShortcut("o", modifiers: .command)
        }
        ToolbarItem(placement: .primaryAction) {
            Toggle(isOn: $model.showsRaw) {
                Label("原始值", systemImage: "number")
            }
            .help("显示文件里存的原始值")
        }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button("复制全部（文本）") { model.copyAll(asJSON: false) }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                Button("复制全部（JSON，原始值）") { model.copyAll(asJSON: true) }
                Divider()
                Toggle("显示小地图", isOn: $model.showsMap)
                if let document = model.selected {
                    Divider()
                    Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([document.url]) }
                }
            } label: {
                Label("更多", systemImage: "ellipsis.circle")
            }
            .disabled(model.selected == nil && false)
        }
    }
}

private struct DocumentRow: View {
    let document: ExifDocument

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let thumbnail = document.thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "photo")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 36, height: 36)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(document.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(subtitle)
                    .font(AppFont.secondary)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }

    private var subtitle: String {
        guard let presentation = document.presentation else { return "正在读取…" }
        if document.metadata?.c2pa != nil, presentation.summary.camera == nil { return "带内容凭证" }
        return presentation.summary.camera ?? presentation.summary.badges.first ?? "—"
    }
}

// MARK: - 一张照片

struct ExifDocumentView: View {
    let document: ExifDocument
    @Bindable var model: ExifViewerModel

    var body: some View {
        if let metadata = document.metadata, let presentation = document.presentation {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header(metadata, presentation.summary)
                    if let error = metadata.readError {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                    if model.query.isEmpty {
                        SummaryCard(summary: presentation.summary, showsMap: model.showsMap)
                    }
                    if let c2pa = metadata.c2pa {
                        C2PACard(report: c2pa, model: model, documentID: document.id)
                    }
                    let sections = presentation.sections.compactMap { $0.filtered(model.query) }
                    if sections.isEmpty, !model.query.isEmpty {
                        Text("没有找到「\(model.query)」")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 20)
                    }
                    ForEach(sections) { section in
                        SectionView(section: section, model: model, depth: 0)
                    }
                }
                .padding(22)
                .frame(maxWidth: 980, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        } else {
            ProgressView("正在读取…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func header(_ metadata: PhotoMetadata, _ summary: ExifSummary) -> some View {
        HStack(alignment: .top, spacing: 18) {
            if let preview = document.preview {
                Image(nsImage: preview)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 360, maxHeight: 240, alignment: .topLeading)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    // 细边框标出图片范围：透明的地方和窗口背景融在一起时也看得出图有多大。
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.quaternary, lineWidth: 1))
                    .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
            }
            VStack(alignment: .leading, spacing: 10) {
                Text(document.name)
                    .font(.title2.weight(.semibold))
                    .textSelection(.enabled)
                    .lineLimit(2)
                FlowLayout(spacing: 6) {
                    ForEach(summary.badges, id: \.self) { badge in
                        Text(badge)
                            .font(AppFont.secondary.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.quaternary, in: Capsule())
                    }
                }
                Text((metadata.file.path as NSString).deletingLastPathComponent)
                    .font(AppFont.secondary)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
    }
}

// MARK: - 摘要

private struct SummaryCard: View {
    let summary: ExifSummary
    let showsMap: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 10) {
                if let camera = summary.camera { line("camera", camera, bold: true) }
                if let lens = summary.lens { line("camera.aperture", lens) }
                if !summary.parameters.isEmpty {
                    FlowLayout(spacing: 6) {
                        ForEach(summary.parameters, id: \.self) { parameter in
                            Text(parameter)
                                .font(.callout.monospacedDigit().weight(.medium))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                }
                if let date = summary.date { line("calendar", date) }
                if let dimensions = summary.dimensions { line("aspectratio", dimensions) }
                if let transparency = summary.transparency {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "checkerboard.rectangle")
                            .foregroundStyle(summary.isTransparent ? Color.accentColor : .secondary)
                            .frame(width: 18)
                        Text(transparency)
                            .fontWeight(summary.isTransparent ? .semibold : .regular)
                            .textSelection(.enabled)
                    }
                }
                if let source = summary.source {
                    HStack(spacing: 8) {
                        Image(systemName: summary.sourceIsAI ? "sparkles" : "checkmark.seal")
                            .foregroundStyle(summary.sourceIsAI ? .purple : .secondary)
                            .frame(width: 18)
                        Text("来源：\(source)")
                            .foregroundStyle(summary.sourceIsAI ? .purple : .primary)
                            .fontWeight(summary.sourceIsAI ? .semibold : .regular)
                    }
                }
                if let location = summary.location { line("mappin.and.ellipse", location) }
                if summary.camera == nil, summary.parameters.isEmpty, summary.date == nil, summary.location == nil, summary.source == nil {
                    Text("文件里没有相机写入的拍摄参数（EXIF）。截图、导出的图片、网上下载的图片常常如此；下面列出文件里有的全部信息。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if showsMap, let latitude = summary.latitude, let longitude = summary.longitude {
                LocationMap(latitude: latitude, longitude: longitude)
            }
        }
        .padding(16)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func line(_ symbol: String, _ text: String, bold: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Text(text)
                .fontWeight(bold ? .semibold : .regular)
                .textSelection(.enabled)
        }
    }
}

/// 小地图（Apple 地图，需要联网）。点一下在「地图」App 里打开。
private struct LocationMap: View {
    let latitude: Double
    let longitude: Double

    var body: some View {
        let coordinate = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        Map(initialPosition: .region(MKCoordinateRegion(center: coordinate, latitudinalMeters: 1600, longitudinalMeters: 1600)), interactionModes: []) {
            Marker("拍摄地点", coordinate: coordinate)
        }
        .frame(width: 240, height: 150)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(alignment: .bottomTrailing) {
            Button {
                let item = MKMapItem(location: CLLocation(latitude: latitude, longitude: longitude), address: nil)
                item.name = "拍摄地点"
                item.openInMaps()
            } label: {
                Label("在地图中打开", systemImage: "arrow.up.forward.square")
                    .font(AppFont.secondary)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .padding(6)
        }
    }
}

// MARK: - 分组

private struct SectionView: View {
    let section: ExifSection
    @Bindable var model: ExifViewerModel
    let depth: Int

    var body: some View {
        let expanded = model.isExpanded(section)
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.2)) { model.toggle(section) }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    if depth == 0 {
                        Image(systemName: section.symbol)
                            .foregroundStyle(.secondary)
                            .frame(width: 18)
                    }
                    Text(section.title)
                        .font(depth == 0 ? AppFont.sectionTitle : AppFont.subsectionTitle)
                    Text("\(section.count)")
                        .font(AppFont.secondary.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, 6)

            if expanded {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(section.rows) { row in
                        ExifRowView(row: row, model: model, indent: 0)
                    }
                    ForEach(section.subsections) { subsection in
                        SectionView(section: subsection, model: model, depth: depth + 1)
                            .padding(.leading, 14)
                    }
                }
                .padding(.leading, depth == 0 ? 4 : 0)
            }
            if depth == 0 { Divider().padding(.top, 6) }
        }
    }
}

/// 一行：中文名 | 值 | 原字段名。没有中文名的用等宽字体显示字段名，不再重复写原名。
struct ExifRowView: View {
    let row: ExifRow
    @Bindable var model: ExifViewerModel
    let indent: Int
    @State private var isHovering = false
    @State private var showsChildren = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                HStack(spacing: 4) {
                    if !row.children.isEmpty {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .rotationEffect(.degrees(childrenVisible ? 90 : 0))
                            .foregroundStyle(.tertiary)
                    }
                    Text(row.label)
                        .font(row.isKnown ? AppFont.body : AppFont.bodyMono)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .frame(width: 170 - CGFloat(indent) * 14, alignment: .leading)

                Text(model.showsRaw ? row.raw : row.value)
                    .font(model.showsRaw ? AppFont.bodyMono : AppFont.body)
                    .textSelection(.enabled)
                    .lineLimit(row.children.isEmpty ? 8 : 2)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if row.isKnown {
                    Text(row.key)
                        .font(AppFont.metaMono)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 170, alignment: .trailing)
                }
            }
            .padding(.vertical, 5)
            .padding(.horizontal, 8)
            .padding(.leading, CGFloat(indent) * 14)
            .background(background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
            .onTapGesture {
                model.selectedRowID = row.id
                if !row.children.isEmpty { withAnimation(.snappy(duration: 0.2)) { showsChildren.toggle() } }
            }
            .contextMenu {
                Button("复制值") { model.copy(row.value) }
                if row.raw != row.value { Button("复制原始值") { model.copy(row.raw) } }
                Button("复制字段名") { model.copy(row.key) }
                Button("复制「\(row.label)：值」") { model.copy("\(row.label)：\(row.value)") }
            }

            if childrenVisible {
                ForEach(row.children) { child in
                    ExifRowView(row: child, model: model, indent: indent + 1)
                }
            }
        }
    }

    /// 搜索时自动展开；平时子行少的直接展开，多的点一下再展开。
    private var childrenVisible: Bool {
        !row.children.isEmpty && (showsChildren || !model.query.isEmpty || row.children.count <= 6)
    }

    private var background: Color {
        if model.selectedRowID == row.id { return Color.accentColor.opacity(0.16) }
        return isHovering ? Color.primary.opacity(0.05) : .clear
    }
}

/// 简单的流式布局：标签一行放不下就换行。
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, maxX: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += lineHeight + spacing
                lineHeight = 0
            }
            x += size.width + spacing
            maxX = max(maxX, x - spacing)
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: maxX, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, lineHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight + spacing
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}
