import AppKit
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// 把图片处理好、写成 PDF。处理过的图片留着，调顺序、改页码时不用重算。
actor ImagePDFRenderer {
    struct Result: Sendable {
        /// 每张图片在 PDF 的第几页到第几页（从 1 数）。
        var pages: [UUID: ClosedRange<Int>]
        /// 读不出来、跳过了的图片。
        var unreadable: [String]
    }

    /// 处理好、可以直接放进 PDF 的图片数据。
    nonisolated struct Prepared: Sendable {
        var data: Data
        var isJPEG: Bool
        /// 原样放进去的 JPEG：画的时候再翻转、旋转。
        var isFlipped = false
        var rotation = 0
    }

    private nonisolated struct Key: Hashable {
        var file: URL
        var edit: ImageEdit
        var source: CGRect
        /// 最多多少像素（长边）；0 是不缩小。
        var limit: Int
        var quality: ImagePDFSettings.Quality
    }

    private var cache: [Key: Prepared] = [:]
    private var activity: [Key: [Float]] = [:]

    func render(_ images: [ImagePage], settings: ImagePDFSettings, title: String, to output: URL) async throws -> Result {
        // 长截图：先看每一行有多少内容，切口落在空白处。
        var rows: [Int: [Float]] = [:]
        for (index, image) in images.enumerated() where ImagePDFLayout.isTall(image.editedSize, settings) {
            let key = Key(file: image.file, edit: image.edit, source: ImageEdit.whole, limit: 0, quality: .small)
            if activity[key] == nil { activity[key] = Self.rowActivity(image) }
            rows[index] = activity[key]
        }
        try Task.checkCancellation()
        let pages = ImagePDFLayout.pages(images.map(\.editedSize), settings: settings, rows: rows)

        // 同一张图的几段放在一起处理，只解码一次；几张图同时处理。
        var needed: [Int: [Key]] = [:]
        var keys: [[Key]] = []
        for page in pages {
            keys.append(page.items.map { item in
                let image = images[item.image]
                let limit = settings.quality.dpi.map { Int((max(item.frame.width, item.frame.height) / 72 * $0).rounded(.up)) } ?? 0
                let key = Key(file: image.file, edit: image.edit, source: item.source, limit: limit, quality: settings.quality)
                if cache[key] == nil { needed[item.image, default: []].append(key) }
                return key
            })
        }
        var pending = Array(needed)
        try await withThrowingTaskGroup(of: [(Key, Prepared)].self) { group in
            func next() {
                guard let (index, keys) = pending.popLast() else { return }
                let image = images[index]
                group.addTask { Self.prepare(image, keys) }
            }
            for _ in 0..<4 { next() }
            while let done = try await group.next() {
                try Task.checkCancellation()
                for (key, prepared) in done { cache[key] = prepared }
                next()
            }
        }
        // 只留这次用到的。
        let used = Set(keys.flatMap { $0 })
        cache = cache.filter { used.contains($0.key) }

        var failed = Set<Int>()
        for (page, plan) in pages.enumerated() {
            for (item, key) in zip(plan.items, keys[page]) where cache[key] == nil { failed.insert(item.image) }
        }
        let missing = failed.sorted().map { images[$0].name }
        guard missing.count < images.count else { throw ConvertError.unreadable("这些图片都读不出来") }
        try write(pages, keys, settings, title, to: output)

        var ranges: [UUID: ClosedRange<Int>] = [:]
        for (number, page) in pages.enumerated() {
            for item in page.items {
                let id = images[item.image].id
                ranges[id] = (ranges[id]?.lowerBound ?? number + 1)...(number + 1)
            }
        }
        return Result(pages: ranges, unreadable: missing)
    }

    // MARK: - 写 PDF

    private func write(_ pages: [ImagePDFLayout.Page], _ keys: [[Key]], _ settings: ImagePDFSettings, _ title: String, to output: URL) throws {
        let info: [CFString: Any] = [kCGPDFContextTitle: title, kCGPDFContextCreator: "SyTools"]
        guard let context = CGContext(output as CFURL, mediaBox: nil, info as CFDictionary) else { throw ConvertError.failed("写不了 PDF") }
        for (index, page) in pages.enumerated() {
            var box = CGRect(origin: .zero, size: page.size)
            let boxData = Data(bytes: &box, count: MemoryLayout<CGRect>.size)
            context.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
            for (item, key) in zip(page.items, keys[index]) {
                guard let prepared = cache[key], let image = Self.image(prepared) else { continue }
                let frame = CGRect(x: item.frame.minX, y: page.size.height - item.frame.maxY, width: item.frame.width, height: item.frame.height)
                Self.draw(image, in: frame, isFlipped: prepared.isFlipped, rotation: prepared.rotation, context)
            }
            if settings.pageNumbers { Self.drawNumber("\(index + 1) / \(pages.count)", page.size, context) }
            context.endPDFPage()
        }
        context.closePDF()
    }

    private nonisolated static func image(_ prepared: Prepared) -> CGImage? {
        guard let provider = CGDataProvider(data: prepared.data as CFData) else { return nil }
        return prepared.isJPEG
            ? CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            : CGImage(pngDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// 先左右翻转、再顺时针转，画进 frame（左下角为原点）。
    nonisolated static func draw(_ image: CGImage, in frame: CGRect, isFlipped: Bool, rotation: Int, _ context: CGContext) {
        context.saveGState()
        context.interpolationQuality = .high
        context.translateBy(x: frame.midX, y: frame.midY)
        context.rotate(by: -.pi / 2 * CGFloat(rotation))
        if isFlipped { context.scaleBy(x: -1, y: 1) }
        let size = rotation % 2 == 0 ? frame.size : CGSize(width: frame.height, height: frame.width)
        context.draw(image, in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
        context.restoreGState()
    }

    private nonisolated static func drawNumber(_ text: String, _ page: CGSize, _ context: CGContext) {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .regular), .foregroundColor: NSColor(white: 0.45, alpha: 1),
        ]))
        context.textPosition = CGPoint(x: (page.width - CTLineGetTypographicBounds(line, nil, nil, nil)) / 2, y: 13)
        CTLineDraw(line, context)
    }

    // MARK: - 处理图片

    private nonisolated static func prepare(_ image: ImagePage, _ keys: [Key]) -> [(Key, Prepared)] {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(image.file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  CGImageSourceGetCount(source) > 0 else { return [] }
            let type = (CGImageSourceGetType(source) as String?).flatMap(UTType.init)
            let isJPEG = type == .jpeg
            // 原画质、没裁剪、没调色的 JPEG：原样放进去，画质一点不损失。文件里的位置等信息去掉。
            if isJPEG, let key = keys.first, keys.count == 1, key.quality == .original, key.source == ImageEdit.whole,
               image.edit.crop == nil, image.edit.filter == .original, let data = try? Data(contentsOf: image.file), let clean = JPEGCleaner.removingMetadata(data) {
                let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
                let (isFlipped, rotation) = image.edit.combined(withOrientation: properties?[kCGImagePropertyOrientation] as? Int ?? 1)
                return [(key, Prepared(data: clean, isJPEG: true, isFlipped: isFlipped, rotation: rotation))]
            }
            // 解码到够用的大小：几段里要求最高的那个。
            let limit = keys.map { key in key.limit == 0 ? 0 : Int(CGFloat(key.limit) / max(key.source.width, key.source.height, 0.001)) }
            guard let edited = edited(image, source: source, maxPixel: limit.contains(0) ? 0 : limit.max() ?? 0) else { return [] }
            let isLossless = type.map { ![UTType.jpeg, .heic, .heif, .webP, UTType("public.avif")].contains($0) && !$0.conforms(to: .rawImage) } ?? false
            return keys.compactMap { key in
                let size = CGSize(width: edited.width, height: edited.height)
                let rect = CGRect(x: key.source.minX * size.width, y: key.source.minY * size.height, width: key.source.width * size.width, height: key.source.height * size.height).integral
                guard let part = key.source == ImageEdit.whole ? edited : edited.cropping(to: rect), let flat = opaque(part) else { return nil }
                if key.quality == .original, isLossless { return encode(flat, .png, 1).map { (key, Prepared(data: $0, isJPEG: false)) } }
                // 截图里的文字怕压缩：来源是无损图时画质高一些。
                let quality = switch key.quality {
                case .original: 0.95
                case .standard: isLossless ? 0.9 : 0.82
                case .small: isLossless ? 0.75 : 0.6
                }
                return encode(flat, .jpeg, quality).map { (key, Prepared(data: $0, isJPEG: true)) }
            }
        }
    }

    /// 处理后的画面：摆正、裁剪、翻转、旋转、调色。maxPixel 限制长边，0 是原大小。缩略图、预览、裁剪界面也用它。
    nonisolated static func edited(_ image: ImagePage, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(image.file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else { return nil }
        return edited(image, source: source, maxPixel: maxPixel)
    }

    /// 把处理后的样子按原大小存成一张图片（「转成图片格式…」用），文件名和原来一样，拍摄时间这些信息带着。
    /// 原来是 JPEG、HEIC、TIFF 的还存成原格式、最高画质，格式转换里「保持原格式」才对得上；其他的存成 PNG。
    nonisolated static func export(_ image: ImagePage, to folder: URL) -> URL? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(image.file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  CGImageSourceGetCount(source) > 0, let result = edited(image, source: source, maxPixel: 0) else { return nil }
            let original = (CGImageSourceGetType(source) as String?).flatMap(UTType.init)
            let type = [UTType.jpeg, .heic, .tiff].first { $0 == original } ?? .png
            let name = (image.name as NSString).deletingPathExtension
            let keepsExtension = type == original && !(image.name as NSString).pathExtension.isEmpty
            let url = folder.appendingPathComponent(name).appendingPathExtension(keepsExtension ? (image.name as NSString).pathExtension : type.preferredFilenameExtension ?? "png")
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else { return nil }
            let properties = [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary
            let metadata = CGImageSourceCopyMetadataAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil)
            if let metadata = ImageConverter.adjustedMetadata(metadata, policy: .keepAll, image: result) {
                CGImageDestinationAddImageAndMetadata(destination, result, metadata, properties)
            } else {
                CGImageDestinationAddImage(destination, result, properties)
            }
            return CGImageDestinationFinalize(destination) ? url : nil
        }
    }

    private nonisolated static func edited(_ image: ImagePage, source: CGImageSource, maxPixel: Int) -> CGImage? {
        let crop = image.edit.crop ?? ImageEdit.whole
        // 裁剪后还要有 maxPixel，整张就得解码得更大。
        let longest = max(image.pixels.width, image.pixels.height)
        let cropped = max(image.pixels.width * crop.width, image.pixels.height * crop.height, 1)
        let resize: ImageResize = maxPixel > 0 ? .longEdge(Int((CGFloat(maxPixel) * longest / cropped).rounded(.up))) : .original
        guard var result = try? ImageConverter.decode(source, index: CGImageSourceGetPrimaryImageIndex(source), resize: resize) else { return nil }
        if image.edit.crop != nil {
            let rect = CGRect(x: crop.minX * CGFloat(result.width), y: crop.minY * CGFloat(result.height),
                              width: crop.width * CGFloat(result.width), height: crop.height * CGFloat(result.height)).integral
            guard let part = result.cropping(to: rect) else { return nil }
            result = part
        }
        if image.edit.isFlipped || image.edit.rotation != 0 {
            guard let turned = turned(result, isFlipped: image.edit.isFlipped, rotation: image.edit.rotation) else { return nil }
            result = turned
        }
        return filtered(result, image.edit.filter)
    }

    private nonisolated static func turned(_ image: CGImage, isFlipped: Bool, rotation: Int) -> CGImage? {
        let size = rotation % 2 == 0 ? CGSize(width: image.width, height: image.height) : CGSize(width: image.height, height: image.width)
        guard let context = context(size, image.colorSpace, hasAlpha: ImageConverter.hasAlpha(image)) else { return nil }
        draw(image, in: CGRect(origin: .zero, size: size), isFlipped: isFlipped, rotation: rotation, context)
        return context.makeImage()
    }

    private nonisolated static func context(_ size: CGSize, _ space: CGColorSpace?, hasAlpha: Bool) -> CGContext? {
        let rgb = space.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        return CGContext(data: nil, width: max(1, Int(size.width)), height: max(1, Int(size.height)), bitsPerComponent: 8, bytesPerRow: 0, space: rgb,
                         bitmapInfo: hasAlpha ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue)
    }

    private nonisolated static let ciContext = CIContext(options: [.cacheIntermediates: false])

    private nonisolated static func filtered(_ image: CGImage, _ filter: ImageEdit.Filter) -> CGImage? {
        guard filter != .original else { return image }
        // 透明的地方先铺白，不然增强后变黑。
        guard let flat = opaque(image) else { return nil }
        let input = CIImage(cgImage: flat)
        let output = switch filter {
        case .gray: input.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])
        case .document: input.applyingFilter("CIDocumentEnhancer", parameters: ["inputAmount": 1])
        case .original: input
        }
        return ciContext.createCGImage(output, from: input.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    }

    private nonisolated static func opaque(_ image: CGImage) -> CGImage? {
        ImageConverter.hasAlpha(image) ? try? ImageConverter.flatten(image, background: [1, 1, 1]) : image
    }

    private nonisolated static func encode(_ image: CGImage, _ type: UTType, _ quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// 长图每一行有多少内容：相邻像素差得越多数值越大，空白行接近 0。
    nonisolated static func rowActivity(_ image: ImagePage) -> [Float] {
        let size = image.editedSize
        // 宽度缩到 400 左右，长度跟着缩，够判断空白了。
        let limit = Int(max(size.width, size.height) * min(1, 400 / max(size.width, 1)))
        guard let picture = edited(image, maxPixel: max(limit, 1)) else { return [] }
        let width = picture.width, height = picture.height
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return [] }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let base = context.data?.assumingMemoryBound(to: UInt8.self) else { return [] }
        return (0..<height).map { row in
            var total: Float = 0
            let line = base + row * width
            for x in 1..<max(width, 2) where x < width { total += abs(Float(line[x]) - Float(line[x - 1])) }
            return total / Float(width)
        }
    }
}

/// JPEG 里的附加信息（拍摄位置、设备、缩略图、备注）去掉，画面数据原样保留。
nonisolated enum JPEGCleaner {
    static func removingMetadata(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }
        var result = Data([0xFF, 0xD8])
        var index = 2
        while index + 3 < bytes.count {
            guard bytes[index] == 0xFF else { return nil }
            let marker = bytes[index + 1]
            if marker == 0xFF { index += 1; continue }
            // 从这里开始是画面数据，后面照抄。
            if marker == 0xDA {
                result.append(contentsOf: bytes[index...])
                return result
            }
            let length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
            guard length >= 2, index + 2 + length <= bytes.count else { return nil }
            // 留下 JFIF（E0）、色彩描述文件（E2 里的 ICC_PROFILE）、Adobe 色彩标记（EE），其他附加信息和备注去掉。
            let isColorProfile = marker == 0xE2 && bytes[(index + 4)..<min(index + 15, bytes.count)].elementsEqual(Array("ICC_PROFILE".utf8))
            if !((0xE1...0xEF).contains(marker) || marker == 0xFE) || isColorProfile || marker == 0xEE {
                result.append(contentsOf: bytes[index..<(index + 2 + length)])
            }
            index += 2 + length
        }
        return nil
    }
}
