import AppKit
import AVFoundation
import Foundation
import ImageIO
import PDFKit
import Testing
import UniformTypeIdentifiers
@testable import SyTools

/// 每个测试一个临时文件夹，测完删掉。
private final class Sandbox {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sytools-convert-\(UUID().uuidString)", isDirectory: true)
    init() { try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: folder) }
    func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
}

private func request(_ source: URL, _ format: OutputFormat, output: URL, options: ConvertOptions = ConvertOptions(),
                     tools: ToolAvailability = ToolAvailability(), sources: [URL]? = nil) -> ConvertRequest {
    ConvertRequest(sources: sources ?? [source], format: format, output: output, options: options, tools: tools)
}

private let noProgress: ConvertProgress = { _ in }

// MARK: - 素材

/// 400×300，左半边透明（可选），带 EXIF 和 GPS，方向可设。
private func makeImage(_ url: URL, type: UTType = .png, alpha: Bool = true, orientation: Int = 1, gps: Bool = true) throws {
    let context = try #require(CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: (alpha ? CGImageAlphaInfo.premultipliedLast : CGImageAlphaInfo.noneSkipLast).rawValue))
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
    if alpha { context.clear(CGRect(x: 0, y: 0, width: 200, height: 300)) }
    let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
    var properties: [CFString: Any] = [
        kCGImagePropertyOrientation: orientation,
        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "TestMaker", kCGImagePropertyTIFFOrientation: orientation],
        kCGImagePropertyExifDictionary: [kCGImagePropertyExifFNumber: 2.8],
    ]
    if gps {
        properties[kCGImagePropertyGPSDictionary] = [kCGImagePropertyGPSLatitude: 31.23, kCGImagePropertyGPSLatitudeRef: "N",
                                                     kCGImagePropertyGPSLongitude: 121.47, kCGImagePropertyGPSLongitudeRef: "E"]
    }
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), properties as CFDictionary)
    #expect(CGImageDestinationFinalize(destination))
}

private func imageInfo(_ url: URL) -> (width: Int, height: Int, properties: [String: Any], type: String?) {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return (0, 0, [:], nil) }
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] ?? [:]
    return (properties["PixelWidth"] as? Int ?? 0, properties["PixelHeight"] as? Int ?? 0, properties, CGImageSourceGetType(source) as String?)
}

/// 2 秒立体声 440 Hz 正弦波。
private func makeWAV(_ url: URL, seconds: Double = 2) throws {
    let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 2, interleaved: false))
    let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2,
                                                          AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false],
                               commonFormat: .pcmFormatFloat32, interleaved: false)
    let frames = AVAudioFrameCount(44_100 * seconds)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    buffer.frameLength = frames
    for channel in 0..<2 {
        let data = buffer.floatChannelData![channel]
        for index in 0..<Int(frames) { data[index] = Float(sin(2 * .pi * 440 * Double(index) / 44_100)) * 0.3 }
    }
    try file.write(from: buffer)
}

/// 2 秒 30 帧 320×240 的 H.264 视频，带声音（可选）。
private func makeVideo(_ url: URL, seconds: Int = 2, withAudio: Bool = true) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 240])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 240,
    ])
    input.expectsMediaDataInRealTime = true
    writer.add(input)
    var audioInput: AVAssetWriterInput?
    if withAudio {
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000])
        audio.expectsMediaDataInRealTime = true
        writer.add(audio)
        audioInput = audio
    }
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)
    // 画面和声音每 0.1 秒交替写：写入器要求两路交错，一路领先太多会停下来等另一路。
    let rate = 44_100
    let chunk = rate / 10
    for step in 0..<(seconds * 10) {
        if let audioInput {
            while !audioInput.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var description = AudioStreamBasicDescription(mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
                                                          mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                                                          mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
            var format: CMAudioFormatDescription?
            CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: chunk * 2, blockAllocator: nil, customBlockSource: nil,
                                               offsetToData: 0, dataLength: chunk * 2, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
            CMBlockBufferFillDataBytes(with: 0, blockBuffer: block!, offsetIntoDestination: 0, dataLength: chunk * 2)
            var sample: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: format!, sampleCount: chunk,
                                                                 presentationTimeStamp: CMTime(value: CMTimeValue(step * chunk), timescale: CMTimeScale(rate)),
                                                                 packetDescriptions: nil, sampleBufferOut: &sample)
            audioInput.append(sample!)
        }
        for frame in (step * 3)..<((step + 1) * 3) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            let pixel = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixel, [])
            memset(CVPixelBufferGetBaseAddress(pixel), Int32(frame * 4 % 255), CVPixelBufferGetDataSize(pixel))
            CVPixelBufferUnlockBaseAddress(pixel, [])
            adaptor.append(pixel, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
        }
    }
    input.markAsFinished()
    audioInput?.markAsFinished()
    await writer.finishWriting()
    #expect(writer.status == .completed)
}

