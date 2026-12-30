import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 一张照片读出来的全部信息（只读，不改文件）。
nonisolated struct PhotoMetadata: Sendable {
    struct FileInfo: Sendable {
        var name: String
        var path: String
        var size: Int64?
        var typeIdentifier: String?
        var typeDescription: String?
        var created: Date?
        var modified: Date?
    }

    /// 一个 XMP 标签：前缀（dc、xmp、crs……）、名字、命名空间和值（结构、列表展开成值树）。
    struct XMPTag: Sendable {
        var prefix: String
        var name: String
        var namespace: String
        var value: MetaValue
    }

    /// 附带的图像：深度图、人像遮罩、HDR 增益图……
    struct AuxiliaryImage: Sendable {
        var type: String
        var width: Int?
        var height: Int?
        var metadataCount: Int
    }

    /// 文件里除主图以外的图像（HEIC 多图、连拍、动图的帧）。
    struct ImageInfo: Sendable {
        var index: Int
        var width: Int?
        var height: Int?
    }

    /// 透明情况：有没有透明通道，有多少像素真的透明。
    /// AI 生成的图常常把「透明」画成棋盘格，看图分辨不出来，这里数像素。
    struct Transparency: Sendable, Equatable {
        var hasAlphaChannel: Bool
        /// 完全透明（alpha = 0）的像素比例。
        var clearFraction: Double
        /// 半透明（0 < alpha < 255）的像素比例。
        var translucentFraction: Double
        /// 图太大时按缩小后的图统计（比例是近似值）。
        var isApproximate: Bool
    }

    /// 色彩描述文件（ICC）的头信息。
    struct ICCInfo: Sendable {
        var size: Int
        var version: String
        var deviceClass: String
        var colorSpace: String
        var connectionSpace: String
        var created: Date?
        var platform: String?
        var creator: String?
    }

    var url: URL
    var file: FileInfo
    /// 系统认出的格式（public.heic……）；不是图片时为 nil。
    var containerType: String?
    var imageCount: Int
    var primaryIndex: Int
    /// 主图的全部属性（顶层：尺寸、色彩……；各分组：{Exif}、{GPS}、{TIFF}……）。
    var properties: [MetaEntry]
    /// 文件级属性（文件大小、能否动画……）。
    var fileProperties: [MetaEntry]
    var xmp: [XMPTag]
    var auxiliary: [AuxiliaryImage]
    var otherImages: [ImageInfo]
    /// 文件里自带的缩略图（EXIF 缩略图等）的尺寸。
    var embeddedThumbnail: (width: Int, height: Int)?
    var icc: ICCInfo?
    var transparency: Transparency?
    var c2pa: C2PAReport?
    /// 读不了时的原因（不是图片、文件打不开）。
    var readError: String?

    /// 某个分组（例如 "{Exif}"）。
    func group(_ key: String) -> MetaValue? {
        properties.first { $0.key == key }?.value
    }

    /// 顶层或分组里的值：value("PixelWidth")、value("ExposureTime", in: "{Exif}")。
    func value(_ key: String, in group: String? = nil) -> MetaValue? {
        guard let group else { return properties.first { $0.key == key }?.value }
        return self.group(group)?[key]
    }
}

