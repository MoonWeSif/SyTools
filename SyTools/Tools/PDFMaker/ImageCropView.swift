import SwiftUI

/// 裁剪框的计算：范围用 0–1 的比例，左上角为原点。
nonisolated enum CropMath {
    enum Handle: CaseIterable, Hashable {
        case topLeft, top, topRight, left, right, bottomLeft, bottom, bottomRight

        var x: CGFloat {
            switch self {
            case .topLeft, .left, .bottomLeft: 0
            case .top, .bottom: 0.5
            case .topRight, .right, .bottomRight: 1
            }
        }

        var y: CGFloat {
            switch self {
            case .topLeft, .top, .topRight: 0
            case .left, .right: 0.5
            case .bottomLeft, .bottom, .bottomRight: 1
            }
        }

        var isCorner: Bool { x != 0.5 && y != 0.5 }
    }

    static let minimum: CGFloat = 0.04

    /// 拖动整个框：不出边。
    static func move(_ rect: CGRect, by delta: CGSize) -> CGRect {
        var result = rect
        result.origin.x = min(max(0, rect.minX + delta.width), 1 - rect.width)
        result.origin.y = min(max(0, rect.minY + delta.height), 1 - rect.height)
        return result
    }

    /// 拖一个把手。ratio 是框的宽 ÷ 高（按 0–1 的比例算，已经折算过图片本身的宽高），nil 不限制。
    static func resize(_ rect: CGRect, handle: Handle, by delta: CGSize, ratio: CGFloat?) -> CGRect {
        var left = rect.minX, right = rect.maxX, top = rect.minY, bottom = rect.maxY
        if handle.x == 0 { left = min(max(0, left + delta.width), right - minimum) }
        if handle.x == 1 { right = max(min(1, right + delta.width), left + minimum) }
        if handle.y == 0 { top = min(max(0, top + delta.height), bottom - minimum) }
        if handle.y == 1 { bottom = max(min(1, bottom + delta.height), top + minimum) }
        guard let ratio, handle.isCorner else { return CGRect(x: left, y: top, width: right - left, height: bottom - top) }
        // 固定比例：对角不动，取放得下的最大一块。
        var width = right - left, height = bottom - top
        if width / height > ratio { width = height * ratio } else { height = width / ratio }
        return CGRect(x: handle.x == 0 ? right - width : left, y: handle.y == 0 ? bottom - height : top, width: width, height: height)
    }

    /// 换比例：在原来的框中间取最大的一块。
    static func fit(_ rect: CGRect, ratio: CGFloat) -> CGRect {
        var width = rect.width, height = rect.height
        if width / height > ratio { width = height * ratio } else { height = width / ratio }
        return CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
    }
}

/// 裁剪一张图片：拖四边和四角，拖中间移动；可以固定比例。
struct ImageCropView: View {
    let image: ImagePage
    let finish: (CGRect?) -> Void
    let cancel: () -> Void

    @State private var picture: NSImage?
    @State private var rect: CGRect
    @State private var start: CGRect?
    @State private var ratio: Ratio = .free

    enum Ratio: String, CaseIterable, Identifiable {
        case free = "自由", original = "原比例", a4 = "A4 竖", a4Landscape = "A4 横", square = "1 : 1", fourThree = "4 : 3", sixteenNine = "16 : 9"

        var id: String { rawValue }

        func value(for size: CGSize) -> CGFloat? {
            switch self {
            case .free: nil
            case .original: size.width / size.height
            case .a4: 210.0 / 297
            case .a4Landscape: 297.0 / 210
            case .square: 1
            case .fourThree: 4.0 / 3
            case .sixteenNine: 16.0 / 9
            }
        }
    }

    init(image: ImagePage, finish: @escaping (CGRect?) -> Void, cancel: @escaping () -> Void) {
        self.image = image
        self.finish = finish
        self.cancel = cancel
        _rect = State(initialValue: image.edit.crop.map(image.edit.toView) ?? ImageEdit.whole)
    }

    /// 没裁剪、但已经翻转旋转的整张画面。
    private var whole: ImagePage {
        var copy = image
        copy.edit.crop = nil
        return copy
    }