private func duration(_ url: URL) async -> Double {
    (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
}

// MARK: - 测试

@Suite("格式转换：命名和识别")
struct ConvertNamingTests {
    @Test func neverOverwritesAndAvoidsReservedNames() throws {
        let box = Sandbox()
        let source = box.url("photo.heic")
        try Data().write(to: source)
        #expect(OutputNamer.destination(for: source, fileExtension: "jpg", folder: nil).lastPathComponent == "photo.jpg")
        try Data().write(to: box.url("photo.jpg"))
        #expect(OutputNamer.destination(for: source, fileExtension: "jpg", folder: nil).lastPathComponent == "photo 2.jpg")
        let reserved: Set<String> = [box.url("photo 2.jpg").standardizedFileURL.path]
        #expect(OutputNamer.destination(for: source, fileExtension: "jpg", folder: nil, reserved: reserved).lastPathComponent == "photo 3.jpg")
        // 保持原格式（扩展名相同）：不能用原文件的名字。
        #expect(OutputNamer.destination(for: source, fileExtension: "heic", folder: nil).lastPathComponent == "photo 2.heic")
        // 指定文件夹
        let other = box.url("out")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        #expect(OutputNamer.destination(for: source, fileExtension: "jpg", folder: other).deletingLastPathComponent().lastPathComponent == "out")
    }

    @Test func classifiesFiles() {
        func category(_ name: String) -> ConvertCategory? { InputClassifier.category(of: URL(fileURLWithPath: "/tmp/\(name)")) }
        #expect(category("a.heic") == .image)
        #expect(category("a.webp") == .image)
        #expect(category("a.mov") == .video)
        #expect(category("a.mkv") == .video)
        #expect(category("a.mp3") == .audio)
        #expect(category("a.ogg") == .audio)
        #expect(category("a.docx") == .document)
        #expect(category("a.md") == .document)
        #expect(category("a.pdf") == .document)
        #expect(category("a.zip") == nil)
        #expect(InputClassifier.formats(for: URL(fileURLWithPath: "/tmp/a.pdf"), category: .document) == [.txt, .pdfPages])
        #expect(!InputClassifier.formats(for: URL(fileURLWithPath: "/tmp/a.docx"), category: .document).contains(.docx))
    }

    @Test func scaledSizesNeverUpscale() {
        #expect(FFmpeg.scaledSize(width: 1920, height: 1080, shortEdge: 720) == (1280, 720))
        #expect(FFmpeg.scaledSize(width: 1080, height: 1920, shortEdge: 720) == (720, 1280))
        #expect(FFmpeg.scaledSize(width: 640, height: 480, shortEdge: 1080) == (640, 480))
        #expect(VideoConverter.encodedSize(natural: CGSize(width: 1920, height: 1080), transform: .identity, shortEdge: 720) == CGSize(width: 1280, height: 720))
        // 竖拍（旋转 90°）按显示方向的短边算。
        let rotated = CGAffineTransform(rotationAngle: .pi / 2)
        #expect(VideoConverter.encodedSize(natural: CGSize(width: 1920, height: 1080), transform: rotated, shortEdge: 720) == CGSize(width: 1280, height: 720))
        #expect(VideoConverter.bitrate(size: CGSize(width: 1920, height: 1080), fps: 30, compression: .balanced, codec: .h264) == 4_354_560)
    }
}

@Suite("格式转换：图片")
struct ImageConvertTests {
    @Test func transparentPNGToJPEGFillsWhite() async throws {
        let box = Sandbox()
        let source = box.url("alpha.png")
        try makeImage(source)
        let output = box.url("out.jpg")
        try await ImageConverter.convert(request(source, .jpeg, output: output), progress: noProgress)
        let info = imageInfo(output)
        #expect(info.type == "public.jpeg")
        #expect(info.width == 400 && info.height == 300)
        // 左半边原来透明，现在是白色。
        let image = try #require(NSImage(contentsOf: output)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let rep = NSBitmapImageRep(cgImage: image)
        let color = try #require(rep.colorAt(x: 50, y: 150)?.usingColorSpace(.sRGB))
        #expect(color.redComponent > 0.95 && color.greenComponent > 0.95 && color.blueComponent > 0.95)
        // 元数据默认保留
        #expect((info.properties["{TIFF}"] as? [String: Any])?["Make"] as? String == "TestMaker")
        #expect(info.properties["{GPS}"] != nil)
    }

    @Test func formatsResizeMetadataAndOrientation() async throws {
        let box = Sandbox()
        let source = box.url("photo.jpg")
        try makeImage(source, type: .jpeg, alpha: false, orientation: 6)
        for format in [OutputFormat.heic, .avif, .png, .tiff, .gif, .bmp] {
            let output = box.url("out.\(format.fileExtension)")
            try await ImageConverter.convert(request(source, format, output: output), progress: noProgress)
            #expect(imageInfo(output).width > 0, "\(format.title) 没写出来")
        }
        // 方向 6：像素转正（宽高对调），方向写成 1。
        var options = ConvertOptions()
        options.image.resize = .longEdge(200)
        options.image.metadata = .removeLocation
        let output = box.url("small.jpg")
        try await ImageConverter.convert(request(source, .jpeg, output: output, options: options), progress: noProgress)
        let info = imageInfo(output)
        #expect(info.width == 150 && info.height == 200)
        #expect(info.properties["Orientation"] as? Int ?? 1 == 1)
        #expect(info.properties["{GPS}"] == nil)
        #expect((info.properties["{TIFF}"] as? [String: Any])?["Make"] as? String == "TestMaker")
        // 全部去掉
        options.image.metadata = .removeAll
        let bare = box.url("bare.jpg")
        try await ImageConverter.convert(request(source, .jpeg, output: bare, options: options), progress: noProgress)
        #expect((imageInfo(bare).properties["{TIFF}"] as? [String: Any])?["Make"] == nil)
    }

    @Test func iconsPDFAndKeepFormat() async throws {
        let box = Sandbox()
        let first = box.url("a.png"), second = box.url("b.png")
        try makeImage(first)
        try makeImage(second, alpha: false)
        let pdf = box.url("merged.pdf")
        try await ImageConverter.convert(request(first, .imagePDF, output: pdf, sources: [first, second]), progress: noProgress)
        #expect(PDFDocument(url: pdf)?.pageCount == 2)
        for format in [OutputFormat.ico, .icns] {
            let output = box.url("icon.\(format.fileExtension)")
            try await ImageConverter.convert(request(first, format, output: output), progress: noProgress)
            #expect((try? Data(contentsOf: output).count) ?? 0 > 0, "\(format.title) 没写出来")
        }
        // 保持原格式：PNG 还是 PNG。
        let keep = box.url("keep.png")
        try await ImageConverter.convert(request(first, .keepImage, output: keep), progress: noProgress)
        #expect(imageInfo(keep).type == "public.png")
    }

    @Test func webpNeedsCwebp() async throws {
        let box = Sandbox()
        let source = box.url("a.png")
        try makeImage(source)
        await #expect(throws: ConvertError.self) {
            try await ImageConverter.convert(request(source, .webp, output: box.url("a.webp")), progress: noProgress)
        }
        let tools = ToolAvailability.detect()
        if tools.has(.cwebp) {
            let output = box.url("b.webp")
            try await ImageConverter.convert(request(source, .webp, output: output, tools: tools), progress: noProgress)
            #expect(imageInfo(output).type == "org.webmproject.webp")
            #expect(imageInfo(output).width == 400)
        }
    }
}

@Suite("格式转换：音频", .serialized)
struct AudioConvertTests {
    @Test func systemFormats() async throws {
        let box = Sandbox()
        let source = box.url("tone.wav")
        try makeWAV(source)
        for format in [OutputFormat.m4aAAC, .m4aALAC, .wav, .aiff, .flac] {
            let output = box.url("out-\(format.id).\(format.fileExtension)")
            try await AudioConverter.convert(request(source, format, output: output), progress: noProgress)
            let file = try AVAudioFile(forReading: output)
            let seconds = Double(file.length) / file.fileFormat.sampleRate
            #expect(abs(seconds - 2) < 0.1, "\(format.title) 时长 \(seconds)")
        }
        // 单声道、48 kHz
        var options = ConvertOptions()
        options.audio.mono = true
        options.audio.sampleRate = 48_000
        let mono = box.url("mono.m4a")
        try await AudioConverter.convert(request(source, .m4aAAC, output: mono, options: options), progress: noProgress)
        let file = try AVAudioFile(forReading: mono)
        #expect(file.fileFormat.channelCount == 1)
        #expect(file.fileFormat.sampleRate == 48_000)
    }

    @Test func mp3NeedsFFmpeg() async throws {
        let box = Sandbox()
        let source = box.url("tone.wav")
        try makeWAV(source)
        await #expect(throws: ConvertError.self) {
            try await AudioConverter.convert(request(source, .mp3, output: box.url("a.mp3")), progress: noProgress)
        }
        let tools = ToolAvailability.detect()
        if tools.has(.ffmpeg) {
            let output = box.url("b.mp3")
            let reports = ProgressLog()
            try await AudioConverter.convert(request(source, .mp3, output: output, tools: tools), progress: { reports.add($0) })
            #expect(abs(await duration(output) - 2) < 0.15)
            #expect(reports.values.last == 1)
        }
    }
}

/// 收集进度（测试用）。
private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Double] = []
    func add(_ value: Double) { lock.lock(); storage.append(value); lock.unlock() }
    var values: [Double] { lock.lock(); defer { lock.unlock() }; return storage }
}

