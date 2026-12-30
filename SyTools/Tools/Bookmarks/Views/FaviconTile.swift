import AppKit
import SwiftUI

/// 网站图标块：列表、表格、检查器、启动器统一使用。
///
/// - 16 pt 左右（表格、菜单）只画图标本身，不加底板；
/// - 更大时是一个圆角图标块：足够大且不透明的图标（如 apple-touch-icon）铺满，
///   其他图标缩到 62% 放在浅色底上；没有图标时用按域名选的系统色做浅底，中间放网站名首字。
/// 它是内容图片，不是容器，圆角按边长计算（约 22%，连续曲线），外加 0.5 pt 分隔线描边。
struct FaviconTile: View {
    let urlString: String
    let title: String
    var size: CGFloat = 32

    @State private var favicon: Favicon?
    @State private var reloadToken = 0

    init(urlString: String, title: String, size: CGFloat = 32) {
        self.urlString = urlString
        self.title = title
        self.size = size
        _favicon = State(initialValue: FaviconService.shared.cachedFavicon(host: URLHelpers.host(of: urlString)))
    }

    init(_ bookmark: Bookmark, size: CGFloat = 32) {
        self.init(urlString: bookmark.url, title: bookmark.title, size: size)
    }

    private var host: String { URLHelpers.host(of: urlString) }
    private var isSmall: Bool { size < 20 }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: size * 0.22, style: .continuous) }

    var body: some View {
        content
            .frame(width: size, height: size)
            .accessibilityHidden(true)
            .task(id: "\(host)#\(reloadToken)") {
                if favicon == nil, let cached = FaviconService.shared.cachedFavicon(host: host) {
                    favicon = cached
                }
                let scheme = URL(string: urlString)?.scheme?.lowercased() ?? "https"
                if let fetched = await FaviconService.shared.favicon(host: host, scheme: scheme) {
                    show(fetched)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .faviconDidChange)) { note in
                let changed = note.object as? String
                if changed == nil || changed == host {
                    show(FaviconService.shared.cachedFavicon(host: host))
                    reloadToken += 1
                }
            }
    }

    /// 首字图块换成取回的图标时淡入；已经显示着图标时直接替换（同一张图不会闪）。
    private func show(_ new: Favicon?) {
        if favicon == nil, new != nil {
            withMotion(Motion.standard) { favicon = new }
        } else {
            favicon = new
        }
    }

    @ViewBuilder
    private var content: some View {
        if isSmall {
            if let favicon {
                Image(nsImage: favicon.image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            } else {
                LetterTile(text: letterSource, seed: seed, size: size, shape: RoundedRectangle(cornerRadius: size * 0.25, style: .continuous))
            }
        } else if let favicon {
            if favicon.fillsTile {
                Image(nsImage: favicon.image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .clipShape(shape)
                    .overlay { shape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5) }
            } else {
                shape
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .overlay {
                        Image(nsImage: favicon.image)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(width: size * 0.62, height: size * 0.62)
                    }
                    .overlay { shape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5) }
            }
        } else {
            LetterTile(text: letterSource, seed: seed, size: size, shape: shape)
                .overlay { shape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5) }
        }
    }

    private var letterSource: String { title.isEmpty ? URLHelpers.displayHost(of: urlString) : title }
    private var seed: String { host.isEmpty ? title : host }
}

/// 没有图标时的首字图块：系统色的浅底 + 同色首字。颜色由域名稳定地决定。
private struct LetterTile: View {
    let text: String
    let seed: String
    let size: CGFloat
    let shape: RoundedRectangle

    /// 只用系统色，浅色、深色、增强对比度下由系统自动调整。
    private static let palette: [Color] = [.blue, .indigo, .purple, .pink, .red, .orange, .green, .teal, .brown, .gray]

    var body: some View {
        shape
            .fill(color.opacity(0.16))
            .overlay {
                Text(letter)
                    .font(.system(size: size * 0.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(color)
                    .minimumScaleFactor(0.5)
            }
    }

    private var letter: String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = trimmed.lowercased().hasPrefix("www.") ? String(trimmed.dropFirst(4)) : trimmed
        return cleaned.first.map { String($0).uppercased() } ?? "?"
    }

    private var color: Color {
        var hash: UInt32 = 5381
        for scalar in seed.unicodeScalars {
            hash = (hash &<< 5) &+ hash &+ scalar.value
        }
        return Self.palette[Int(hash % UInt32(Self.palette.count))]
    }
}
