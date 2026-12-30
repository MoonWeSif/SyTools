import AppKit
import ImageIO
import PDFKit
import Testing
import UniformTypeIdentifiers
@testable import SyTools

struct ImageEditTests {
    /// 四个角颜色不同的图，看翻转、旋转后哪个颜色在哪个角。
    private static let topLeft = CGRect(x: 0, y: 0, width: 0.2, height: 0.1)

    @Test("旋转、翻转后的位置，换算回去还是原来的", arguments: [(false, 0), (false, 1), (false, 2), (false, 3), (true, 0), (true, 1), (true, 2), (true, 3)])
    func roundTrip(flipped: Bool, rotation: Int) {
        var edit = ImageEdit()
        edit.isFlipped = flipped
        edit.rotation = rotation
        let back = edit.toOriginal(edit.toView(Self.topLeft))
        #expect(abs(back.minX - Self.topLeft.minX) < 1e-9 && abs(back.minY - Self.topLeft.minY) < 1e-9)
        #expect(abs(back.width - Self.topLeft.width) < 1e-9 && abs(back.height - Self.topLeft.height) < 1e-9)
    }

    @Test func rotateAndFlipAsSeen() {
        var edit = ImageEdit()
        edit.rotate(clockwise: true)
        // 顺时针转一下：左上角到了右上角。
        #expect(edit.toView(Self.topLeft) == CGRect(x: 0.9, y: 0, width: 0.1, height: 0.2))
        edit.flip()
        // 再把看到的画面左右翻：右上角回到左上角。
        let flipped = edit.toView(Self.topLeft)
        #expect(abs(flipped.minX) < 1e-9 && abs(flipped.minY) < 1e-9)
        edit.flip()
        edit.rotate(clockwise: false)
        #expect(edit == ImageEdit())
        edit.crop = CGRect(x: 0, y: 0, width: 0.5, height: 1)
        edit.rotate(clockwise: true)
        #expect(edit.size(from: CGSize(width: 100, height: 60)) == CGSize(width: 60, height: 50))
    }
}

struct ImagePDFLayoutTests {
    private func settings(_ change: (inout ImagePDFSettings) -> Void) -> ImagePDFSettings {
        var settings = ImagePDFSettings()
        change(&settings)
        return settings
    }

    @Test func onePerPageKeepsProportionsAndTurnsPaper() {
        let pages = ImagePDFLayout.pages([CGSize(width: 1000, height: 1400), CGSize(width: 1600, height: 900)], settings: ImagePDFSettings())
        #expect(pages.count == 2)
        #expect(pages[0].size.width < pages[0].size.height)
        #expect(pages[1].size.width > pages[1].size.height)
        for (page, ratio) in zip(pages, [1000.0 / 1400, 1600.0 / 900]) {
            let frame = page.items[0].frame
            #expect(abs(frame.width / frame.height - ratio) < 0.001)
            #expect(CGRect(origin: .zero, size: page.size).insetBy(dx: 17.9, dy: 17.9).contains(frame))
            #expect(abs(frame.midX - page.size.width / 2) < 0.01)
        }
    }