@Suite("格式转换：视频", .serialized)
struct VideoConvertTests {
    @Test func transcodesAndMakesGIF() async throws {
        let box = Sandbox()
        let source = box.url("clip.mov")
        try await makeVideo(source)
        var options = ConvertOptions()
        options.video.resolution = .fullHD // 不放大
        for format in [OutputFormat.mp4H264, .movHEVC] {
            let output = box.url("out-\(format.id).\(format.fileExtension)")
            let reports = ProgressLog()
            try await VideoConverter.convert(request(source, format, output: output, options: options), progress: { reports.add($0) })
            let asset = AVURLAsset(url: output)
            let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
            #expect(try await track.load(.naturalSize) == CGSize(width: 320, height: 240))
            #expect(abs(await duration(output) - 2) < 0.15)
            #expect(try await asset.loadTracks(withMediaType: .audio).count == 1)
            #expect(reports.values.last == 1)
        }
        // 去掉声音
        options.video.removeAudio = true
        let silent = box.url("silent.mp4")
        try await VideoConverter.convert(request(source, .mp4H264, output: silent, options: options), progress: noProgress)
        #expect(try await AVURLAsset(url: silent).loadTracks(withMediaType: .audio).isEmpty)

        // GIF（系统做法）：2 秒 × 15 帧 = 30 帧，宽 240（不超过原宽）。
        options.video.gifWidth = 240
        let gif = box.url("clip.gif")
        try await VideoConverter.convert(request(source, .animatedGIF, output: gif, options: options), progress: noProgress)
        let gifSource = try #require(CGImageSourceCreateWithURL(gif as CFURL, nil))
        #expect(CGImageSourceGetCount(gifSource) == 30)
        #expect(imageInfo(gif).width == 240)

        // 提取声音
        let audio = box.url("clip.m4a")
        try await VideoConverter.convert(request(source, .m4aAAC, output: audio), progress: noProgress)
        #expect(abs(await duration(audio) - 2) < 0.15)
    }

    @Test func ffmpegPathsWhenInstalled() async throws {
        let tools = ToolAvailability.detect()
        guard tools.has(.ffmpeg) else { return }
        let box = Sandbox()
        let source = box.url("clip.mov")
        try await makeVideo(source, withAudio: false)
        let webm = box.url("clip.webm")
        try await VideoConverter.convert(request(source, .webm, output: webm, tools: tools), progress: noProgress)
        #expect(await FFmpeg.duration(of: webm, tools: tools) > 1.5)
        let gif = box.url("clip.gif")
        try await VideoConverter.convert(request(source, .animatedGIF, output: gif, tools: tools), progress: noProgress)
        #expect(CGImageSourceGetCount(try #require(CGImageSourceCreateWithURL(gif as CFURL, nil))) >= 25)
    }

    @Test func cancellationStopsAndThrows() async throws {
        let box = Sandbox()
        let source = box.url("long.mov")
        try await makeVideo(source, seconds: 6, withAudio: false)
        let output = box.url("long.mp4")
        let task = Task { try await VideoConverter.convert(request(source, .mp4HEVC, output: output), progress: noProgress) }
        try await Task.sleep(for: .milliseconds(30))
        task.cancel()
        await #expect(throws: (any Error).self) { try await task.value }
    }

    /// 同时干等的转换比核数还多时，别的任务照样能跑。占着 Swift 的线程等的话，这里会一直卡住。
    @Test(.timeLimit(.minutes(1))) func waitingConversionsLeaveOtherTasksRunning() async throws {
        let count = ProcessInfo.processInfo.activeProcessorCount * 2
        let gate = DispatchSemaphore(value: 0)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<count {
                group.addTask { try await BlockingWork.run { _ in gate.wait() } }
            }
            group.addTask {
                try await Task.sleep(for: .milliseconds(200))
                for _ in 0..<count { gate.signal() }
            }
            try await group.waitForAll()
        }
    }
}

@Suite("格式转换：文档", .serialized)
@MainActor
struct DocumentConvertTests {
    let markdown = """
    # 标题一

    一段**粗体**和*斜体*，还有 `代码` 和[链接](https://example.com)。

    - 第一项
    - 第二项
      1. 嵌套一
      2. 嵌套二

    > 引用

    | 名称 | 数量 |
    | --- | --- |
    | 苹果 | 3 |

    ```swift
    let x = 1
    ```
    """

    @Test func markdownToHTMLKeepsStructure() async throws {
        let box = Sandbox()
        let html = try await MarkdownRenderer.standaloneHTML(markdown: markdown, base: box.folder, title: "备用标题")
        #expect(html.contains(">标题一</h1>"))
        #expect(html.contains("<title>标题一</title>"))
        #expect(html.contains("<strong>粗体</strong>"))
        #expect(html.contains("<em>斜体</em>"))
        #expect(html.contains("<code>代码</code>"))
        #expect(html.contains("<a href=\"https://example.com\">链接</a>"))
        #expect(html.contains("<blockquote>"))
        #expect(html.contains("<th>名称</th>"))
        #expect(html.contains("<td>苹果</td>"))
        // 代码按语言着色，右上角标语言名。
        #expect(html.contains("<pre data-lang=\"Swift\"><code class=\"hljs language-swift\"><span class=\"hljs-keyword\">let</span>"))
        // 独立的网页：样式内嵌，不带脚本。
        #expect(html.contains("<style>"))
        #expect(!html.contains("<script"))
        // 嵌套列表在第二项里面。
        let ulStart = try #require(html.range(of: "<ul>"))
        let olStart = try #require(html.range(of: "<ol>"))
        let ulEnd = try #require(html.range(of: "</ul>"))
        #expect(ulStart.lowerBound < olStart.lowerBound && olStart.lowerBound < ulEnd.lowerBound)
    }

    @Test func documentConversions() async throws {
        let box = Sandbox()
        let md = box.url("note.md")
        try markdown.write(to: md, atomically: true, encoding: .utf8)
        let pdf = box.url("note.pdf")
        try await DocumentConverter.convert(request(md, .docPDF, output: pdf), progress: noProgress)
        let document = try #require(PDFDocument(url: pdf))
        #expect(document.pageCount >= 1)
        #expect(document.string?.contains("标题一") == true)
        #expect(document.page(at: 0)?.bounds(for: .mediaBox).width ?? 0 > 590) // A4

        let docx = box.url("note.docx")
        try await DocumentConverter.convert(request(md, .docx, output: docx), progress: noProgress)
        let back = try NSAttributedString(url: docx, options: [.documentType: NSAttributedString.DocumentType.officeOpenXML], documentAttributes: nil)
        #expect(back.string.contains("标题一"))
        #expect(back.string.contains("苹果"))

        let html = box.url("note.html")
        try await DocumentConverter.convert(request(md, .html, output: html), progress: noProgress)
        #expect(try String(contentsOf: html, encoding: .utf8).contains(">标题一</h1>"))

        // RTF → DOCX → 文字一致；DOCX → TXT、ODT
        let rtf = box.url("a.rtf")
        let text = NSAttributedString(string: "你好，世界\n第二行")
        try text.data(from: NSRange(location: 0, length: text.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]).write(to: rtf)
        let fromRTF = box.url("a.docx")
        try await DocumentConverter.convert(request(rtf, .docx, output: fromRTF), progress: noProgress)
        let txt = box.url("a.txt")
        try await DocumentConverter.convert(request(fromRTF, .txt, output: txt), progress: noProgress)
        #expect(try String(contentsOf: txt, encoding: .utf8).contains("你好，世界\n\n第二行"))
        let odt = box.url("a.odt")
        try await DocumentConverter.convert(request(fromRTF, .odt, output: odt), progress: noProgress)
        #expect((try? Data(contentsOf: odt).count) ?? 0 > 0)
    }