/// 用系统的图像框架（ImageIO）读照片信息。在后台调用；只读，不改文件。
nonisolated enum PhotoMetadataReader {
    static func read(_ url: URL) -> PhotoMetadata {
        let file = fileInfo(url)
        var metadata = PhotoMetadata(
            url: url, file: file, containerType: nil, imageCount: 0, primaryIndex: 0,
            properties: [], fileProperties: [], xmp: [], auxiliary: [], otherImages: [],
            embeddedThumbnail: nil, icc: nil, transparency: nil, c2pa: nil, readError: nil
        )
        // 不让系统缓存解码后的图像：只读信息。
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              let type = CGImageSourceGetType(source) as String?,
              CGImageSourceGetCount(source) > 0
        else {
            metadata.readError = FileManager.default.isReadableFile(atPath: url.path)
                ? "这个文件不是系统能识别的图片。"
                : "读不了这个文件（没有权限，或者文件已经不在了）。"
            metadata.c2pa = C2PAReader.read(url)
            return metadata
        }
        let count = CGImageSourceGetCount(source)
        let primary = min(CGImageSourceGetPrimaryImageIndex(source), count - 1)
        metadata.containerType = type
        metadata.imageCount = count
        metadata.primaryIndex = primary
        metadata.properties = MetaEntry.sorted(CGImageSourceCopyPropertiesAtIndex(source, primary, nil) as? [String: Any] ?? [:])
        metadata.fileProperties = MetaEntry.sorted(CGImageSourceCopyProperties(source, nil) as? [String: Any] ?? [:])
        metadata.xmp = xmpTags(source, index: primary)
        metadata.auxiliary = auxiliaryImages(source, index: primary)
        metadata.otherImages = (0..<count).filter { $0 != primary }.prefix(200).map { index in
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any] ?? [:]
            return PhotoMetadata.ImageInfo(
                index: index,
                width: properties[kCGImagePropertyPixelWidth as String] as? Int,
                height: properties[kCGImagePropertyPixelHeight as String] as? Int
            )
        }
        metadata.embeddedThumbnail = embeddedThumbnail(source, index: primary)
        metadata.icc = iccInfo(source, index: primary)
        metadata.transparency = transparency(source, index: primary)
        metadata.c2pa = C2PAReader.read(url)
        return metadata
    }

    /// 解码出像素数 alpha。没有透明通道的图（JPEG、RAW……）不解码，直接返回。
    /// 不超过 4096×4096 的按原尺寸数（准确）；更大的缩到 2048 再数（近似）。
    static func transparency(_ source: CGImageSource, index: Int) -> PhotoMetadata.Transparency? {
        guard let image = CGImageSourceCreateImageAtIndex(source, index, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        guard ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo) else {
            return PhotoMetadata.Transparency(hasAlphaChannel: false, clearFraction: 0, translucentFraction: 0, isApproximate: false)
        }
        var drawn = image
        var isApproximate = false
        if image.width * image.height > 4096 * 4096 {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 2048]
            guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else { return nil }
            drawn = thumbnail
            isApproximate = true
        }
        let width = drawn.width, height = drawn.height
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let counted: (clear: Int, translucent: Int)? = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.clear(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(drawn, in: CGRect(x: 0, y: 0, width: width, height: height))
            var clear = 0, translucent = 0
            var offset = 3
            while offset < buffer.count {
                let alpha = buffer[offset]
                if alpha == 0 { clear += 1 } else if alpha < 255 { translucent += 1 }
                offset += 4
            }
            return (clear, translucent)
        }
        guard let counted else { return nil }
        let total = Double(width * height)
        return PhotoMetadata.Transparency(
            hasAlphaChannel: true,
            clearFraction: Double(counted.clear) / total,
            translucentFraction: Double(counted.translucent) / total,
            isApproximate: isApproximate
        )
    }

    /// 窗口里显示的预览图（长边不超过 maxPixels，按方向转正）。
    static func preview(_ url: URL, maxPixels: Int = 1600) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), options as CFDictionary)
    }

    // MARK: -

    private static func fileInfo(_ url: URL) -> PhotoMetadata.FileInfo {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .totalFileSizeKey, .contentTypeKey, .creationDateKey, .contentModificationDateKey])
        let type = values?.contentType
        return PhotoMetadata.FileInfo(
            name: url.lastPathComponent,
            path: url.path,
            size: (values?.totalFileSize ?? values?.fileSize).map(Int64.init),
            typeIdentifier: type?.identifier,
            typeDescription: type?.localizedDescription,
            created: values?.creationDate,
            modified: values?.contentModificationDate
        )
    }

    private static func xmpTags(_ source: CGImageSource, index: Int) -> [PhotoMetadata.XMPTag] {
        guard let metadata = CGImageSourceCopyMetadataAtIndex(source, index, nil),
              let tags = CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag] else { return [] }
        return tags.compactMap { tag in
            guard let name = CGImageMetadataTagCopyName(tag) as String? else { return nil }
            return PhotoMetadata.XMPTag(
                prefix: CGImageMetadataTagCopyPrefix(tag) as String? ?? "",
                name: name,
                namespace: CGImageMetadataTagCopyNamespace(tag) as String? ?? "",
                value: xmpValue(tag)
            )
        }
    }

    /// XMP 的值：字符串，或者由子标签组成的列表 / 结构。
    private static func xmpValue(_ tag: CGImageMetadataTag) -> MetaValue {
        guard let raw = CGImageMetadataTagCopyValue(tag) else { return .string("") }
        if let string = raw as? String { return .string(string) }
        if let array = raw as? [CGImageMetadataTag] { return .array(array.map(xmpValue)) }
        if let dictionary = raw as? [String: CGImageMetadataTag] {
            return .dictionary(dictionary.map { MetaEntry(key: $0.key, value: xmpValue($0.value)) }
                .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending })
        }
        return .from(raw)
    }

    static let auxiliaryTypes: [CFString] = [
        kCGImageAuxiliaryDataTypeDepth,
        kCGImageAuxiliaryDataTypeDisparity,
        kCGImageAuxiliaryDataTypePortraitEffectsMatte,
        kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte,
        kCGImageAuxiliaryDataTypeSemanticSegmentationHairMatte,
        kCGImageAuxiliaryDataTypeSemanticSegmentationTeethMatte,
        kCGImageAuxiliaryDataTypeSemanticSegmentationGlassesMatte,
        kCGImageAuxiliaryDataTypeSemanticSegmentationSkyMatte,
        kCGImageAuxiliaryDataTypeHDRGainMap,
        kCGImageAuxiliaryDataTypeISOGainMap,
    ]

    private static func auxiliaryImages(_ source: CGImageSource, index: Int) -> [PhotoMetadata.AuxiliaryImage] {
        auxiliaryTypes.compactMap { type in
            guard let info = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, index, type) as? [String: Any] else { return nil }
            let description = info[kCGImageAuxiliaryDataInfoDataDescription as String] as? [String: Any]
            let metadataCount = (info[kCGImageAuxiliaryDataInfoMetadata as String]).map { metadata in
                (CGImageMetadataCopyTags(metadata as! CGImageMetadata) as? [Any])?.count ?? 0
            } ?? 0
            return PhotoMetadata.AuxiliaryImage(
                type: type as String,
                width: description?["Width"] as? Int,
                height: description?["Height"] as? Int,
                metadataCount: metadataCount
            )
        }
    }

    private static func embeddedThumbnail(_ source: CGImageSource, index: Int) -> (width: Int, height: Int)? {
        // 只取文件里自带的缩略图，没有就算了（不从原图生成）。
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailFromImageAlways: false,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else { return nil }
        return (thumbnail.width, thumbnail.height)
    }

    private static func iccInfo(_ source: CGImageSource, index: Int) -> PhotoMetadata.ICCInfo? {
        // 创建 CGImage 不会立即解码，只为拿到色彩空间里的 ICC 数据。
        guard let image = CGImageSourceCreateImageAtIndex(source, index, [kCGImageSourceShouldCache: false] as CFDictionary),
              let data = image.colorSpace?.copyICCData() as Data? else { return nil }
        return parseICCHeader(data)
    }

    /// ICC 文件头（前 128 字节）：大小、版本、设备类别、色彩空间、创建时间、平台、创建者。
    static func parseICCHeader(_ data: Data) -> PhotoMetadata.ICCInfo? {
        guard data.count >= 128 else { return nil }
        let bytes = [UInt8](data.prefix(128))
        func u32(_ offset: Int) -> UInt32 { bytes[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) } }
        func u16(_ offset: Int) -> Int { Int(bytes[offset]) << 8 | Int(bytes[offset + 1]) }
        func signature(_ offset: Int) -> String? {
            let text = String(bytes: bytes[offset..<offset + 4], encoding: .ascii)?.trimmingCharacters(in: .whitespaces.union(.controlCharacters))
            return (text?.isEmpty ?? true) ? nil : text
        }
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(identifier: "UTC")
        (components.year, components.month, components.day) = (u16(24), u16(26), u16(28))
        (components.hour, components.minute, components.second) = (u16(30), u16(32), u16(34))
        return PhotoMetadata.ICCInfo(
            size: Int(u32(0)),
            version: "\(bytes[8]).\(bytes[9] >> 4)" + ((bytes[9] & 0x0F) > 0 ? ".\(bytes[9] & 0x0F)" : ""),
            deviceClass: signature(12) ?? "",
            colorSpace: signature(16) ?? "",
            connectionSpace: signature(20) ?? "",
            created: components.year.map { $0 > 1900 } == true ? components.date : nil,
            platform: signature(40),
            creator: signature(80)
        )
    }
}