    @Test("每页几张：格子不重叠、都在页内，最后一页可以不满", arguments: [2, 4, 6, 9])
    func grid(count: Int) {
        let sizes = Array(repeating: CGSize(width: 800, height: 600), count: count + 1)
        let pages = ImagePDFLayout.pages(sizes, settings: settings { $0.perPage = count; $0.pageNumbers = true })
        #expect(pages.map(\.items.count) == [count, 1])
        #expect(pages.flatMap(\.items).map(\.image) == Array(0...count))
        for page in pages {
            let content = CGRect(x: 0, y: 0, width: page.size.width, height: page.size.height - ImagePDFLayout.pageNumberHeight + 0.01)
            for (index, item) in page.items.enumerated() {
                #expect(content.contains(item.frame))
                for other in page.items[(index + 1)...] { #expect(item.frame.intersection(other.frame).isEmpty) }
            }
        }
    }

    @Test func fillCropsToCell() {
        let page = ImagePDFLayout.pages([CGSize(width: 1000, height: 1000)], settings: settings { $0.fills = true; $0.margin = .none; $0.orientation = .portrait })[0]
        #expect(page.items[0].frame == CGRect(origin: .zero, size: page.size))
        #expect(page.items[0].source.height == 1)
        #expect(abs(page.items[0].source.width - 595.28 / 841.89) < 0.001)
        #expect(abs(page.items[0].source.midX - 0.5) < 0.001)
    }

    @Test func paperFollowsImage() {
        let pages = ImagePDFLayout.pages([CGSize(width: 800, height: 400), CGSize(width: 3200, height: 1600)], settings: settings { $0.paper = .image; $0.margin = .none })
        #expect(pages.map(\.size) == [CGSize(width: 800, height: 400), CGSize(width: 1600, height: 800)])
    }

    /// 长截图：首尾相接不漏不重，切口落在空白行上；关掉分页就缩进一页。
    @Test func tallImageIsCutAtBlankRows() {
        let size = CGSize(width: 1000, height: 8000)
        var rows = Array(repeating: Float(20), count: 800)
        for start in stride(from: 40, to: 800, by: 50) { for row in start..<(start + 6) { rows[row] = 0 } }
        let pages = ImagePDFLayout.pages([size], settings: ImagePDFSettings(), rows: [0: rows])
        #expect(pages.count >= 6)
        let cuts = pages.map { $0.items[0].source }
        #expect(cuts.first?.minY == 0)
        #expect(abs((cuts.last?.maxY ?? 0) - 1) < 1e-9)
        for (a, b) in zip(cuts, cuts.dropFirst()) {
            #expect(abs(a.maxY - b.minY) < 1e-9)
            #expect(rows[Int(a.maxY * 800)] == 0)
        }
        for page in pages { #expect(page.items[0].frame.maxY <= page.size.height - 17.9) }
        #expect(ImagePDFLayout.pages([size], settings: settings { $0.splitsTall = false }).count == 1)
        // 只比一页长一点的不切。
        #expect(ImagePDFLayout.pages([CGSize(width: 1000, height: 1800)], settings: ImagePDFSettings()).count == 1)
    }

    /// 切口避开浅色气泡：气泡里没字的行只有左右两条边（数值很小），真正的空白行是 0。
    @Test func cutAvoidsPaleBubbles() {
        var rows = Array(repeating: Float(0.09), count: 100)
        for row in 70..<74 { rows[row] = 0 }
        let cut = ImagePDFLayout.quietCut(near: 0.9, from: 0.6, in: rows)
        #expect(abs(cut - 0.72) < 0.001)
        // 整段都有内容：没有更好的地方，就在底部切。
        #expect(ImagePDFLayout.quietCut(near: 0.9, from: 0.6, in: Array(repeating: 20, count: 100)) > 0.7)
    }

    @Test func oldSettingsStillLoad() throws {
        let loaded = try JSONDecoder().decode(ImagePDFSettings.self, from: Data(#"{"paper":"a3","perPage":5,"quality":"没有这个"}"#.utf8))
        #expect(loaded.paper == .a3)
        #expect(loaded.perPage == 1)
        #expect(loaded.quality == .standard)
    }
}

struct ImagePDFRendererTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SyTools-ImagePDFTests-\(UUID().uuidString)", isDirectory: true)

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    /// 四角：左上红、右上绿、左下蓝、右下黄。
    private func corners(_ name: String, width: Int = 400, height: Int = 300, properties: [CFString: Any] = [:]) throws -> ImagePage {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let colors: [(CGFloat, CGFloat, CGColor)] = [
            (0, 1, CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)), (1, 1, CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)),
            (0, 0, CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)), (1, 0, CGColor(srgbRed: 1, green: 1, blue: 0, alpha: 1)),
        ]
        for (x, y, color) in colors {
            context.setFillColor(color)
            context.fill(CGRect(x: x * CGFloat(width) / 2, y: y * CGFloat(height) / 2, width: CGFloat(width) / 2, height: CGFloat(height) / 2))
        }
        let url = folder.appendingPathComponent(name)
        let type = try #require(UTType(filenameExtension: url.pathExtension))
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, context.makeImage()!, properties as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return try #require(ImagePDFModel.load(url))
    }

    /// PDF 里某一页图片四角的颜色：左上、右上、左下、右下。
    private func colors(_ url: URL, page number: Int = 0, frame: CGRect) throws -> String {
        let page = try #require(PDFDocument(url: url)?.page(at: number))
        let box = page.bounds(for: .mediaBox)
        let context = try #require(CGContext(data: nil, width: Int(box.width), height: Int(box.height), bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(.white)
        context.fill(box)
        page.draw(with: .mediaBox, to: context)
        let bitmap = NSBitmapImageRep(cgImage: context.makeImage()!)
        return [(0.2, 0.2), (0.8, 0.2), (0.2, 0.8), (0.8, 0.8)].map { x, y -> String in
            guard let color = bitmap.colorAt(x: Int(frame.minX + frame.width * x), y: Int(frame.minY + frame.height * y)) else { return "?" }
            let bits = [color.redComponent, color.greenComponent, color.blueComponent].map { $0 > 0.5 }
            return switch bits {
            case [true, false, false]: "红"
            case [false, true, false]: "绿"
            case [false, false, true]: "蓝"
            case [true, true, false]: "黄"
            default: "?"
            }
        }.joined()
    }

    private func settings(_ quality: ImagePDFSettings.Quality) -> ImagePDFSettings {
        var settings = ImagePDFSettings()
        settings.quality = quality
        settings.orientation = .portrait
        return settings
    }