    @Test func chineseTextFileInGB18030() async throws {
        let box = Sandbox()
        let txt = box.url("gbk.txt")
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        try "中文文本，Windows 编码".data(using: gb18030)!.write(to: txt)
        let pdf = box.url("gbk.pdf")
        try await DocumentConverter.convert(request(txt, .docPDF, output: pdf), progress: noProgress)
        #expect(PDFDocument(url: pdf)?.string?.contains("中文文本") == true)
    }

    @Test func pdfToPagesAndText() async throws {
        let box = Sandbox()
        // 先做一个两页的 PDF
        let md = box.url("long.md")
        try (0..<120).map { "第 \($0) 行，用来撑满两页。" }.joined(separator: "\n\n").write(to: md, atomically: true, encoding: .utf8)
        let pdf = box.url("long.pdf")
        try await DocumentConverter.convert(request(md, .docPDF, output: pdf), progress: noProgress)
        let pageCount = try #require(PDFDocument(url: pdf)?.pageCount)
        #expect(pageCount >= 2)

        let folder = box.url("long 页面")
        try await DocumentConverter.convert(request(pdf, .pdfPages, output: folder), progress: noProgress)
        let pages = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(pages.count == pageCount)
        #expect(pages.first == "long-001.png")
        #expect(imageInfo(folder.appendingPathComponent(pages[0])).width == 1240) // A4 150 DPI

        let txt = box.url("long.txt")
        try await DocumentConverter.convert(request(pdf, .txt, output: txt), progress: noProgress)
        #expect(try String(contentsOf: txt, encoding: .utf8).contains("第 0 行"))
    }
}

@Suite("格式转换：队列", .serialized)
@MainActor
struct ConvertQueueTests {
    private func waitUntilDone(_ model: ConvertModel, timeout: Double = 60) async {
        let deadline = Date().addingTimeInterval(timeout)
        while model.isRunning, Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
    }

    private func outputs(_ model: ConvertModel) -> [String] {
        model.items.compactMap { item -> String? in
            if case let .done(url, _) = item.state { url.lastPathComponent } else { nil }
        }
    }

