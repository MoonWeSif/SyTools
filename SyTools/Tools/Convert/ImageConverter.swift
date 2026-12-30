import AppKit
import CoreGraphics
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// 一次转换要做的事。转换器把结果写到 `output`（临时位置），写完由队列移到最终位置。
nonisolated struct ConvertRequest: Sendable {
    var sources: [URL]
    var format: OutputFormat
    var output: URL
    var options: ConvertOptions
    var tools: ToolAvailability

    var source: URL { sources[0] }
}

typealias ConvertProgress = @Sendable (Double) -> Void

/// 图片：ImageIO 读写；WebP 输出交给 cwebp。原文件不动。
nonisolated enum ImageConverter {
    static func convert(_ request: ConvertRequest, progress: ConvertProgress) async throws {
        let options = request.options.image
        if request.format == .imagePDF, request.sources.count > 1 || options.mergeIntoPDF {
            try mergeIntoPDF(request.sources, output: request.output, options: options)
            return
        }
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithURL(request.source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else {
            throw ConvertError.unreadable("读不了这张图片")
        }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        var image = try decode(source, index: index, resize: options.resize)
        progress(0.4)

        let format = resolvedFormat(request.format, source: source)
        let outputType = try utType(for: format, source: source)

        // 不支持透明的格式：透明处填背景色。
        if !supportsAlpha(outputType), hasAlpha(image) {
            image = try flatten(image, background: options.background)
        }
        if options.convertToSRGB, let converted = convert(image, to: CGColorSpace(name: CGColorSpace.sRGB)!) {
            image = converted
        }
        try Task.checkCancellation()

        if format == .webp {
            try await writeWebP(image, sourceMetadata: CGImageSourceCopyMetadataAtIndex(source, index, nil), request: request)
            progress(1)
            return
        }

        let metadata = adjustedMetadata(CGImageSourceCopyMetadataAtIndex(source, index, nil), policy: options.metadata, image: image)
        guard let destination = CGImageDestinationCreateWithURL(request.output as CFURL, outputType.identifier as CFString, imageCount(for: format), nil) else {
            throw ConvertError.unsupported("系统写不了 \(format.title)")
        }
        var properties: [CFString: Any] = [:]
        if isLossy(outputType) { properties[kCGImageDestinationLossyCompressionQuality] = Double(options.quality) / 100 }

        switch format {
        case .ico, .icns:
            // 图标：一张图写好几种尺寸（ICO 最大 256，ICNS 最大 1024），补成正方形。
            let sizes = format == .ico ? [256, 128, 64, 48, 32, 16] : [1024, 512, 256, 128, 64, 32, 16]
            for size in sizes {
                guard let icon = squareIcon(image, size: size) else { continue }
                CGImageDestinationAddImage(destination, icon, nil)
            }
        default:
            if let metadata {
                CGImageDestinationAddImageAndMetadata(destination, image, metadata, properties as CFDictionary)
            } else {
                CGImageDestinationAddImage(destination, image, properties as CFDictionary)
            }
        }
        guard CGImageDestinationFinalize(destination) else { throw ConvertError.failed("写入 \(format.title) 失败") }
        progress(1)
    }

    // MARK: - 解码、缩放、转正

    /// 解码成按方向转正、按需缩小的图。不会放大。
    static func decode(_ source: CGImageSource, index: Int, resize: ImageResize) throws -> CGImage {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        let longEdge = max(width, height)
        var target = longEdge
        switch resize {
        case .original: break
        case let .longEdge(pixels): target = min(longEdge, pixels)
        case let .percent(value): target = max(1, longEdge * max(1, min(100, value)) / 100)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(target, 1),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        if longEdge > 0, let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) {
            return image
        }
        guard let image = CGImageSourceCreateImageAtIndex(source, index, nil) else { throw ConvertError.unreadable("读不了这张图片") }
        return image
    }

    /// 「保持原格式」：原来的格式能写就用原来的，不能写（RAW、WebP……）就用 JPEG。
    static func resolvedFormat(_ format: OutputFormat, source: CGImageSource) -> OutputFormat {
        guard format == .keepImage else { return format }
        let type = (CGImageSourceGetType(source) as String?).flatMap(UTType.init)
        let writable = Set(CGImageDestinationCopyTypeIdentifiers() as? [String] ?? [])
        if let type, writable.contains(type.identifier), !type.conforms(to: .rawImage) {
            return OutputFormat(id: "image.keep.\(type.identifier)", title: type.localizedDescription ?? "原格式",
                                fileExtension: type.preferredFilenameExtension ?? "", category: .image)
        }
        return .jpeg
    }

    static func utType(for format: OutputFormat, source: CGImageSource) throws -> UTType {
        if format.id.hasPrefix("image.keep."), let type = UTType(String(format.id.dropFirst("image.keep.".count))) { return type }
        switch format {
        case .jpeg: return .jpeg
        case .png, .webp: return .png
        case .heic: return .heic
        case .avif: return UTType("public.avif") ?? .heic
        case .tiff: return .tiff
        case .gif: return .gif
        case .bmp: return .bmp
        case .ico: return .ico
        case .icns: return .icns
        case .imagePDF: return .pdf
        default: throw ConvertError.unsupported("图片不能转成 \(format.title)")
        }
    }

    private static func imageCount(for format: OutputFormat) -> Int {
        switch format {
        case .ico: 6
        case .icns: 7
        default: 1
        }
    }

    static func supportsAlpha(_ type: UTType) -> Bool {
        ![UTType.jpeg, .bmp].contains { type.conforms(to: $0) }
    }

    static func isLossy(_ type: UTType) -> Bool {
        [UTType.jpeg, .heic, UTType("public.avif") ?? .heic].contains { type.conforms(to: $0) }
    }

    static func hasAlpha(_ image: CGImage) -> Bool {
        ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
    }

    /// 透明处填成背景色（转 JPEG、BMP 时）。
    static func flatten(_ image: CGImage, background: [Double]) throws -> CGImage {
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw ConvertError.failed("处理透明背景失败")
        }
        let rgb = background.count == 3 ? background : [1, 1, 1]
        context.setFillColor(CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [rgb[0], rgb[1], rgb[2], 1])!)
        context.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let flattened = context.makeImage() else { throw ConvertError.failed("处理透明背景失败") }
        return flattened
    }

    /// 转成指定色彩空间（转 sRGB，给网页用）。
    static func convert(_ image: CGImage, to space: CGColorSpace) -> CGImage? {
        let info = hasAlpha(image) ? CGImageAlphaInfo.premultipliedLast : CGImageAlphaInfo.noneSkipLast
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: info.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }

    /// 图标：缩放到 size×size 以内，居中放在透明的正方形里。
    static func squareIcon(_ image: CGImage, size: Int) -> CGImage? {
        guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let scale = min(Double(size) / Double(image.width), Double(size) / Double(image.height))
        let width = Double(image.width) * scale, height = Double(image.height) * scale
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: (Double(size) - width) / 2, y: (Double(size) - height) / 2, width: width, height: height))
        return context.makeImage()
    }

    // MARK: - 元数据

    static let locationXMPPaths = [
        "photoshop:City", "photoshop:State", "photoshop:Country", "Iptc4xmpCore:Location", "Iptc4xmpCore:CountryCode",
        "Iptc4xmpExt:LocationCreated", "Iptc4xmpExt:LocationShown",
    ]

    /// 按设置处理元数据：全部保留、去掉位置、全部去掉。像素已经转正，方向一律写成 1，尺寸改成新的。
    static func adjustedMetadata(_ metadata: CGImageMetadata?, policy: MetadataPolicy, image: CGImage) -> CGImageMetadata? {
        guard policy != .removeAll, let metadata, let mutable = CGImageMetadataCreateMutableCopy(metadata) else { return nil }
        if policy == .removeLocation {
            let tags = CGImageMetadataCopyTags(mutable) as? [CGImageMetadataTag] ?? []
            for tag in tags {
                guard let prefix = CGImageMetadataTagCopyPrefix(tag) as String?, let name = CGImageMetadataTagCopyName(tag) as String? else { continue }
                let path = "\(prefix):\(name)"
                // exif:GPS…（坐标、海拔、时间）和 exifEX:GPSHPositioningError 都算位置。
                if (prefix.hasPrefix("exif") && name.hasPrefix("GPS")) || locationXMPPaths.contains(path) {
                    CGImageMetadataRemoveTagWithPath(mutable, nil, path as CFString)
                }
            }
        }
        CGImageMetadataSetValueWithPath(mutable, nil, "tiff:Orientation" as CFString, "1" as CFString)
        CGImageMetadataSetValueWithPath(mutable, nil, "exif:PixelXDimension" as CFString, "\(image.width)" as CFString)
        CGImageMetadataSetValueWithPath(mutable, nil, "exif:PixelYDimension" as CFString, "\(image.height)" as CFString)
        return mutable
    }

    // MARK: - PDF、WebP

    /// 多张图合成一个 PDF：按顺序每张一页，页面大小等于图片（72 DPI 下的点数，长边超过 1600 点的按比例缩到 A3 左右）。
    static func mergeIntoPDF(_ sources: [URL], output: URL, options: ImageOptions) throws {
        let document = PDFDocument()
        for url in sources {
            try Task.checkCancellation()
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else { continue }
            let image = try decode(source, index: CGImageSourceGetPrimaryImageIndex(source), resize: options.resize)
            var size = NSSize(width: image.width, height: image.height)
            let longest = max(size.width, size.height)
            if longest > 1600 { size = NSSize(width: size.width * 1600 / longest, height: size.height * 1600 / longest) }
            let nsImage = NSImage(cgImage: image, size: size)
            if let page = PDFPage(image: nsImage) { document.insert(page, at: document.pageCount) }
        }
        guard document.pageCount > 0 else { throw ConvertError.unreadable("这些文件里没有能读的图片") }
        guard document.write(to: output) else { throw ConvertError.failed("写入 PDF 失败") }
    }

    /// WebP：先写一张无损 PNG（带元数据），再用 cwebp 压成 WebP。
    static func writeWebP(_ image: CGImage, sourceMetadata: CGImageMetadata?, request: ConvertRequest) async throws {
        guard let cwebp = request.tools.path(.cwebp) else { throw ConvertError.needsTool(.cwebp) }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("sytools-webp-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let destination = CGImageDestinationCreateWithURL(temporary as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw ConvertError.failed("准备 WebP 失败")
        }
        let policy = request.options.image.metadata
        if let metadata = adjustedMetadata(sourceMetadata, policy: policy, image: image) {
            CGImageDestinationAddImageAndMetadata(destination, image, metadata, nil)
        } else {
            CGImageDestinationAddImage(destination, image, nil)
        }
        guard CGImageDestinationFinalize(destination) else { throw ConvertError.failed("准备 WebP 失败") }
        let metadata = policy == .removeAll ? "icc" : (policy == .removeLocation ? "icc,xmp" : "all")
        do {
            _ = try await ProcessRunner.run(cwebp, ["-quiet", "-q", String(request.options.image.quality), "-metadata", metadata,
                                                    temporary.path, "-o", request.output.path])
        } catch let failure as ProcessRunner.Failure {
            throw ConvertError.failed("cwebp 转换失败：\(failure.message)")
        }
    }
}
