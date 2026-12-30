import CoreGraphics
import Foundation

// 图片转 PDF 的数据和版式计算（docs/converter-design.md 14），都是纯计算，不碰界面和文件。
// 坐标一律以左上角为原点；图片里的范围用 0–1 的比例。

/// 对一张图片的处理。顺序固定：先裁剪，再左右翻转，再顺时针转 rotation × 90°。原文件不动。
nonisolated struct ImageEdit: Hashable, Sendable {
    enum Filter: String, CaseIterable, Sendable {
        case original, gray, document

        var title: String {
            switch self {
            case .original: "原色"
            case .gray: "灰度"
            case .document: "文稿增强"
            }
        }
    }

    /// 裁剪范围（按没翻转、没旋转的画面算）；nil 是整张。
    var crop: CGRect?
    var isFlipped = false
    var rotation = 0
    var filter = Filter.original

    static let whole = CGRect(x: 0, y: 0, width: 1, height: 1)

    mutating func rotate(clockwise: Bool) { rotation = (rotation + (clockwise ? 1 : 3)) % 4 }

    /// 把眼前看到的画面左右翻过来。已经转过的画面，翻转和旋转交换顺序后旋转方向相反。
    mutating func flip() {
        isFlipped.toggle()
        rotation = (4 - rotation) % 4
    }

    /// 处理后的像素大小。
    func size(from original: CGSize) -> CGSize {
        let crop = crop ?? Self.whole
        let size = CGSize(width: original.width * crop.width, height: original.height * crop.height)
        return rotation % 2 == 0 ? size : CGSize(width: size.height, height: size.width)
    }

    /// 原画面上的范围 → 翻转、旋转之后看到的范围。
    func toView(_ rect: CGRect) -> CGRect {
        var result = rect
        if isFlipped { result.origin.x = 1 - result.maxX }
        for _ in 0..<rotation { result = CGRect(x: 1 - result.maxY, y: result.minX, width: result.height, height: result.width) }
        return result
    }

    /// 看到的范围 → 原画面上的范围。
    func toOriginal(_ rect: CGRect) -> CGRect {
        var result = rect
        for _ in 0..<rotation { result = CGRect(x: result.minY, y: 1 - result.maxX, width: result.height, height: result.width) }
        if isFlipped { result.origin.x = 1 - result.maxX }
        return result
    }

    /// 图片文件自带的方向（EXIF 1–8）也写成「翻转 + 旋转」，和用户的处理合在一起。
    static func orientation(_ exif: Int) -> (isFlipped: Bool, rotation: Int) {
        switch exif {
        case 2: (true, 0)
        case 3: (false, 2)
        case 4: (true, 2)
        case 5: (true, 3)
        case 6: (false, 1)
        case 7: (true, 1)
        case 8: (false, 3)
        default: (false, 0)
        }
    }

    /// 先按文件自带的方向摆正，再做用户的翻转和旋转，合成一步。
    func combined(withOrientation exif: Int) -> (isFlipped: Bool, rotation: Int) {
        let first = Self.orientation(exif)
        return isFlipped ? (!first.isFlipped, (rotation - first.rotation + 4) % 4) : (first.isFlipped, (rotation + first.rotation) % 4)
    }
}

/// 列表里的一张图片。
nonisolated struct ImagePage: Identifiable, Equatable, Sendable {
    var id = UUID()
    var file: URL
    var name: String
    /// 摆正后的像素大小。
    var pixels: CGSize
    /// 拍摄时间，没有就用文件的修改时间。
    var date: Date?
    var edit = ImageEdit()

    var editedSize: CGSize { edit.size(from: pixels) }
}