    private var size: CGSize { whole.editedSize }
    /// 框的宽 ÷ 高，折算成 0–1 坐标里的比例。
    private var unitRatio: CGFloat? { ratio.value(for: size).map { $0 * size.height / size.width } }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                let frame = fitted(geometry.size)
                ZStack(alignment: .topLeading) {
                    if let picture {
                        Image(nsImage: picture).resizable().frame(width: frame.width, height: frame.height)
                        CropOverlay(rect: rect)
                        handles(frame.size)
                    } else {
                        ProgressView().frame(width: frame.width, height: frame.height)
                    }
                }
                .frame(width: frame.width, height: frame.height)
                .offset(x: frame.minX, y: frame.minY)
            }
            .padding(24)
            .background(Color(nsColor: .underPageBackgroundColor))
            Divider()
            HStack(spacing: 12) {
                Picker("比例", selection: $ratio) { ForEach(Ratio.allCases) { Text($0.rawValue).tag($0) } }.fixedSize()
                Button("整张") { rect = ImageEdit.whole; ratio = .free }.disabled(rect == ImageEdit.whole)
                Text("\(Int((rect.width * size.width).rounded())) × \(Int((rect.height * size.height).rounded()))")
                    .font(AppFont.secondary).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button("取消", action: cancel).keyboardShortcut(.cancelAction)
                Button("裁剪") { finish(rect) }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(width: 760, height: 620)
        .onChange(of: ratio) { if let unitRatio { rect = CropMath.fit(rect, ratio: unitRatio) } }
        .task {
            let whole = whole
            let image = await Task.detached(priority: .userInitiated) { ImagePDFRenderer.edited(whole, maxPixel: 1600) }.value
            picture = image.map { NSImage(cgImage: $0, size: .zero) }
        }
    }

    private func fitted(_ space: CGSize) -> CGRect {
        let scale = min(space.width / max(size.width, 1), space.height / max(size.height, 1))
        let width = size.width * scale, height = size.height * scale
        return CGRect(x: (space.width - width) / 2, y: (space.height - height) / 2, width: width, height: height)
    }

    private func handles(_ frame: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            Color.clear
                .contentShape(Rectangle())
                .frame(width: rect.width * frame.width, height: rect.height * frame.height)
                .offset(x: rect.minX * frame.width, y: rect.minY * frame.height)
                .gesture(drag(frame) { CropMath.move($0, by: $1) })
                .pointerStyle(.grabIdle)
            ForEach(CropMath.Handle.allCases, id: \.self) { handle in
                // 固定比例时只能拖角。
                if handle.isCorner || ratio == .free {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(.white)
                        .strokeBorder(Color.accentColor, lineWidth: 1.5)
                        .frame(width: 12, height: 12)
                        .contentShape(Rectangle().inset(by: -8))
                        .offset(x: (rect.minX + rect.width * handle.x) * frame.width - 6, y: (rect.minY + rect.height * handle.y) * frame.height - 6)
                        .gesture(drag(frame) { CropMath.resize($0, handle: handle, by: $1, ratio: unitRatio) })
                        .pointerStyle(.frameResize(position: position(handle)))
                }
            }
        }
        .coordinateSpace(.named("crop"))
    }

    private func drag(_ frame: CGSize, _ change: @escaping (CGRect, CGSize) -> CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("crop"))
            .onChanged { value in
                let from = start ?? rect
                start = from
                rect = change(from, CGSize(width: value.translation.width / frame.width, height: value.translation.height / frame.height))
            }
            .onEnded { _ in start = nil }
    }

    private func position(_ handle: CropMath.Handle) -> FrameResizePosition {
        switch handle {
        case .topLeft: .topLeading
        case .top: .top
        case .topRight: .topTrailing
        case .left: .leading
        case .right: .trailing
        case .bottomLeft: .bottomLeading
        case .bottom: .bottom
        case .bottomRight: .bottomTrailing
        }
    }
}

/// 框外变暗，框内三分线。
private struct CropOverlay: View {
    let rect: CGRect

    var body: some View {
        Canvas { context, size in
            let box = CGRect(x: rect.minX * size.width, y: rect.minY * size.height, width: rect.width * size.width, height: rect.height * size.height)
            var outside = Path(CGRect(origin: .zero, size: size))
            outside.addRect(box)
            context.fill(outside, with: .color(.black.opacity(0.5)), style: FillStyle(eoFill: true))
            var lines = Path()
            for step in 1...2 {
                let x = box.minX + box.width * CGFloat(step) / 3, y = box.minY + box.height * CGFloat(step) / 3
                lines.move(to: CGPoint(x: x, y: box.minY)); lines.addLine(to: CGPoint(x: x, y: box.maxY))
                lines.move(to: CGPoint(x: box.minX, y: y)); lines.addLine(to: CGPoint(x: box.maxX, y: y))
            }
            context.stroke(lines, with: .color(.white.opacity(0.45)), lineWidth: 0.5)
            context.stroke(Path(box), with: .color(.white), lineWidth: 1.5)
        }
        .allowsHitTesting(false)
    }
}
