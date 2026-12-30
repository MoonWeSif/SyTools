import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 抓取网页 HTML（用于获取标题和图标）。正确处理 GBK 等中文编码。
nonisolated enum HTMLFetcher {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 15
        configuration.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15",
            "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
        ]
        return URLSession(configuration: configuration)
    }()

    static func fetch(_ url: URL, limit: Int = 600_000) async -> (html: String, finalURL: URL)? {
        var request = URLRequest(url: url)
        request.setValue("text/html,application/xhtml+xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode < 400
        else { return nil }
        let body = data.count > limit ? data.prefix(limit) : data
        let html = decode(Data(body), contentType: http.value(forHTTPHeaderField: "Content-Type"))
        return (html, http.url ?? url)
    }

    static func decode(_ data: Data, contentType: String?) -> String {
        let declared = charset(fromContentType: contentType) ?? charset(fromMeta: data)
        if let name = declared, let encoding = encoding(forCharset: name), encoding != .utf8,
           let text = String(data: data, encoding: encoding) {
            return text
        }
        if let text = String(data: data, encoding: .utf8) {
            return text
        }
        // 没声明编码且不是合法 UTF-8：中文网站多半是 GB18030。
        if let gb = encoding(forCharset: "gb18030"), let text = String(data: data, encoding: gb) {
            return text
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func charset(fromContentType contentType: String?) -> String? {
        guard let contentType, let range = contentType.range(of: "charset=", options: .caseInsensitive) else { return nil }
        return contentType[range.upperBound...]
            .split(separator: ";").first
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"'")) }
    }

    private static func charset(fromMeta data: Data) -> String? {
        let head = String(decoding: data.prefix(4096), as: UTF8.self)
        guard let regex = try? NSRegularExpression(pattern: #"charset\s*=\s*["']?([A-Za-z0-9_\-]+)"#, options: .caseInsensitive),
              let match = regex.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)),
              let range = Range(match.range(at: 1), in: head)
        else { return nil }
        return String(head[range])
    }

    private static func encoding(forCharset name: String) -> String.Encoding? {
        var normalized = name.lowercased()
        if ["gbk", "gb2312", "x-gbk", "gb_2312-80"].contains(normalized) { normalized = "gb18030" }
        let cf = CFStringConvertIANACharSetNameToEncoding(normalized as CFString)
        guard cf != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }
}

nonisolated enum PageMetadata {
    /// 获取网页标题：优先 <title>，其次 og:title。
    static func fetchTitle(for url: URL) async -> String? {
        guard let (html, _) = await HTMLFetcher.fetch(url) else { return nil }
        if let title = firstMatch(#"<title[^>]*>([\s\S]*?)</title>"#, in: html) {
            let cleaned = HTMLText.collapseWhitespace(HTMLText.decodeEntities(title))
            if !cleaned.isEmpty { return cleaned }
        }
        for tag in allMatches(#"<meta\b[^>]*>"#, in: html) {
            let attributes = HTMLText.attributes(inTag: tag)
            if attributes["property"] == "og:title" || attributes["name"] == "twitter:title",
               let content = attributes["content"] {
                let cleaned = HTMLText.collapseWhitespace(HTMLText.decodeEntities(content))
                if !cleaned.isEmpty { return cleaned }
            }
        }
        return nil
    }

    static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }

    static func allMatches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]) }
        }
    }
}

