import Foundation
import UniformTypeIdentifiers

/// 文件类别：拖进来的文件按这个分组，每组一个「转成」菜单。
nonisolated enum ConvertCategory: String, CaseIterable, Codable, Sendable, Identifiable {
    case image, video, audio, document

    var id: String { rawValue }

    var title: String {
        switch self {
        case .image: "图片"
        case .video: "视频"
        case .audio: "音频"
        case .document: "文档"
        }
    }

    var symbol: String {
        switch self {
        case .image: "photo"
        case .video: "film"
        case .audio: "waveform"
        case .document: "doc.text"
        }
    }

    /// 同时转几个：视频很占资源，一次一个。
    var concurrency: Int {
        switch self {
        case .image: 4
        case .video: 1
        case .audio, .document: 2
        }
    }
}

/// 需要额外安装的工具。没装时对应格式显示为灰色并注明。
nonisolated enum ExternalTool: String, CaseIterable, Codable, Sendable {
    case ffmpeg, cwebp

    var title: String { rawValue }

    /// 这个工具开放哪些格式（设置里展示）。
    var unlocks: String {
        switch self {
        case .ffmpeg: "MP3、Opus 输出，WebM 视频输出，读 MKV、WebM、AVI、FLV、OGG 等"
        case .cwebp: "WebP 图片输出"
        }
    }

    var installHint: String {
        switch self {
        case .ffmpeg: "brew install ffmpeg"
        case .cwebp: "brew install webp"
        }
    }
}