nonisolated struct ImagePDFSettings: Codable, Hashable, Sendable {
    enum Paper: String, Codable, CaseIterable, Sendable {
        case a4, a3, a5, letter, image

        var title: String {
            switch self {
            case .a4: "A4"
            case .a3: "A3"
            case .a5: "A5"
            case .letter: "Letter"
            case .image: "跟图片一样大"
            }
        }

        var size: CGSize? {
            switch self {
            case .a4: CGSize(width: 595.28, height: 841.89)
            case .a3: CGSize(width: 841.89, height: 1190.55)
            case .a5: CGSize(width: 419.53, height: 595.28)
            case .letter: CGSize(width: 612, height: 792)
            case .image: nil
            }
        }
    }

    enum Orientation: String, Codable, CaseIterable, Sendable {
        case automatic, portrait, landscape

        var title: String {
            switch self {
            case .automatic: "自动方向"
            case .portrait: "竖向"
            case .landscape: "横向"
            }
        }
    }

    enum Margin: String, Codable, CaseIterable, Sendable {
        case none, narrow, normal, wide

        var title: String {
            switch self {
            case .none: "无边距"
            case .narrow: "窄边距"
            case .normal: "标准边距"
            case .wide: "宽边距"
            }
        }

        var points: CGFloat {
            switch self {
            case .none: 0
            case .narrow: 18
            case .normal: 36
            case .wide: 57
            }
        }
    }

    enum Quality: String, Codable, CaseIterable, Sendable {
        case original, standard, small

        var title: String {
            switch self {
            case .original: "原画质"
            case .standard: "标准画质"
            case .small: "小文件"
            }
        }

        /// 最多保留多少 DPI；nil 不缩小。
        var dpi: CGFloat? {
            switch self {
            case .original: nil
            case .standard: 200
            case .small: 120
            }
        }
    }

    var paper = Paper.a4
    var orientation = Orientation.automatic
    var margin = Margin.narrow
    var perPage = 1
    /// 铺满格子，超出的裁掉；否则完整显示。
    var fills = false
    var pageNumbers = false
    /// 很长的截图按页宽切成几页。
    var splitsTall = true
    var quality = Quality.standard

    static let perPageChoices = [1, 2, 4, 6, 9]

    init() {}

    /// 逐项读，以后加了选项，以前存下的设置照样能用。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ImagePDFSettings()
        paper = (try? container.decode(Paper.self, forKey: .paper)) ?? defaults.paper
        orientation = (try? container.decode(Orientation.self, forKey: .orientation)) ?? defaults.orientation
        margin = (try? container.decode(Margin.self, forKey: .margin)) ?? defaults.margin
        let count = (try? container.decode(Int.self, forKey: .perPage)) ?? defaults.perPage
        perPage = Self.perPageChoices.contains(count) ? count : defaults.perPage
        fills = (try? container.decode(Bool.self, forKey: .fills)) ?? defaults.fills
        pageNumbers = (try? container.decode(Bool.self, forKey: .pageNumbers)) ?? defaults.pageNumbers
        splitsTall = (try? container.decode(Bool.self, forKey: .splitsTall)) ?? defaults.splitsTall
        quality = (try? container.decode(Quality.self, forKey: .quality)) ?? defaults.quality
    }
}

