import AppKit
import SwiftUI

/// 文件夹可选的颜色：只用系统色，浅色、深色和增强对比度下由系统调整。
nonisolated enum FolderColor: String, CaseIterable, Sendable {
    case red, orange, yellow, green, mint, teal, cyan, blue, indigo, purple, pink, brown, gray

    var title: String {
        switch self {
        case .red: "红色"
        case .orange: "橙色"
        case .yellow: "黄色"
        case .green: "绿色"
        case .mint: "薄荷绿"
        case .teal: "青绿色"
        case .cyan: "青色"
        case .blue: "蓝色"
        case .indigo: "靛蓝色"
        case .purple: "紫色"
        case .pink: "粉色"
        case .brown: "棕色"
        case .gray: "灰色"
        }
    }
}

extension FolderColor {
    var color: Color {
        switch self {
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .mint: .mint
        case .teal: .teal
        case .cyan: .cyan
        case .blue: .blue
        case .indigo: .indigo
        case .purple: .purple
        case .pink: .pink
        case .brown: .brown
        case .gray: .gray
        }
    }
}

enum FolderSymbols {
    static let defaultSymbol = "folder"

    /// 精选的文件夹图标（线框样式，侧边栏里由系统按需要加粗或填充）。
    static let all: [String] = [
        "folder", "tray.full", "archivebox", "doc.text", "book", "books.vertical", "text.book.closed", "newspaper",
        "graduationcap", "pencil.and.ruler", "lightbulb", "brain",
        "briefcase", "building.2", "chart.bar", "dollarsign.circle", "cart", "bag", "creditcard",
        "hammer", "wrench.and.screwdriver", "terminal", "chevron.left.forwardslash.chevron.right", "cpu", "server.rack", "cloud", "network", "gearshape",
        "paintbrush", "paintpalette", "photo", "camera", "film", "music.note", "gamecontroller", "tv",
        "globe", "map", "airplane", "house", "fork.knife", "cup.and.saucer", "leaf", "heart", "person.2", "sparkles", "flag", "star",
    ]

    private static var availability: [String: Bool] = [:]

    /// 更新版本或其他系统上设的图标这里可能没有，没有时退回默认图标。
    static func resolved(_ symbol: String?) -> String {
        guard let symbol, !symbol.isEmpty else { return defaultSymbol }
        if let known = availability[symbol] { return known ? symbol : defaultSymbol }
        let exists = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil
        availability[symbol] = exists
        return exists ? symbol : defaultSymbol
    }
}

extension BookmarkFolder {
    var displaySymbol: String { FolderSymbols.resolved(symbol) }
    /// nil 表示跟随强调色（也包括不认识的颜色）。
    var displayColor: Color? { color.flatMap(FolderColor.init(rawValue:))?.color }
}

/// 文件夹图标：用户设了颜色才着色，否则交给系统（侧边栏里跟随强调色）。
struct FolderIcon: View {
    let folder: BookmarkFolder
    var filled = false

    var body: some View {
        let image = Image(systemName: folder.displaySymbol)
            .symbolVariant(filled ? .fill : .none)
            // 换图标时用系统的符号替换动画（修改本身带动画时才会播放）。
            .contentTransition(.symbolEffect(.replace))
        if let color = folder.displayColor {
            image.foregroundStyle(color)
        } else {
            image
        }
    }
}

/// 「图标与颜色…」弹出框：选了立即生效，可以撤销。
struct FolderAppearancePicker: View {
    let folderID: String
    @Environment(BookmarkStore.self) private var store
    @Environment(\.undoManager) private var undoManager
    /// 选中标记（颜色圆环、图标底色）在选项之间滑动。
    @Namespace private var selection

    /// 图标每行 10 个（10×28 + 9×6 = 334 pt），和下面一行 14 个颜色圆点（14×20 + 13×4 = 332 pt）一样宽。
    private static let columnCount = 10
    private let columns = Array(repeating: GridItem(.fixed(28), spacing: 6), count: columnCount)

    var body: some View {
        if let folder = store.folder(id: folderID) {
            VStack(alignment: .leading, spacing: 12) {
                Text("颜色")
                    .font(.headline)
                HStack(spacing: 4) {
                    colorButton(nil, folder: folder)
                    ForEach(FolderColor.allCases, id: \.self) { color in
                        colorButton(color, folder: folder)
                    }
                }

                Text("图标")
                    .font(.headline)
                LazyVGrid(columns: columns, spacing: 6) {
                    ForEach(FolderSymbols.all, id: \.self) { symbol in
                        symbolButton(symbol, folder: folder)
                    }
                }

                HStack {
                    Spacer()
                    Button("恢复默认") {
                        store.setFolderAppearance(id: folderID, symbol: nil, color: nil, undoManager: undoManager)
                    }
                    .disabled(folder.symbol == nil && folder.color == nil)
                }
                .controlSize(.small)
            }
            .padding(16)
            .frame(width: CGFloat(Self.columnCount) * 28 + CGFloat(Self.columnCount - 1) * 6 + 32)
        }
    }

    private func colorButton(_ color: FolderColor?, folder: BookmarkFolder) -> some View {
        let isSelected = folder.color == color?.rawValue
        return Button {
            store.setFolderAppearance(id: folderID, symbol: folder.symbol, color: color?.rawValue, undoManager: undoManager)
        } label: {
            Group {
                if let color {
                    Circle().fill(color.color)
                } else {
                    // 跟随强调色：空心圆环，和实心的蓝色区分开。
                    Circle().strokeBorder(Color.accentColor, lineWidth: 2)
                }
            }
            .frame(width: 14, height: 14)
            .padding(3)
                .overlay {
                    if isSelected {
                        Circle()
                            .strokeBorder(Color.primary.opacity(0.6), lineWidth: 1.5)
                            .matchedGeometryEffect(id: "colorRing", in: selection)
                    }
                }
        }
        .buttonStyle(.plain)
        .help(color?.title ?? "跟随强调色")
        .accessibilityLabel(color?.title ?? "跟随强调色")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func symbolButton(_ symbol: String, folder: BookmarkFolder) -> some View {
        let isSelected = folder.displaySymbol == symbol
        return Button {
            store.setFolderAppearance(
                id: folderID,
                symbol: symbol == FolderSymbols.defaultSymbol ? nil : symbol,
                color: folder.color,
                undoManager: undoManager
            )
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .frame(width: 28, height: 28)
                .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(folder.displayColor ?? .secondary))
                .background {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(folder.displayColor ?? .accentColor)
                            .matchedGeometryEffect(id: "symbolBackground", in: selection)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(symbol)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