/// 一种输出格式。
nonisolated struct OutputFormat: Hashable, Identifiable, Codable, Sendable {
    let id: String
    let title: String
    /// 输出文件的扩展名（「保持原格式」时为空，用原文件的）。
    let fileExtension: String
    let category: ConvertCategory
    var requiredTool: ExternalTool?
    /// 菜单里的补充说明（「无损」「更小」）。
    var note: String?

    static func == (lhs: OutputFormat, rhs: OutputFormat) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

extension OutputFormat {
    // 图片
    static let keepImage = OutputFormat(id: "image.keep", title: "保持原格式", fileExtension: "", category: .image, note: "只压缩、缩放")
    static let jpeg = OutputFormat(id: "image.jpeg", title: "JPEG", fileExtension: "jpg", category: .image)
    static let png = OutputFormat(id: "image.png", title: "PNG", fileExtension: "png", category: .image, note: "无损，支持透明")
    static let heic = OutputFormat(id: "image.heic", title: "HEIC", fileExtension: "heic", category: .image, note: "比 JPEG 小一半")
    static let avif = OutputFormat(id: "image.avif", title: "AVIF", fileExtension: "avif", category: .image)
    static let webp = OutputFormat(id: "image.webp", title: "WebP", fileExtension: "webp", category: .image, requiredTool: .cwebp)
    static let tiff = OutputFormat(id: "image.tiff", title: "TIFF", fileExtension: "tiff", category: .image)
    static let gif = OutputFormat(id: "image.gif", title: "GIF", fileExtension: "gif", category: .image)
    static let bmp = OutputFormat(id: "image.bmp", title: "BMP", fileExtension: "bmp", category: .image)
    static let ico = OutputFormat(id: "image.ico", title: "ICO（Windows 图标）", fileExtension: "ico", category: .image)
    static let icns = OutputFormat(id: "image.icns", title: "ICNS（Mac 图标）", fileExtension: "icns", category: .image)
    static let imagePDF = OutputFormat(id: "image.pdf", title: "PDF", fileExtension: "pdf", category: .image)

    // 视频
    static let mp4H264 = OutputFormat(id: "video.mp4.h264", title: "MP4（H.264）", fileExtension: "mp4", category: .video, note: "兼容性最好")
    static let mp4HEVC = OutputFormat(id: "video.mp4.hevc", title: "MP4（HEVC）", fileExtension: "mp4", category: .video, note: "更小")
    static let movH264 = OutputFormat(id: "video.mov.h264", title: "MOV（H.264）", fileExtension: "mov", category: .video)
    static let movHEVC = OutputFormat(id: "video.mov.hevc", title: "MOV（HEVC）", fileExtension: "mov", category: .video)
    static let movProRes = OutputFormat(id: "video.mov.prores", title: "MOV（ProRes 422）", fileExtension: "mov", category: .video, note: "剪辑用，很大")
    static let webm = OutputFormat(id: "video.webm", title: "WebM（VP9）", fileExtension: "webm", category: .video, requiredTool: .ffmpeg)
    static let animatedGIF = OutputFormat(id: "video.gif", title: "GIF 动图", fileExtension: "gif", category: .video)

    // 音频（视频文件也能选：提取声音）
    static let m4aAAC = OutputFormat(id: "audio.m4a.aac", title: "M4A（AAC）", fileExtension: "m4a", category: .audio)
    static let m4aALAC = OutputFormat(id: "audio.m4a.alac", title: "M4A（ALAC 无损）", fileExtension: "m4a", category: .audio, note: "无损")
    static let mp3 = OutputFormat(id: "audio.mp3", title: "MP3", fileExtension: "mp3", category: .audio, requiredTool: .ffmpeg)
    static let wav = OutputFormat(id: "audio.wav", title: "WAV", fileExtension: "wav", category: .audio, note: "无损，很大")
    static let aiff = OutputFormat(id: "audio.aiff", title: "AIFF", fileExtension: "aiff", category: .audio, note: "无损，很大")
    static let flac = OutputFormat(id: "audio.flac", title: "FLAC", fileExtension: "flac", category: .audio, note: "无损")
    static let opus = OutputFormat(id: "audio.opus", title: "Opus", fileExtension: "opus", category: .audio, requiredTool: .ffmpeg)

    // 文档
    static let docPDF = OutputFormat(id: "doc.pdf", title: "PDF", fileExtension: "pdf", category: .document)
    static let docx = OutputFormat(id: "doc.docx", title: "Word（DOCX）", fileExtension: "docx", category: .document)
    static let rtf = OutputFormat(id: "doc.rtf", title: "RTF", fileExtension: "rtf", category: .document)
    static let html = OutputFormat(id: "doc.html", title: "HTML", fileExtension: "html", category: .document)
    static let txt = OutputFormat(id: "doc.txt", title: "纯文本", fileExtension: "txt", category: .document)
    static let markdown = OutputFormat(id: "doc.md", title: "Markdown", fileExtension: "md", category: .document)
    static let odt = OutputFormat(id: "doc.odt", title: "ODT", fileExtension: "odt", category: .document)
    static let epub = OutputFormat(id: "doc.epub", title: "EPUB", fileExtension: "epub", category: .document)
    /// PDF 拆成图片（每页一张，放在一个文件夹里）。
    static let pdfPages = OutputFormat(id: "doc.pages", title: "每页一张图片", fileExtension: "", category: .document)

    static let all: [OutputFormat] = [
        keepImage, jpeg, png, heic, avif, webp, tiff, gif, bmp, ico, icns, imagePDF,
        mp4H264, mp4HEVC, movH264, movHEVC, movProRes, webm, animatedGIF,
        m4aAAC, m4aALAC, mp3, wav, aiff, flac, opus,
        docPDF, docx, rtf, html, txt, markdown, odt, epub, pdfPages,
    ]

    static func named(_ id: String) -> OutputFormat? { all.first { $0.id == id } }

    /// 每类文件可选的格式（菜单顺序）。视频组也列出音频格式（提取声音）。
    static func choices(for category: ConvertCategory) -> [OutputFormat] {
        switch category {
        case .image: [jpeg, png, heic, avif, webp, keepImage, tiff, gif, bmp, imagePDF, ico, icns]
        case .video: [mp4H264, mp4HEVC, movH264, movHEVC, movProRes, webm, animatedGIF, m4aAAC, mp3, wav, flac]
        case .audio: [m4aAAC, mp3, m4aALAC, wav, aiff, flac, opus]
        case .document: [docPDF, docx, rtf, html, txt, markdown, odt, epub]
        }
    }

    static func defaultFormat(for category: ConvertCategory) -> OutputFormat {
        switch category {
        case .image: jpeg
        case .video: mp4H264
        case .audio: m4aAAC
        case .document: docPDF
        }
    }
}

// MARK: - 选项

nonisolated enum MetadataPolicy: String, Codable, CaseIterable, Sendable {
    case keepAll, removeLocation, removeAll

    var title: String {
        switch self {
        case .keepAll: "全部保留"
        case .removeLocation: "去掉位置信息"
        case .removeAll: "全部去掉"
        }
    }
}

nonisolated enum ImageResize: Codable, Hashable, Sendable {
    case original
    case longEdge(Int)
    case percent(Int)

    var title: String {
        switch self {
        case .original: "原尺寸"
        case let .longEdge(pixels): "长边 \(pixels) 像素"
        case let .percent(value): "缩小到 \(value)%"
        }
    }

    static let presets: [ImageResize] = [.original, .longEdge(3840), .longEdge(2560), .longEdge(1920), .longEdge(1280), .longEdge(800), .percent(75), .percent(50), .percent(25)]
}

nonisolated struct ImageOptions: Codable, Equatable, Sendable {
    var quality = 85
    var resize: ImageResize = .original
    var metadata: MetadataPolicy = .keepAll
    var convertToSRGB = false
    /// 转成不支持透明的格式时，透明处填的颜色（RGB 0–1）。
    var background: [Double] = [1, 1, 1]
    /// 选 PDF 时把这一组合成一个文件（按列表顺序，每张一页）。
    var mergeIntoPDF = true
}

nonisolated enum VideoResolution: String, Codable, CaseIterable, Sendable {
    case original, uhd, fullHD, hd, sd

    var title: String {
        switch self {
        case .original: "原始分辨率"
        case .uhd: "4K"
        case .fullHD: "1080p"
        case .hd: "720p"
        case .sd: "480p"
        }
    }

    /// 短边像素（竖屏视频按短边算）。nil 表示不变。
    var shortEdge: Int? {
        switch self {
        case .original: nil
        case .uhd: 2160
        case .fullHD: 1080
        case .hd: 720
        case .sd: 480
        }
    }
}

nonisolated enum VideoCompression: String, Codable, CaseIterable, Sendable {
    case high, balanced, small

    var title: String {
        switch self {
        case .high: "高画质"
        case .balanced: "均衡"
        case .small: "小文件"
        }
    }

    /// 每像素每帧的比特数（H.264）。HEVC 再乘 0.6。
    var bitsPerPixel: Double {
        switch self {
        case .high: 0.12
        case .balanced: 0.07
        case .small: 0.04
        }
    }
}

nonisolated struct VideoOptions: Codable, Equatable, Sendable {
    var resolution: VideoResolution = .original
    var compression: VideoCompression = .balanced
    var removeAudio = false
    var removeLocation = false
    var gifFPS = 15
    var gifWidth = 480
    /// GIF 只转前多少秒（0 为整段）。
    var gifMaxSeconds = 10
}

nonisolated struct AudioOptions: Codable, Equatable, Sendable {
    /// kbps（AAC、MP3、Opus）。
    var bitrate = 256
    /// 0 为保持原来的。
    var sampleRate = 0
    var mono = false
}

nonisolated struct DocumentOptions: Codable, Equatable, Sendable {
    /// PDF 拆成图片时：PNG 还是 JPEG、多少 DPI。
    var pageImageFormat = "png"
    var pageDPI = 150
    /// Markdown、Word 转 PDF：开头加目录页（带页码）。
    var pdfTableOfContents = false
    /// Markdown、Word 转 PDF、网页：正文段首缩进两字。
    var pdfIndent = false
    /// Word、ODT 转 PDF：用系统排版，保留文档自己的字体字号（图片、编号、脚注可能会丢）。
    /// 关着时用内置的版式重新排。
    var pdfKeepsFonts = false

    init() {}

    /// 逐项读，缺的用默认值（以前存下的设置没有后加的选项）。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = DocumentOptions()
        pageImageFormat = try container.decodeIfPresent(String.self, forKey: .pageImageFormat) ?? defaults.pageImageFormat
        pageDPI = try container.decodeIfPresent(Int.self, forKey: .pageDPI) ?? defaults.pageDPI
        pdfTableOfContents = try container.decodeIfPresent(Bool.self, forKey: .pdfTableOfContents) ?? defaults.pdfTableOfContents
        pdfIndent = try container.decodeIfPresent(Bool.self, forKey: .pdfIndent) ?? defaults.pdfIndent
        pdfKeepsFonts = try container.decodeIfPresent(Bool.self, forKey: .pdfKeepsFonts) ?? defaults.pdfKeepsFonts
    }
}