    @Test func convertsMixedFilesNextToOriginalsWithoutOverwriting() async throws {
        let box = Sandbox()
        try makeImage(box.url("a.png"))
        try makeImage(box.url("b.jpg"), type: .jpeg, alpha: false)
        try makeWAV(box.url("tone.wav"))
        try "# 标题\n\n正文".write(to: box.url("note.md"), atomically: true, encoding: .utf8)
        try await makeVideo(box.url("clip.mov"), withAudio: false)
        try await ImageConverter.convert(request(box.url("a.png"), .imagePDF, output: box.url("x.pdf"), sources: [box.url("a.png")]), progress: noProgress)

        let model = ConvertModel(defaults: UserDefaults(), detectTools: false, persistsSettings: false)
        model.setTools(ToolAvailability.detect())
        model.formats = [.image: .jpeg, .audio: .m4aAAC, .document: .docPDF, .video: .mp4H264]
        model.outputFolder = nil
        let added = model.add([box.url("a.png"), box.url("b.jpg"), box.url("tone.wav"), box.url("note.md"), box.url("clip.mov"), box.url("x.pdf"), box.url("nope.zip")])
        #expect(added.count == 6)
        // 转换前显示的名字就是实际会用的：JPEG 转 JPEG 不会显示成原文件名。
        #expect(model.expectedName(for: try #require(model.items.first { $0.name == "b.jpg" })) == "b 2.jpg")
        #expect(model.expectedName(for: try #require(model.items.first { $0.name == "x.pdf" })) == "x 页面")
        #expect(model.groups.map(\.category) == [.image, .video, .audio, .document])
        // PDF 只能拆图片或取文字：组里选 PDF 时，PDF 文件拆成每页一张。
        #expect(model.format(for: try #require(model.items.first { $0.name == "x.pdf" })) == .pdfPages)

        model.start()
        await waitUntilDone(model)
        #expect(model.items.allSatisfy { if case .done = $0.state { true } else { false } }, "\(model.items.map { "\($0.name): \($0.state)" })")
        let names = Set(outputs(model))
        #expect(names == ["a.jpg", "b 2.jpg", "tone.m4a", "note.pdf", "clip.mp4", "x 页面"], "实际：\(names.sorted())")
        #expect(FileManager.default.fileExists(atPath: box.url("x 页面/x-001.png").path))
        #expect(model.summary == "完成 6 个")
        // 原文件都还在。
        for name in ["a.png", "b.jpg", "tone.wav", "note.md", "clip.mov", "x.pdf"] {
            #expect(FileManager.default.fileExists(atPath: box.url(name).path))
        }
        // 临时文件夹清理干净：文件夹里只有原文件和输出。
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: box.folder.path))
        #expect(left == ["a.png", "b.jpg", "tone.wav", "note.md", "clip.mov", "x.pdf", "a.jpg", "b 2.jpg", "tone.m4a", "note.pdf", "clip.mp4", "x 页面"])

        // 再转一次：不覆盖，编号往后排。
        model.clearAll()
        model.add([box.url("a.png")])
        model.start()
        await waitUntilDone(model)
        #expect(outputs(model) == ["a 2.jpg"])
    }

    @Test func mergesImagesIntoOnePDFAndHonorsOutputFolder() async throws {
        let box = Sandbox()
        try makeImage(box.url("p1.png"))
        try makeImage(box.url("p2.png"), alpha: false)
        let target = box.url("输出")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let model = ConvertModel(defaults: UserDefaults(), detectTools: false, persistsSettings: false)
        model.options.image.mergeIntoPDF = true
        model.outputFolder = target
        defer { model.outputFolder = nil }
        model.add([box.url("p1.png"), box.url("p2.png")])
        model.formats[.image] = .imagePDF
        model.start()
        await waitUntilDone(model)
        #expect(Set(outputs(model)) == ["p1 等 2 张.pdf"], "实际：\(outputs(model)) \(model.items.map { "\($0.name): \($0.state)" })")
        #expect(PDFDocument(url: target.appendingPathComponent("p1 等 2 张.pdf"))?.pageCount == 2)
    }

    /// 截图没有原文件：和图片文件一起进列表，转好后放「下载」；同一刻粘贴的几张不重名。
    @Test func pastedImagesJoinTheListAndLandInDownloads() async throws {
        let box = Sandbox()
        try makeImage(box.url("a.png"))
        let downloads = box.url("下载")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let model = ConvertModel(defaults: UserDefaults(), detectTools: false, persistsSettings: false)
        model.outputFolder = nil
        model.downloads = downloads
        model.formats[.image] = .jpeg
        let shot = ClipboardContent.Image(data: try Data(contentsOf: box.url("a.png")), fileExtension: "png")
        let date = try #require(DateComponents(calendar: Calendar(identifier: .gregorian), year: 2026, month: 12, day: 26, hour: 9, minute: 5, second: 7).date)
        #expect(model.defaultFolderTitle == "原文件旁边")
        #expect(model.add([shot, shot], at: date).map(\.name) == ["图片 2026-12-26 09.05.07.png", "图片 2026-12-26 09.05.07 2.png"])
        #expect(model.defaultFolderTitle == "「下载」")
        model.add([box.url("a.png")])
        #expect(model.defaultFolderTitle == "原文件旁边，截图放「下载」")
        #expect(model.items.map(\.hasOriginal) == [false, false, true])
        #expect(model.expectedName(for: model.items[0]) == "图片 2026-12-26 09.05.07.jpg")
        model.start()
        await waitUntilDone(model)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: downloads.path)) == ["图片 2026-12-26 09.05.07.jpg", "图片 2026-12-26 09.05.07 2.jpg"])
        #expect(FileManager.default.fileExists(atPath: box.url("a.jpg").path))
        // 选过文件夹就都放那里。
        model.outputFolder = box.folder
        #expect(model.folder(for: model.items[0]) == box.folder)
    }

    /// PDF 只管手上这一批：下一批图片、下次打开都回到上次选的图片格式。
    @Test func choosingPDFDoesNotStick() async throws {
        let box = Sandbox()
        for name in ["a.png", "b.png", "c.png", "d.png"] { try makeImage(box.url(name), alpha: false) }
        let suite = "SyTools-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["image": "image.pdf", "document": "doc.docx"], forKey: ConvertModel.formatsKey)
        let model = ConvertModel(defaults: defaults, detectTools: false, persistsSettings: false)
        model.outputFolder = nil
        #expect(model.formats[.image] == .jpeg)
        #expect(model.formats[.document] == .docx)

        model.formats[.image] = .png
        model.add([box.url("a.png")])
        model.formats[.image] = .imagePDF
        #expect(model.savedFormats["image"] == "image.png")
        // 同一批接着加：还是 PDF。
        model.add([box.url("b.png")])
        #expect(model.formats[.image] == .imagePDF)
        model.start()
        await waitUntilDone(model)
        #expect(model.items.allSatisfy { if case .done = $0.state { true } else { false } })
        // 这批转完了，再加就回到 PNG。
        model.add([box.url("c.png")])
        #expect(model.formats[.image] == .png)
        // 加的不是图片时不动图片的格式。
        model.clearAll()
        model.formats[.image] = .imagePDF
        try "x".write(to: box.url("t.txt"), atomically: true, encoding: .utf8)
        model.add([box.url("t.txt")])
        #expect(model.formats[.image] == .imagePDF)
        model.add([box.url("d.png")])
        #expect(model.formats[.image] == .png)
    }

    /// 从「图片转 PDF」带过来：换掉列表里同一个文件还没转的，格式回到图片格式，名字和位置跟着原文件。
    @Test func processedImagesReplaceTheWaitingOnes() throws {
        let box = Sandbox()
        try makeImage(box.url("a.png"))
        try makeImage(box.url("b.png"))
        try FileManager.default.createDirectory(at: box.url("处理后"), withIntermediateDirectories: true)
        try makeImage(box.url("处理后/a.png"))
        let model = ConvertModel(defaults: UserDefaults(), detectTools: false, persistsSettings: false)
        model.outputFolder = nil
        model.formats[.image] = .jpeg
        model.add([box.url("a.png"), box.url("b.png")])
        model.formats[.image] = .imagePDF
        let a = ConvertModel.Processed(source: box.url("处理后/a.png"), origin: box.url("a.png"))
        let b = ConvertModel.Processed(source: box.url("b.png"), origin: box.url("b.png"))
        model.add(processed: [a, b, b])
        #expect(model.items.map(\.name) == ["a.png", "b.png"])
        #expect(model.items[0].source == a.source.standardizedFileURL)
        #expect(model.formats[.image] == .jpeg)
        #expect(model.selectedID == model.items[0].id)
        #expect(model.folder(for: model.items[0]).path == box.folder.standardizedFileURL.path)
        #expect(model.expectedName(for: model.items[0]) == "a.jpg")
    }

    /// 访达里选中图片，启动器输入 pdf、gif：落到图片自己的 PDF、GIF 上。
    @Test func quickConvertPicksTheFormatForEachKind() async throws {
        let box = Sandbox()
        #expect(InputClassifier.format(matching: .docPDF, for: box.url("a.png"), category: .image) == .imagePDF)
        #expect(InputClassifier.format(matching: .animatedGIF, for: box.url("a.png"), category: .image) == .gif)
        #expect(InputClassifier.format(matching: .animatedGIF, for: box.url("a.mov"), category: .video) == .animatedGIF)
        #expect(InputClassifier.format(matching: .docPDF, for: box.url("a.md"), category: .document) == .docPDF)
        #expect(InputClassifier.format(matching: .docPDF, for: box.url("a.pdf"), category: .document) == nil)
        #expect(InputClassifier.format(matching: .mp4H264, for: box.url("a.png"), category: .image) == nil)

        try makeImage(box.url("a.png"), alpha: false)
        try makeWAV(box.url("tone.wav"))
        let model = ConvertModel(defaults: UserDefaults(), detectTools: false, persistsSettings: false)
        model.outputFolder = nil
        #expect(model.quickConvert([box.url("a.png"), box.url("tone.wav")], to: .docPDF) == 1)
        await waitUntilDone(model)
        #expect(outputs(model) == ["a.pdf"])
        #expect(PDFDocument(url: box.url("a.pdf"))?.pageCount == 1)
    }

    @Test func missingToolAndCancellation() async throws {
        let box = Sandbox()
        try makeWAV(box.url("tone.wav"), seconds: 1)
        let model = ConvertModel(defaults: UserDefaults(), detectTools: false, persistsSettings: false)
        model.setTools(ToolAvailability())
        model.formats[.audio] = .mp3
        model.add([box.url("tone.wav")])
        #expect(model.problem(for: model.items[0]) == "需要 ffmpeg")
        model.start()
        await waitUntilDone(model)
        #expect(model.items[0].state == .failed("需要 ffmpeg"))

        // 取消：不留下输出文件。
        try await makeVideo(box.url("long.mov"), seconds: 8, withAudio: false)
        model.clearAll()
        model.formats[.video] = .mp4HEVC
        model.add([box.url("long.mov")])
        model.start()
        try await Task.sleep(for: .milliseconds(40))
        model.cancelAll()
        await waitUntilDone(model)
        #expect(model.items[0].state == .cancelled)
        #expect(!FileManager.default.fileExists(atPath: box.url("long.mp4").path))
        model.formats[.audio] = .m4aAAC
    }
}