/// 下载网站图标，尽量取高清的：页面里声明的 apple-touch-icon / icon 和 Web 应用清单（manifest）里的图标
/// 按尺寸排序，然后是根目录的 /apple-touch-icon.png，最后才是 /favicon.ico。
nonisolated enum FaviconFetcher {
    static let maxPixel = 128

    static func fetch(host: String, scheme: String) async -> Data? {
        let scheme = scheme == "http" ? "http" : "https"
        guard let base = URL(string: "\(scheme)://\(host)/") else { return nil }

        var scored: [(url: URL, size: Int)] = []
        if let (html, finalURL) = await HTMLFetcher.fetch(base) {
            scored += scoredIconCandidates(in: html, baseURL: finalURL)
            if let manifestURL = manifestURL(in: html, baseURL: finalURL) {
                scored += await manifestIcons(at: manifestURL)
            }
        }
        var candidates = scored.sorted { rank($0.size) > rank($1.size) }.map(\.url)
        for path in ["/apple-touch-icon.png", "/favicon.ico"] {
            if let url = URL(string: path, relativeTo: base)?.absoluteURL { candidates.append(url) }
        }

        var tried = Set<String>()
        for url in candidates where tried.insert(url.absoluteString).inserted {
            if let png = await download(url) {
                return png
            }
        }
        return nil
    }

    /// 越接近 128~256 越好，过大的往后排。
    private static func rank(_ size: Int) -> Int { size <= 256 ? size : 256 - (size - 256) / 8 }

    static func iconCandidates(in html: String, baseURL: URL) -> [URL] {
        scoredIconCandidates(in: html, baseURL: baseURL).sorted { rank($0.size) > rank($1.size) }.map(\.url)
    }

    private static func head(of html: String) -> String {
        if let end = html.range(of: "</head>", options: .caseInsensitive) {
            return String(html[..<end.upperBound])
        }
        return html
    }

    static func manifestURL(in html: String, baseURL: URL) -> URL? {
        for tag in PageMetadata.allMatches(#"<link\b[^>]*>"#, in: head(of: html)) {
            let attributes = HTMLText.attributes(inTag: tag)
            guard attributes["rel"]?.lowercased().split(separator: " ").contains("manifest") == true,
                  let href = attributes["href"], !href.isEmpty
            else { continue }
            return URL(string: HTMLText.decodeEntities(href), relativeTo: baseURL)?.absoluteURL
        }
        return nil
    }

    /// Web 应用清单里的图标。跳过 SVG 和单色图标。
    static func manifestIcons(at url: URL) async -> [(url: URL, size: Int)] {
        guard let (data, response) = try? await HTMLFetcher.session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode ?? 500 < 400,
              data.count < 200_000
        else { return [] }
        return manifestIcons(in: data, baseURL: url)
    }

    static func manifestIcons(in data: Data, baseURL: URL) -> [(url: URL, size: Int)] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let icons = root["icons"] as? [[String: Any]]
        else { return [] }
        return icons.compactMap { icon in
            guard let src = icon["src"] as? String, !src.isEmpty,
                  let url = URL(string: src, relativeTo: baseURL)?.absoluteURL
            else { return nil }
            let type = (icon["type"] as? String ?? "").lowercased()
            let purpose = (icon["purpose"] as? String ?? "any").lowercased()
            if type.contains("svg") || src.lowercased().hasSuffix(".svg") { return nil }
            if purpose.split(separator: " ").allSatisfy({ $0 == "monochrome" }) { return nil }
            let sizes = (icon["sizes"] as? String ?? "").lowercased()
            let size = sizes.split(separator: " ").compactMap { $0.split(separator: "x").first.flatMap { Int($0) } }.max() ?? 0
            return (url, size)
        }
    }

    private static func scoredIconCandidates(in html: String, baseURL: URL) -> [(url: URL, size: Int)] {
        var scored: [(url: URL, size: Int)] = []
        for tag in PageMetadata.allMatches(#"<link\b[^>]*>"#, in: head(of: html)) {
            let attributes = HTMLText.attributes(inTag: tag)
            guard let rel = attributes["rel"]?.lowercased(),
                  let href = attributes["href"], !href.isEmpty
            else { continue }
            let rels = rel.split(separator: " ").map(String.init)
            let isTouchIcon = rels.contains { $0.hasPrefix("apple-touch-icon") }
            guard isTouchIcon || rels.contains("icon"), !rels.contains("mask-icon") else { continue }
            let decodedHref = HTMLText.decodeEntities(href)
            if decodedHref.lowercased().contains(".svg") || (attributes["type"]?.contains("svg") ?? false) { continue }
            guard let url = URL(string: decodedHref, relativeTo: baseURL)?.absoluteURL else { continue }
            var size = isTouchIcon ? 180 : 32
            if let sizes = attributes["sizes"]?.lowercased(),
               let first = sizes.split(separator: " ").first?.split(separator: "x").first,
               let value = Int(first) {
                size = value
            }
            scored.append((url, size))
        }
        return scored
    }

    private static func download(_ url: URL) async -> Data? {
        if url.scheme == "data" {
            guard let comma = url.absoluteString.firstIndex(of: ","),
                  let data = Data(base64Encoded: String(url.absoluteString[url.absoluteString.index(after: comma)...]))
            else { return nil }
            return normalizedPNG(from: data)
        }
        guard let (data, response) = try? await HTMLFetcher.session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode ?? 500 < 400,
              !data.isEmpty
        else { return nil }
        return normalizedPNG(from: data)
    }

    /// 统一转成最大 128px 的 PNG。ICO 里有多个尺寸时取最大的一张。
    static func normalizedPNG(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }

        var bestIndex = 0
        var bestWidth = 0
        for index in 0..<count {
            if let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
               let width = properties[kCGImagePropertyPixelWidth] as? Int, width > bestWidth {
                bestWidth = width
                bestIndex = index
            }
        }

        let image: CGImage?
        if bestWidth > maxPixel {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ]
            image = CGImageSourceCreateThumbnailAtIndex(source, bestIndex, options as CFDictionary)
        } else {
            image = CGImageSourceCreateImageAtIndex(source, bestIndex, nil)
        }
        guard let image, image.width >= 8, image.height >= 8 else { return nil }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}