nonisolated enum ImagePDFLayout {
    /// 一张图（或它的一段）放在页面的哪里。
    struct Placement: Equatable, Sendable {
        var image: Int
        /// 取处理后画面的哪一部分。
        var source: CGRect
        var frame: CGRect
    }

    struct Page: Equatable, Sendable {
        var size: CGSize
        var items: [Placement]
    }

    static let gap: CGFloat = 12
    /// 页码占的高度。
    static let pageNumberHeight: CGFloat = 30
    /// 按页宽放时高度超过这么多页才切，差一点点的缩小放进一页。
    static let tallRatio: CGFloat = 1.5

    /// - Parameters:
    ///   - sizes: 每张图处理后的像素大小。
    ///   - rows: 长图每一行「有多少内容」（见 `ImagePDFRenderer.rowActivity`），用来把切口落在空白处；没有就按页高硬切。
    static func pages(_ sizes: [CGSize], settings: ImagePDFSettings, rows: [Int: [Float]] = [:]) -> [Page] {
        guard let paper = settings.paper.size else { return sizes.enumerated().map { imageSized($0.offset, $0.element, settings) } }
        if settings.perPage == 1 {
            return sizes.enumerated().flatMap { index, size -> [Page] in
                if isTall(size, settings) { return split(index, size, paper, settings, rows[index]) }
                let page = oriented(paper, landscape: isLandscape(settings) { size.width > size.height })
                let content = content(page, settings)
                return [Page(size: page, items: [place(index, size, in: content, fills: settings.fills)])]
            }
        }
        // 每页几张：整份用同一个方向，自动时选图片能放得更大的那个。
        let landscape = isLandscape(settings) { coverage(sizes, paper, true, settings) > coverage(sizes, paper, false, settings) * 1.02 }
        let page = oriented(paper, landscape: landscape)
        let cells = cells(content(page, settings), count: settings.perPage, landscape: landscape)
        return stride(from: 0, to: sizes.count, by: settings.perPage).map { start in
            Page(size: page, items: zip(start..<min(start + settings.perPage, sizes.count), cells).map { place($0, sizes[$0], in: $1, fills: settings.fills) })
        }
    }

    /// 要不要切成几页（只在固定纸张、每页一张时）。
    static func isTall(_ size: CGSize, _ settings: ImagePDFSettings) -> Bool {
        guard settings.splitsTall, settings.perPage == 1, let paper = settings.paper.size, size.width > 0 else { return false }
        let content = content(oriented(paper, landscape: settings.orientation == .landscape), settings)
        return size.height * content.width / size.width > content.height * tallRatio
    }

    private static func isLandscape(_ settings: ImagePDFSettings, automatic: () -> Bool) -> Bool {
        switch settings.orientation {
        case .automatic: automatic()
        case .portrait: false
        case .landscape: true
        }
    }

    private static func oriented(_ paper: CGSize, landscape: Bool) -> CGSize {
        landscape ? CGSize(width: paper.height, height: paper.width) : paper
    }

    private static func content(_ page: CGSize, _ settings: ImagePDFSettings) -> CGRect {
        let margin = settings.margin.points
        let bottom = settings.pageNumbers ? max(margin, pageNumberHeight) : margin
        return CGRect(x: margin, y: margin, width: page.width - margin * 2, height: page.height - margin - bottom)
    }

    static func cells(_ content: CGRect, count: Int, landscape: Bool) -> [CGRect] {
        let (short, long) = switch count {
        case 2: (1, 2)
        case 4: (2, 2)
        case 6: (2, 3)
        case 9: (3, 3)
        default: (1, 1)
        }
        let columns = landscape ? long : short, rows = landscape ? short : long
        let width = (content.width - gap * CGFloat(columns - 1)) / CGFloat(columns)
        let height = (content.height - gap * CGFloat(rows - 1)) / CGFloat(rows)
        return (0..<rows).flatMap { row in
            (0..<columns).map { column in
                CGRect(x: content.minX + (width + gap) * CGFloat(column), y: content.minY + (height + gap) * CGFloat(row), width: width, height: height)
            }
        }
    }

    private static func coverage(_ sizes: [CGSize], _ paper: CGSize, _ landscape: Bool, _ settings: ImagePDFSettings) -> CGFloat {
        guard let cell = cells(content(oriented(paper, landscape: landscape), settings), count: settings.perPage, landscape: landscape).first else { return 0 }
        return sizes.reduce(0) { total, size in
            let frame = place(0, size, in: cell, fills: false).frame
            return total + frame.width * frame.height
        }
    }

    /// 完整显示：缩放到放得下，居中。铺满：裁掉多出来的，占满格子。
    private static func place(_ index: Int, _ size: CGSize, in cell: CGRect, fills: Bool) -> Placement {
        guard size.width > 0, size.height > 0 else { return Placement(image: index, source: ImageEdit.whole, frame: cell) }
        if fills {
            let scale = max(cell.width / size.width, cell.height / size.height)
            let width = min(1, cell.width / (size.width * scale)), height = min(1, cell.height / (size.height * scale))
            return Placement(image: index, source: CGRect(x: (1 - width) / 2, y: (1 - height) / 2, width: width, height: height), frame: cell)
        }
        let scale = min(cell.width / size.width, cell.height / size.height)
        let width = size.width * scale, height = size.height * scale
        return Placement(image: index, source: ImageEdit.whole, frame: CGRect(x: cell.midX - width / 2, y: cell.midY - height / 2, width: width, height: height))
    }

    /// 页面跟图片一样大：一个像素一个点，长边最多 1600 点。
    private static func imageSized(_ index: Int, _ size: CGSize, _ settings: ImagePDFSettings) -> Page {
        let scale = min(1, 1600 / max(size.width, size.height, 1))
        let margin = settings.margin.points
        let bottom = settings.pageNumbers ? max(margin, pageNumberHeight) : margin
        let frame = CGRect(x: margin, y: margin, width: max(1, size.width * scale), height: max(1, size.height * scale))
        return Page(size: CGSize(width: frame.width + margin * 2, height: frame.height + margin + bottom),
                    items: [Placement(image: index, source: ImageEdit.whole, frame: frame)])
    }

    private static func split(_ index: Int, _ size: CGSize, _ paper: CGSize, _ settings: ImagePDFSettings, _ rows: [Float]?) -> [Page] {
        let page = oriented(paper, landscape: settings.orientation == .landscape)
        let content = content(page, settings)
        let slice = content.height * size.width / content.width / size.height
        var pages: [Page] = []
        var top: CGFloat = 0
        while top < 0.9999 {
            var bottom = min(1, top + slice)
            if bottom < 1, let rows { bottom = quietCut(near: bottom, from: bottom - slice / 3, in: rows) }
            let height = (bottom - top) * size.height * content.width / size.width
            pages.append(Page(size: page, items: [Placement(image: index, source: CGRect(x: 0, y: top, width: 1, height: bottom - top),
                                                            frame: CGRect(x: content.minX, y: content.minY, width: content.width, height: height))]))
            top = bottom
        }
        return pages
    }

    /// 在 from 到 near 之间找最空的一处切开；一样空时选靠下的，这一页多放一点。
    static func quietCut(near: CGFloat, from: CGFloat, in rows: [Float]) -> CGFloat {
        let count = rows.count
        let last = min(count - 1, Int(near * CGFloat(count))), first = max(0, Int(from * CGFloat(count)))
        guard first < last, let quietest = rows[first...last].min() else { return near }
        // 聊天气泡、浅色卡片里没字的地方也很「空」，和真正的空白只差一点点，所以容差很小；有噪点的图按比例放宽。
        let limit = quietest * 1.15 + 0.02
        // 连续空白的正中间：切口上下都留一点余地。
        guard let end = (first...last).last(where: { rows[$0] <= limit }) else { return near }
        var start = end
        while start > first, rows[start - 1] <= limit { start -= 1 }
        return min(near, (CGFloat(start) + CGFloat(end) + 1) / 2 / CGFloat(count))
    }
}