@Suite("格式转换：入口")
@MainActor
struct ConvertEntryTests {
    @Test func launcherQuickConvertNeedsFinder() {
        let tool = ConvertLauncherTool(controller: ConvertWindowController(), clipboard: { .other })
        #expect(tool.rootSections(for: "jpg", context: LauncherContext()).isEmpty)
        let open = tool.rootSections(for: "zh", context: LauncherContext()).flatMap(\.items)
        #expect(open.map(\.title) == ["打开格式转换"])
        #expect(open.first?.score == 180)
        if let finder = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.finder" }) {
            let context = LauncherContext(frontmostApp: finder)
            #expect(tool.rootSections(for: "jpg", context: context).flatMap(\.items).map(\.title) == ["把访达所选的文件转成 JPEG"])
            #expect(tool.rootSections(for: "转pdf", context: context).flatMap(\.items).first?.title == "把访达所选的文件转成 PDF")
            #expect(tool.rootSections(for: "转换", context: context).flatMap(\.items).map(\.title) == ["转换访达所选的文件…", "打开格式转换"])
        }
    }

    /// 剪贴板里是图片时：转格式和转 PDF 两行都有，转格式在前。
    @Test func launcherOffersBothForClipboardImages() {
        func titles(_ query: String, _ clipboard: ClipboardContent.Kind, _ context: LauncherContext = LauncherContext()) -> [String] {
            let convert = ConvertLauncherTool(controller: ConvertWindowController(), clipboard: { clipboard })
            let pdf = PDFMakerLauncherTool(markdown: MarkdownEditorController(), images: ImagePDFController(), clipboard: { clipboard })
            return (convert.rootSections(for: query, context: context) + pdf.rootSections(for: query, context: context))
                .flatMap(\.items).sorted { $0.score > $1.score }.map(\.title)
        }
        for query in ["tp", "粘贴"] {
            #expect(Array(titles(query, .image).prefix(2)) == ["把剪贴板里的图片转格式…", "把剪贴板里的图片转成 PDF"], "\(query)")
            #expect(!titles(query, .text).contains("把剪贴板里的图片转格式…"))
        }
        #expect(titles("zh", .image).prefix(2) == ["把剪贴板里的图片转格式…", "打开格式转换"])
        #expect(titles("tp", .other) == ["图片转 PDF"])
        #expect(titles("图片转pdf", .image).first == "把剪贴板里的图片转成 PDF")
        if let finder = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.finder" }) {
            let tool = ConvertLauncherTool(controller: ConvertWindowController(), clipboard: { .image })
            let items = tool.rootSections(for: "zh", context: LauncherContext(frontmostApp: finder)).flatMap(\.items).map(\.title)
            #expect(items == ["转换访达所选的文件…", "把剪贴板里的图片转格式…", "打开格式转换"])
        }
    }

    @Test func registeredEverywhere() {
        #expect(WindowCoordinator.toolWindows[ConvertWindowController.identifier] != nil)
        #expect(OutputFormat.all.count == Set(OutputFormat.all.map(\.id)).count)
        for category in ConvertCategory.allCases {
            #expect(OutputFormat.choices(for: category).contains(OutputFormat.defaultFormat(for: category)))
        }
    }
}

// MARK: - 预览（docs/converter-design.md 10.2）

/// 一页空白的 A4 PDF。
private func makePDF(_ url: URL, pages: Int = 1) throws {
    var box = CGRect(x: 0, y: 0, width: 595.28, height: 841.89)
    let context = try #require(CGContext(url as CFURL, mediaBox: &box, nil))
    for _ in 0..<pages {
        context.beginPDFPage(nil)
        context.endPDFPage()
    }
    context.closePDF()
}

@Suite("格式转换：预览", .serialized)
@MainActor
struct ConvertPreviewTests {
    private func makeModel() -> ConvertModel {
        ConvertModel(defaults: UserDefaults(), detectTools: false, persistsSettings: false)
    }

    @Test func planFollowsStateCategoryAndSelection() throws {
        let box = Sandbox()
        try "# 标题\n\n正文".write(to: box.url("note.md"), atomically: true, encoding: .utf8)
        try makeWAV(box.url("tone.wav"))
        try makeImage(box.url("a.png"))
        try makeImage(box.url("b.png"))
        try makePDF(box.url("doc.pdf"))
        let model = makeModel()
        model.formats[.document] = .docPDF
        model.formats[.image] = .jpeg
        let items = model.add([box.url("note.md"), box.url("tone.wav"), box.url("a.png"), box.url("b.png"), box.url("doc.pdf")])
        #expect(items.count == 5)
        #expect(model.selectedID == items[0].id)

        // 文档：还没转 → 先生成一份看效果，文件名就是要保存的名字。
        guard case let .draft(key) = model.previewPlan(for: items[0]) else { Issue.record("Markdown 应该能预览"); return }
        #expect(key.fileName == "note.pdf")
        #expect(key.sources == [box.url("note.md").standardizedFileURL])
        // 音频不提前生成；PDF 拆成图片也不提前生成。
        #expect({ if case .unavailable = model.previewPlan(for: items[1]) { true } else { false } }())
        #expect({ if case .unavailable = model.previewPlan(for: items[4]) { true } else { false } }())

        // 合成一个 PDF：预览整份合成结果。
        model.formats[.image] = .imagePDF
        model.options.image.mergeIntoPDF = true
        guard case let .draft(merged) = model.previewPlan(for: items[2]) else { Issue.record("合成 PDF 应该能预览"); return }
        #expect(merged.sources.count == 2)
        model.options.image.mergeIntoPDF = false
        guard case let .draft(single) = model.previewPlan(for: items[2]) else { Issue.record("单张转 PDF 应该能预览"); return }
        #expect(single.sources.count == 1)
        #expect(single != merged)

        // 转好了显示保存的文件；失败显示原因。
        let saved = box.url("note.pdf")
        items[0].state = .done(saved, 10)
        #expect(model.previewPlan(for: items[0]) == .saved(saved, size: 10))
        items[0].state = .failed("坏了")
        #expect(model.previewPlan(for: items[0]) == .failed("坏了"))

        // 移除选中的：选下面那个；清空后没有选中。
        model.remove(items[0])
        #expect(model.selectedID == items[1].id)
        model.clearAll()
        #expect(model.selectedID == nil)
    }

    @Test func draftsAreGeneratedCachedRegeneratedAndCleared() async throws {
        let box = Sandbox()
        try "# 标题\n\n| 甲 | 乙 |\n|---|---|\n| 1 | 2 |\n\n## 第二节\n\n> 引用".write(to: box.url("note.md"), atomically: true, encoding: .utf8)
        try makeImage(box.url("a.png"), alpha: false)
        let model = makeModel()
        model.formats[.document] = .docPDF
        model.formats[.image] = .jpeg
        let items = model.add([box.url("note.md"), box.url("a.png")])
        let store = ConvertPreviewStore(parent: box.folder)

        guard case let .draft(pdfKey) = model.previewPlan(for: items[0]) else { Issue.record("应该能预览"); return }
        guard case let .ready(pdf, size) = await store.generate(pdfKey) else { Issue.record("PDF 预览没生成"); return }
        #expect(pdf.path.hasPrefix(store.folder.path))
        #expect(pdf.lastPathComponent == "note.pdf")
        #expect(size > 0)
        #expect((PDFDocument(url: pdf)?.pageCount ?? 0) >= 1)
        // 同样的设置：直接用缓存，不重新生成。
        #expect(await store.generate(pdfKey) == .ready(pdf, size: size))
        // 原文件旁边没有多出文件。
        #expect(!FileManager.default.fileExists(atPath: box.url("note.pdf").path))

        // 改了画质：是另一份预览。
        guard case let .draft(first) = model.previewPlan(for: items[1]) else { Issue.record("图片应该能预览"); return }
        model.options.image.quality = 30
        guard case let .draft(second) = model.previewPlan(for: items[1]) else { Issue.record("图片应该能预览"); return }
        #expect(first != second)
        guard case let .ready(jpeg1, _) = await store.generate(first), case let .ready(jpeg2, _) = await store.generate(second) else {
            Issue.record("图片预览没生成"); return
        }
        #expect(jpeg1 != jpeg2)
        #expect(store.drafts.count == 3)

        // 关窗：整个临时文件夹删掉。
        store.clear()
        #expect(store.drafts.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: store.folder.path))
    }