/// 一次转换的全部选项（按类别各取所需）。
nonisolated struct ConvertOptions: Codable, Equatable, Sendable {
    var image = ImageOptions()
    var video = VideoOptions()
    var audio = AudioOptions()
    var document = DocumentOptions()
}

// MARK: - 识别文件类型

nonisolated enum InputClassifier {
    /// 系统不认识、但 ffmpeg 能读的扩展名。
    static let extraVideo: Set<String> = ["mkv", "webm", "avi", "flv", "wmv", "ts", "mts", "m2ts", "mpg", "mpeg", "vob", "ogv", "rmvb", "rm", "f4v", "asf"]
    static let extraAudio: Set<String> = ["ogg", "oga", "opus", "wma", "ape", "mka", "wv", "tta", "ac3", "dts", "amr"]
    static let documentTypes: [UTType] = [
        .rtf, .rtfd, .html, .plainText, .pdf, .epub,
        UTType("org.openxmlformats.wordprocessingml.document")!, UTType("com.microsoft.word.doc")!,
        UTType("org.oasis-open.opendocument.text")!, UTType("net.daringfireball.markdown")!,
    ]
    static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd"]

    static func category(of url: URL) -> ConvertCategory? {
        let ext = url.pathExtension.lowercased()
        if markdownExtensions.contains(ext) { return .document }
        if extraVideo.contains(ext) { return .video }
        if extraAudio.contains(ext) { return .audio }
        guard let type = UTType(filenameExtension: ext) ?? (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType else { return nil }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .audio) { return .audio }
        if type.conforms(to: .movie) || type.conforms(to: .video) || type.conforms(to: .audiovisualContent) { return .video }
        if documentTypes.contains(where: { type.conforms(to: $0) }) { return .document }
        return nil
    }

    static func isMarkdown(_ url: URL) -> Bool { markdownExtensions.contains(url.pathExtension.lowercased()) }
    static func isPDF(_ url: URL) -> Bool { url.pathExtension.lowercased() == "pdf" }
    /// 带标题、编号、脚注这些结构的文档：转 PDF、网页时先读出结构，再用内置的版式排（docs/converter-design.md 17）。
    static func isStructured(_ url: URL) -> Bool { ["docx", "odt", "epub"].contains(url.pathExtension.lowercased()) }

    /// 这个文件能转成哪些格式（菜单里按这个过滤）。
    static func formats(for url: URL, category: ConvertCategory) -> [OutputFormat] {
        switch category {
        case .document:
            if isPDF(url) { return [.txt, .pdfPages] }
            let ext = url.pathExtension.lowercased()
            return OutputFormat.choices(for: .document).filter { $0.fileExtension != ext && !(isMarkdown(url) && $0 == .markdown) }
        default:
            return OutputFormat.choices(for: category)
        }
    }

    /// 启动器里输入的格式落到这个文件上是哪一种：「pdf」对文档和图片、「gif」对视频和图片各是一种格式。转不了返回 nil。
    static func format(matching format: OutputFormat, for url: URL, category: ConvertCategory) -> OutputFormat? {
        let choices = formats(for: url, category: category)
        return choices.first { $0 == format } ?? choices.first { !format.fileExtension.isEmpty && $0.fileExtension == format.fileExtension }
    }
}