    @Test("旋转、翻转、文件自带方向：原样放进去的 JPEG 和重新处理的结果一样", arguments: [1, 3, 6, 8, 2, 5])
    func orientation(exif: Int) async throws {
        var image = try corners("a.jpg", properties: [kCGImagePropertyOrientation: exif, kCGImageDestinationLossyCompressionQuality: 1.0])
        #expect(image.pixels == (exif >= 5 ? CGSize(width: 300, height: 400) : CGSize(width: 400, height: 300)))
        let renderer = ImagePDFRenderer()
        for step in 0..<3 {
            if step == 1 { image.edit.rotate(clockwise: true) }
            if step == 2 { image.edit.flip() }
            var results: [String] = []
            for quality in [ImagePDFSettings.Quality.original, .standard] {
                let output = folder.appendingPathComponent("\(exif)-\(step)-\(quality).pdf")
                _ = try await renderer.render([image], settings: settings(quality), title: "测试", to: output)
                results.append(try colors(output, frame: ImagePDFLayout.pages([image.editedSize], settings: settings(quality))[0].items[0].frame))
            }
            #expect(results[0] == results[1], "方向 \(exif)，第 \(step) 步")
            #expect(!results[0].contains("?"))
            if exif == 1 { #expect(results[0] == ["红绿蓝黄", "蓝红黄绿", "红蓝绿黄"][step]) }
        }
    }

    @Test func cropRemovesTheRest() async throws {
        var image = try corners("b.png")
        image.edit.crop = CGRect(x: 0, y: 0, width: 0.5, height: 0.5)
        let output = folder.appendingPathComponent("crop.pdf")
        _ = try await ImagePDFRenderer().render([image], settings: settings(.original), title: "", to: output)
        #expect(try colors(output, frame: ImagePDFLayout.pages([image.editedSize], settings: settings(.original))[0].items[0].frame) == "红红红红")
        // PDF 里嵌的图只有裁剪后的大小，裁掉的部分不在文件里。
        let document = try #require(CGPDFDocument(output as CFURL))
        #expect(document.numberOfPages == 1)
        #expect(ImagePDFRenderer.edited(image, maxPixel: 0)?.width == 200)
    }

    @Test func pagesNumbersAndTitle() async throws {
        let images = [try corners("1.png"), try corners("2.png"), try corners("长.png", width: 300, height: 3000)]
        var settings = settings(.small)
        settings.pageNumbers = true
        let output = folder.appendingPathComponent("many.pdf")
        let result = try await ImagePDFRenderer().render(images, settings: settings, title: "相册", to: output)
        let document = try #require(PDFDocument(url: output))
        #expect(result.pages[images[0].id] == 1...1)
        #expect(result.pages[images[2].id] == 3...document.pageCount)
        #expect(document.pageCount > 4)
        #expect(document.page(at: 1)?.string?.contains("2 / \(document.pageCount)") == true)
        #expect(document.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String == "相册")
    }

    /// 原画质的 JPEG 原样放进去，但位置信息要去掉。
    @Test func originalJPEGKeepsPixelsButNotLocation() async throws {
        let image = try corners("gps.jpg", properties: [
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 39.9, kCGImagePropertyGPSLatitudeRef: "N"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "SECRET-COMMENT"],
        ])
        let data = try Data(contentsOf: image.file)
        #expect(data.range(of: Data("SECRET-COMMENT".utf8)) != nil)
        let clean = try #require(JPEGCleaner.removingMetadata(data))
        #expect(clean.range(of: Data("SECRET-COMMENT".utf8)) == nil)
        let source = try #require(CGImageSourceCreateWithData(clean as CFData, nil))
        #expect((CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyGPSDictionary] == nil)
        #expect(CGImageSourceCreateImageAtIndex(source, 0, nil)?.width == 400)
        let output = folder.appendingPathComponent("gps.pdf")
        _ = try await ImagePDFRenderer().render([image], settings: settings(.original), title: "", to: output)
        #expect(try Data(contentsOf: output).range(of: Data("SECRET-COMMENT".utf8)) == nil)
    }

    @Test("灰度、文稿增强都能处理", arguments: [ImageEdit.Filter.gray, .document])
    func filters(filter: ImageEdit.Filter) throws {
        var image = try corners("c.png")
        image.edit.filter = filter
        let picture = try #require(ImagePDFRenderer.edited(image, maxPixel: 200))
        #expect(picture.width == 200)
        if filter == .gray {
            let color = try #require(NSBitmapImageRep(cgImage: picture).colorAt(x: 40, y: 40))
            #expect(abs(color.redComponent - color.greenComponent) < 0.03 && abs(color.greenComponent - color.blueComponent) < 0.03)
        }
    }
}