    @Test func leftoversOlderThanHalfADayAreRemoved() throws {
        let box = Sandbox()
        let old = box.url(ConvertPreviewStore.folderPrefix + "old")
        let recent = box.url(ConvertPreviewStore.folderPrefix + "recent")
        let other = box.url("something-else")
        for folder in [old, recent, other] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let twoDaysAgo = Date().addingTimeInterval(-2 * 86400)
        try FileManager.default.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: old.path)
        try FileManager.default.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: other.path)
        ConvertPreviewStore.removeLeftovers(in: box.folder)
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: recent.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
    }

    @Test func fileInfoDescribesPagesPaperAndPixels() throws {
        let box = Sandbox()
        #expect(PreviewFileInfo.paperName(CGSize(width: 595.28, height: 841.89)) == "A4")
        #expect(PreviewFileInfo.paperName(CGSize(width: 841.89, height: 595.28)) == "A4 横向")
        #expect(PreviewFileInfo.paperName(CGSize(width: 612, height: 792)) == "Letter")
        #expect(PreviewFileInfo.paperName(CGSize(width: 500, height: 500)) == "176 × 176 毫米")
        try makePDF(box.url("three.pdf"), pages: 3)
        #expect(PreviewFileInfo.details(box.url("three.pdf")) == "共 3 页 · A4")
        try makeImage(box.url("a.png"))
        #expect(PreviewFileInfo.details(box.url("a.png")) == "400 × 300")
        // 方向 6（竖拍）：显示转正后的尺寸。
        try makeImage(box.url("r.jpg"), type: .jpeg, alpha: false, orientation: 6)
        #expect(PreviewFileInfo.details(box.url("r.jpg")) == "300 × 400")
        #expect(PreviewFileInfo.sizeChange(from: 1000, to: 500, category: .image).contains("小了 50%"))
        // 文档不比大小：Markdown 转 PDF 大几百倍是正常的。
        #expect(!PreviewFileInfo.sizeChange(from: 1000, to: 500_000, category: .document).contains("大了"))
    }

    @Test func htmlImportKeepsQuotesAndSpacing() throws {
        let html = MarkdownHTML.document(body: """
            <h2>第一节</h2><table><tr><th>甲</th></tr><tr><td>1</td></tr></table><h2>第二节</h2>
            <blockquote><p>这是引用</p></blockquote><p>正文要比标题多：判断哪个是正文字号，看的是哪个字号的字最多。这一段就是正文。</p>
            """, title: "测试")
        let text = try DocumentConverter.fromHTML(html)
        let string = text.string as NSString
        func style(of substring: String) -> NSParagraphStyle? {
            let range = string.range(of: substring)
            return range.location == NSNotFound ? nil : text.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
        }
        // 引用变成单格表格（转出来看得出是引用）。
        #expect(style(of: "这是引用")?.textBlocks.isEmpty == false)
        // 表格后面的标题和表格之间有一个空段落隔开，标题本身也有段前间距。
        let second = string.range(of: "第二节")
        #expect(second.location >= 2 && string.substring(with: NSRange(location: second.location - 2, length: 2)) == "\n\n")
        #expect((style(of: "第二节")?.paragraphSpacingBefore ?? 0) > 0)
        #expect(style(of: "第二节")?.textBlocks.isEmpty == true)
    }
}

// MARK: - Markdown 转 PDF 的排版（docs/converter-design.md 11）

@Suite("格式转换：Markdown 排版", .serialized)
@MainActor
struct MarkdownPDFTests {
    let markdown = """
    ---
    title: 季度报告
    author: 研发部
    ---

    ## 第一节

    一、二、三、文、行、言这类字复制出来要正确。正文里有脚注[^n]和[链接](https://example.com)。

    - [x] 已完成的任务
    - [ ] 没完成的任务

    > [!NOTE]
    > 提示框里的内容。

    | 名称 | 数量 |
    |:--|--:|
    | 苹果 | 3 |

    ```python
    def hello():
        return "你好"  # 中文注释
    ```

    行内公式 $E = mc^2$，独立公式：

    $$
    \\frac{a}{b}
    $$

    ![示意图](figure.png)

    ### 第一节第一小节

    <details><summary>折叠标题</summary>折叠里的内容</details>

    术语
    : 术语的解释。

    ## 第二节

    最后一段。

    [^n]: 脚注内容。
    """

    private func makePDF(_ box: Sandbox, options: DocumentOptions = DocumentOptions()) async throws -> PDFDocument {
        try makeImage(box.url("figure.png"))
        let md = box.url("report.md")
        try markdown.write(to: md, atomically: true, encoding: .utf8)
        var convertOptions = ConvertOptions()
        convertOptions.document = options
        let pdf = box.url("report.pdf")
        try await DocumentConverter.convert(request(md, .docPDF, output: pdf, options: convertOptions), progress: noProgress)
        return try #require(PDFDocument(url: pdf))
    }

    private func outline(_ document: PDFDocument) -> [(label: String, page: Int)] {
        var result: [(String, Int)] = []
        func walk(_ item: PDFOutline) {
            for index in 0..<item.numberOfChildren {
                guard let child = item.child(at: index) else { continue }
                result.append((child.label ?? "", child.destination?.page.map { document.index(for: $0) + 1 } ?? 0))
                walk(child)
            }
        }
        if let root = document.outlineRoot { walk(root) }
        return result
    }