// MARK: - 输出文件名

/// 输出放在哪、叫什么：默认放在原文件旁边；同名时改成「名字 2.jpg」，绝不覆盖。
nonisolated enum OutputNamer {
    /// - Parameters:
    ///   - reserved: 已经分给别的任务、还没写出来的路径（同一批里两个文件同名时不撞）。
    ///   - sourceIsName: source 本身就是想要的输出名（合成 PDF、PDF 拆成的文件夹），不必避开它。
    static func destination(for source: URL, fileExtension: String, folder: URL?, reserved: Set<String> = [],
                            sourceIsName: Bool = false, fileManager: FileManager = .default) -> URL {
        // 输出是文件夹（PDF 每页一张图）时，source 传「名字 页面」这样不带扩展名的路径，扩展名也传空。
        let directory = folder ?? source.deletingLastPathComponent()
        let base = source.deletingPathExtension().lastPathComponent
        let ext = fileExtension.isEmpty ? source.pathExtension : fileExtension
        func candidate(_ index: Int) -> URL {
            let name = index == 1 ? base : "\(base) \(index)"
            let url = directory.appendingPathComponent(name)
            return ext.isEmpty ? url : url.appendingPathExtension(ext)
        }
        var index = 1
        while true {
            let url = candidate(index)
            // 和原文件同名（保持原格式只压缩）也算被占用。
            if sourceIsName || url.standardizedFileURL.path != source.standardizedFileURL.path,
               !fileManager.fileExists(atPath: url.path), !reserved.contains(url.standardizedFileURL.path) {
                return url
            }
            index += 1
        }
    }
}

nonisolated enum ConvertError: LocalizedError {
    case unreadable(String)
    case unsupported(String)
    case needsTool(ExternalTool)
    case failed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case let .unreadable(message), let .unsupported(message), let .failed(message): message
        case let .needsTool(tool): "需要 \(tool.title)（终端里运行 \(tool.installHint) 安装）"
        case .cancelled: "已取消"
        }
    }
}
