import SwiftUI

struct LauncherView: View {
    @Bindable var model: LauncherModel
    @FocusState private var searchFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: LauncherMetrics.cornerRadius, style: .continuous)
        VStack(spacing: 0) {
            searchBar
            if model.hasContent {
                Divider()
                    .padding(.horizontal, 14)
                if model.customViewActive, let custom = model.activeTool?.customView(launcher: model) {
                    custom
                        .frame(maxHeight: .infinity, alignment: .top)
                } else {
                    results
                }
                // 给底栏留出位置；底栏本身贴在玻璃板底边上（见下面的 overlay）。
                Color.clear.frame(height: LauncherMetrics.footerHeight)
            }
        }
        // 玻璃板高度带动画追随结果数量（由面板控制器驱动），内容顶端对齐，超出部分裁掉。
        .frame(width: LauncherMetrics.width, height: model.displayedHeight, alignment: .top)
        // 底栏一直在视图里，只是没有结果时透明：这样伸缩过程中它跟着底边一起移动，而不是到最后才冒出来。
        .overlay(alignment: .bottom) {
            footer
                .opacity(showsFooter ? 1 : 0)
                .allowsHitTesting(showsFooter)
        }
        .clipShape(shape)
        .glassEffect(.regular, in: shape)
        // 呼出：淡入并从 96% 放大；减弱动态效果时只淡入。
        .scaleEffect(model.isPresented || Motion.reduceMotion ? 1 : 0.96, anchor: .top)
        .opacity(model.isPresented ? 1 : 0)
        .frame(width: LauncherMetrics.width, height: LauncherMetrics.maxPanelHeight, alignment: .top)
        .onAppear { searchFocused = true }
        .onChange(of: model.presentationCount) { searchFocused = true }
    }

    /// 有结果、并且玻璃板已经比搜索栏加底栏高时才显示底栏（刚出现结果、还没展开的那一帧不显示，免得盖住搜索栏）。
    private var showsFooter: Bool {
        model.hasContent
            && model.displayedHeight >= LauncherMetrics.searchBarHeight + LauncherMetrics.footerHeight
    }

    private var searchBar: some View {
        HStack(spacing: 12) {
            if let tool = model.activeTool {
                ToolChip(tool: tool) { model.exitTool() }
                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .leading)))
            } else {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }
            if let target = model.actionTarget {
                Text(target.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: 180, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            TextField(model.placeholder, text: $model.query)
                .textFieldStyle(.plain)
                .font(.system(size: 22))
                .focused($searchFocused)
        }
        .animation(Motion.animation(Motion.quick), value: model.activeToolID)
        .padding(.horizontal, 20)
        .frame(height: LauncherMetrics.searchBarHeight)
    }

    private var results: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: LauncherMetrics.rowSpacing) {
                    ForEach(model.sections) { section in
                        if let title = section.title {
                            Text(title)
                                .font(AppFont.meta.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 12)
                                .frame(height: LauncherMetrics.sectionHeaderHeight, alignment: .bottomLeading)
                        }
                        ForEach(section.items) { item in
                            LauncherRow(item: item, isSelected: item.id == model.selectedID)
                                .id(item.id)
                                .onTapGesture { model.activate(item) }
                        }
                    }
                }
                .padding(LauncherMetrics.listPadding)
            }
            .scrollIndicators(.automatic)
            // 高度跟着玻璃板走：动画过程中结果区随之伸缩，底栏贴着底边移动。
            .frame(maxHeight: .infinity)
            .onChange(of: model.scrollRequest) {
                if let id = model.selectedID {
                    proxy.scrollTo(id)
                }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 14) {
            if model.actionTarget != nil || model.activeToolID != nil {
                KeyHint(keys: "esc", label: "返回")
            } else {
                Image(systemName: "square.stack.3d.up.fill")
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            if model.customViewActive, let tool = model.activeTool {
                ForEach(tool.footerHints(launcher: model)) { hint in
                    KeyHint(keys: hint.keys, label: hint.label)
                }
            } else if let item = model.selectedItem {
                KeyHint(keys: "↩", label: item.primaryHint)
                if model.actionTarget == nil {
                    if item.enters == nil, item.tabEntry != nil { KeyHint(keys: "⇥", label: "进入") }
                    KeyHint(keys: "⌘K", label: "操作")
                }
            }
        }
        .font(AppFont.meta)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .frame(height: LauncherMetrics.footerHeight)
        .overlay(alignment: .top) { Divider().opacity(0.6) }
    }
}

/// 搜索框左侧的工具标签。点一下返回根搜索（和 Esc、空输入时按 ⌫ 一样）。
private struct ToolChip: View {
    let tool: LauncherTool
    let onClose: () -> Void

    var body: some View {
        Button(action: onClose) {
            HStack(spacing: 6) {
                LauncherIconView(icon: tool.icon)
                    .frame(width: 20, height: 20)
                Text(tool.name)
                    .font(.system(size: 15, weight: .medium))
            }
            .padding(.leading, 4)
            .padding(.trailing, 10)
            .padding(.vertical, 4)
            .background(.quaternary, in: Capsule())
        }
        .buttonStyle(.plain)
        .help("返回（Esc）")
        .accessibilityLabel("\(tool.name)，返回")
    }
}

private struct KeyHint: View {
    let keys: String
    let label: String

    var body: some View {
        HStack(spacing: 5) {
            Text(label)
            Text(keys)
                .font(AppFont.keyCap)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
    }
}

struct LauncherRow: View {
    let item: LauncherItem
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 11) {
            LauncherIconView(icon: item.icon)
                .frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.system(size: 14, weight: .medium))
                    .lineLimit(1)
                if let subtitle = item.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(AppFont.secondary)
                        .foregroundStyle(isSelected ? Color.white.opacity(0.78) : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 12)
            if let badge = item.badge {
                Text(badge)
                    .font(AppFont.secondary)
                    .foregroundStyle(isSelected ? Color.white.opacity(0.85) : Color.secondary)
                    .lineLimit(1)
            }
        }
        .foregroundStyle(isSelected ? Color.white : Color.primary)
        .padding(.horizontal, 10)
        .frame(height: LauncherMetrics.rowHeight)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.accentColor)
            }
        }
        .contentShape(Rectangle())
    }
}

struct LauncherIconView: View {
    let icon: LauncherItem.Icon

    var body: some View {
        switch icon {
        case let .favicon(url, title):
            FaviconTile(urlString: url, title: title, size: 28)
        case let .symbol(name, color):
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(color.gradient)
                .overlay {
                    Image(systemName: name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                }
        case let .file(path):
            // 应用图标自带圆角和留白，比别的图标稍大一点才显得一样大。
            Image(nsImage: FileIconCache.icon(forPath: path))
                .resizable()
                .interpolation(.high)
                .frame(width: 32, height: 32)
        }
    }
}

/// 文件、应用图标的缓存：启动器每打一个字都会重建结果行，图标不必每次都向系统要。
enum FileIconCache {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 400
        return cache
    }()

    static func icon(forPath path: String) -> NSImage {
        if let cached = cache.object(forKey: path as NSString) { return cached }
        let icon = NSWorkspace.shared.icon(forFile: path)
        cache.setObject(icon, forKey: path as NSString)
        return icon
    }
}