    @Test func formatsEverySyntaxIntoA4WithPageNumbersAndBookmarks() async throws {
        let box = Sandbox()
        let document = try await makePDF(box)
        let text = document.string ?? ""
        let page = try #require(document.page(at: 0))
        #expect(abs(page.bounds(for: .mediaBox).width - 595.28) < 1)
        #expect(abs(page.bounds(for: .mediaBox).height - 841.89) < 1)

        // 内容都排出来了：任务列表没有方括号、提示框有标题、折叠块展开、脚注在、YAML 不进正文。
        for expected in ["第一节", "已完成的任务", "注意", "提示框里的内容", "苹果", "def hello", "折叠里的内容", "术语的解释", "脚注内容", "最后一段", "示意图"] {
            #expect(text.contains(expected), "PDF 里缺少：\(expected)")
        }
        #expect(!text.contains("[x]") && !text.contains("[ ]"))
        #expect(!text.contains("author:") && !text.contains("$E"))
        // 中文复制出来是正常汉字，没有部首字符（代码块里的中文也是）。
        #expect(text.contains("一、二、三、文、行、言"))
        #expect(!text.unicodeScalars.contains { (0x2E80...0x2FDF).contains($0.value) })
        // 页码。
        #expect(text.contains("1 / \(document.pageCount)"))
        // 正文在页边距以内（页码在底部页边距里，不算）。
        for index in 0..<page.numberOfCharacters {
            let bounds = page.characterBounds(at: index)
            guard bounds.width > 0, bounds.minY > 60 else { continue }
            #expect(bounds.minX >= 54 && bounds.maxX <= 542, "第 \(index) 个字越出了左右页边距：\(bounds)")
            #expect(bounds.maxY <= 785, "第 \(index) 个字越出了上页边距：\(bounds)")
        }

        // 文档属性取自 YAML；书签目录按标题层级。
        let attributes = document.documentAttributes ?? [:]
        #expect(attributes[PDFDocumentAttribute.titleAttribute] as? String == "季度报告")
        #expect(attributes[PDFDocumentAttribute.authorAttribute] as? String == "研发部")
        #expect(outline(document).map(\.label) == ["第一节", "第一节第一小节", "第二节"])
        #expect(document.outlineRoot?.child(at: 0)?.numberOfChildren == 1)

        // 外部链接、脚注链接还在；排版时用的标题自链接都去掉了。
        var external = 0
        for index in 0..<document.pageCount {
            for annotation in document.page(at: index)?.annotations ?? [] where annotation.type == "Link" {
                if annotation.url != nil { external += 1; continue }
                let destination = try #require(annotation.destination ?? (annotation.action as? PDFActionGoTo)?.destination)
                let samePlace = destination.page.map { document.index(for: $0) } == index
                    && abs(destination.point.x - annotation.bounds.minX) < 8 && destination.point.y - annotation.bounds.maxY < 28
                    && destination.point.y >= annotation.bounds.minY - 2
                #expect(!samePlace, "还留着标题自链接")
            }
        }
        #expect(external == 1)
    }

    @Test func numberedEquationsAreVisibleWithNumbersOnTheRight() async throws {
        let box = Sandbox()
        let md = box.url("eq.md")
        try """
        由 $\\eqref{eq:late}$ 和式 \\ref{eq:late} 可知，未知的 \\eqref{none} 照原样。

        $$
        alpha = 11 \\tag{7}
        $$

        $$
        \\begin{equation}
        beta = 22 \\label{eq:late}
        \\end{equation}
        $$

        $$
        \\begin{align}
        gamma &= 33 \\tag{8} \\\\
        delta &= 44 \\tag{9}
        \\end{align}
        $$

        $$
        \\begin{align}
        zeta &= 55
        \\end{align}
        $$

        行内 $$eta = 66$$ 公式，价格 $5 和 $6。
        """.write(to: md, atomically: true, encoding: .utf8)
        let pdf = box.url("eq.pdf")
        try await DocumentConverter.convert(request(md, .docPDF, output: pdf), progress: noProgress)
        let document = try #require(PDFDocument(url: pdf))
        let text = document.string ?? ""
        for expected in ["11", "22", "33", "44", "55", "66", "(7)", "(8)", "(9)", "由 (1) 和式 1 可知", "\\eqref{none}", "价格 $5 和 $6"] {
            #expect(text.contains(expected), "PDF 里缺少：\(expected)")
        }
        #expect(!text.contains("\\tag") && !text.contains("\\label") && !text.contains("$$"))
        // 多行公式的每一格包成一组（不包会叠字）；表题和紧跟的表格包在一起（不会分到两页）。
        let page0 = try await MarkdownRenderer.standaloneHTML(markdown: "$$\n\\begin{align}\nab &= c\n\\end{align}\n$$\n\n**表 1**　说明\n\n| 甲 |\n|--|\n| 1 |", base: box.folder, title: "")
        #expect(page0.range(of: "<mtd class=\"tml-right\"[^>]*><mrow><mi>a</mi><mi>b</mi></mrow></mtd>", options: .regularExpression) != nil)
        #expect(page0.contains("<div class=\"titled-table\"><p><strong>表 1</strong>"))
        // 编号贴着右边距，公式在中间。
        let number = try #require(document.findString("(7)", withOptions: []).first)
        let page = try #require(number.pages.first)
        #expect(abs(number.bounds(for: page).maxX - (595.28 - 56.69)) < 4)
        let formula = try #require(document.findString("11", withOptions: []).first)
        #expect(abs(formula.bounds(for: page).midX - 595.28 / 2) < 60)
    }

    @Test func tableOfContentsPageHasRightPageNumbers() async throws {
        let box = Sandbox()
        var options = DocumentOptions()
        options.pdfTableOfContents = true
        let document = try await makePDF(box, options: options)
        let first = try #require(document.page(at: 0)?.string)
        #expect(first.contains("季度报告"))
        #expect(first.contains("目录") || first.contains("目 录"))
        let entries = outline(document)
        #expect(entries.count == 3)
        for entry in entries {
            #expect(entry.page >= 2, "目录页之后才是正文")
            let pattern = NSRegularExpression.escapedPattern(for: entry.label) + "\\s*\(entry.page)\\b"
            #expect(first.range(of: pattern, options: .regularExpression) != nil, "目录里「\(entry.label)」的页码应该是 \(entry.page)")
        }
    }

    @Test func indentOptionAndRichTextKeepTasks() async throws {
        let box = Sandbox()
        var options = DocumentOptions()
        options.pdfIndent = true
        let html = try await MarkdownRenderer.standaloneHTML(markdown: markdown, base: box.folder, title: "x", options: options)
        #expect(html.contains("class=\"doc indent\""))
        // 转 Word：任务列表变成 ☑ ☐，脚注带过去。
        try makeImage(box.url("figure.png"))
        let md = box.url("report.md")
        try markdown.write(to: md, atomically: true, encoding: .utf8)
        let docx = box.url("report.docx")
        try await DocumentConverter.convert(request(md, .docx, output: docx), progress: noProgress)
        let back = try NSAttributedString(url: docx, options: [.documentType: NSAttributedString.DocumentType.officeOpenXML], documentAttributes: nil)
        #expect(back.string.contains("☑ 已完成的任务"))
        #expect(back.string.contains("☐ 没完成的任务"))
        // 脚注是 Word 真正的脚注，系统读 Word 时不带它，直接看文件。
        #expect(try ProcessRunner.runSync("/usr/bin/unzip", ["-p", docx.path, "word/footnotes.xml"], timeout: 10).contains("脚注内容"))
    }

    @Test func htmlFileToPDFKeepsItsLookAndCopiesChineseCorrectly() async throws {
        let box = Sandbox()
        let page = box.url("page.html")
        try """
            <!DOCTYPE html><html><head><meta charset="utf-8"><title>网页标题</title>
            <style>body { font-family: -apple-system; } .serif { font-family: "Songti SC", serif; }</style></head>
            <body><h1>网页文件</h1><p>一、文、行、言，复制出来要正确。</p><p class="serif">宋体段落</p></body></html>
            """.write(to: page, atomically: true, encoding: .utf8)
        let pdf = box.url("page.pdf")
        try await DocumentConverter.convert(request(page, .docPDF, output: pdf), progress: noProgress)
        let document = try #require(PDFDocument(url: pdf))
        let text = document.string ?? ""
        #expect(text.contains("一、文、行、言"))
        #expect(text.contains("宋体段落"))
        #expect(document.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String == "网页标题")
        #expect(text.contains("1 / 1"))
    }
}
