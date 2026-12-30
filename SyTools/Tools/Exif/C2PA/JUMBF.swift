import Foundation

/// JUMBF 盒子（ISO/IEC 19566-5）。C2PA 的清单仓库就是一棵 JUMBF 盒子树：
/// 超级盒子（jumb）里先是描述盒子（jumd，带类型和标签），再是内容盒子（cbor、json、bidb……）或下一层超级盒子。
nonisolated struct JUMBFBox: Sendable {
    /// 四字符类型：jumb、jumd、cbor、json、bfdb、bidb、uuid、c2sh……
    var type: String
    /// 整个盒子（含头部）在数据里的范围。
    var range: Range<Int>
    /// 头部之后的内容范围。
    var payload: Range<Int>
    /// 超级盒子的描述（jumd）。
    var description: JUMBFDescription?
    /// 超级盒子里的内容盒子（不含 jumd）。
    var children: [JUMBFBox]

    var label: String? { description?.label }

    /// 第一个指定类型的内容盒子。
    func child(_ type: String) -> JUMBFBox? { children.first { $0.type == type } }

    /// 按标签找下一层的超级盒子。
    func superbox(labeled label: String) -> JUMBFBox? { children.first { $0.type == "jumb" && $0.label == label } }
}

nonisolated struct JUMBFDescription: Sendable {
    /// 16 字节的类型 UUID。C2PA 的几种：c2pa（清单仓库）、c2ma（清单）、c2as（断言仓库）、c2cl（声明）、c2cs（签名）……
    var typeUUID: Data
    var label: String?
    var id: UInt32?

    /// 类型 UUID 的前 4 个字节写成文字（c2pa、c2ma、cbor、json……）。
    var typeCode: String { String(decoding: typeUUID.prefix(4), as: UTF8.self) }
}

nonisolated enum JUMBFParser {
    /// 解析一段数据里的所有顶层盒子。数据损坏时返回能解析出的部分。
    static func parse(_ data: Data, in range: Range<Int>? = nil, depth: Int = 0) -> [JUMBFBox] {
        let bounds = range ?? data.startIndex..<data.endIndex
        var boxes: [JUMBFBox] = []
        var offset = bounds.lowerBound
        while offset + 8 <= bounds.upperBound, depth < 32 {
            var length = Int(readUInt32(data, offset))
            let type = String(decoding: data[offset + 4..<offset + 8], as: UTF8.self)
            var headerLength = 8
            if length == 1 {
                guard offset + 16 <= bounds.upperBound else { break }
                length = Int(clamping: readUInt64(data, offset + 8))
                headerLength = 16
            } else if length == 0 {
                length = bounds.upperBound - offset
            }
            guard length >= headerLength, offset + length <= bounds.upperBound else { break }
            let boxRange = offset..<offset + length
            let payload = offset + headerLength..<offset + length
            var box = JUMBFBox(type: type, range: boxRange, payload: payload, description: nil, children: [])
            if type == "jumb" {
                let inner = parse(data, in: payload, depth: depth + 1)
                if let first = inner.first, first.type == "jumd" {
                    box.description = parseDescription(data, first.payload)
                    box.children = Array(inner.dropFirst())
                } else {
                    box.children = inner
                }
            }
            boxes.append(box)
            offset += length
        }
        return boxes
    }

    /// 描述盒子：类型 UUID（16 字节）、开关（1 字节）、标签（以 0 结尾，开关 0x02）、编号（4 字节，开关 0x04）。
    static func parseDescription(_ data: Data, _ payload: Range<Int>) -> JUMBFDescription? {
        guard payload.count >= 17 else { return nil }
        let uuid = Data(data[payload.lowerBound..<payload.lowerBound + 16])
        let toggles = data[payload.lowerBound + 16]
        var offset = payload.lowerBound + 17
        var label: String?
        if toggles & 0x02 != 0 {
            let end = data[offset..<payload.upperBound].firstIndex(of: 0) ?? payload.upperBound
            label = String(decoding: data[offset..<end], as: UTF8.self)
            offset = min(end + 1, payload.upperBound)
        }
        var id: UInt32?
        if toggles & 0x04 != 0, offset + 4 <= payload.upperBound {
            id = readUInt32(data, offset)
        }
        return JUMBFDescription(typeUUID: uuid, label: label, id: id)
    }

    static func readUInt32(_ data: Data, _ offset: Int) -> UInt32 {
        data[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }

    static func readUInt64(_ data: Data, _ offset: Int) -> UInt64 {
        data[offset..<offset + 8].reduce(0) { $0 << 8 | UInt64($1) }
    }
}

/// 在各种文件格式里找 C2PA 清单仓库（JUMBF 数据）。只读文件。
nonisolated enum C2PALocator {
    struct Found: Sendable {
        /// 拼好的清单仓库数据（JPEG 里分在多个 APP11 段，这里已经接起来）。
        var store: Data
        /// 在文件里的位置说明（显示用）。
        var location: String
    }

    static func locate(in file: Data) -> Found? {
        guard file.count >= 12 else { return nil }
        let head = [UInt8](file.prefix(12))
        if head[0] == 0xFF, head[1] == 0xD8 { return jpeg(file) }
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return png(file) }
        if head.starts(with: Array("RIFF".utf8)), Array(head[8..<12]) == Array("WEBP".utf8) { return riff(file) }
        if head.starts(with: [0x49, 0x49, 0x2A, 0x00]) || head.starts(with: [0x4D, 0x4D, 0x00, 0x2A]) { return tiff(file) }
        if Array(head[4..<8]) == Array("ftyp".utf8) { return bmff(file) }
        return nil
    }

    // MARK: - JPEG：APP11 段（JPEG XT 的 JUMBF 封装）

    /// 每个 APP11 段：长度(2) "JP"(2) 盒子实例号(2) 包序号(4)，然后是盒子数据。
    /// 同一个盒子分成多段时，每段都重复盒子头（LBox、TBox），拼接时后面的段要去掉重复的头。
    static func jpeg(_ file: Data) -> Found? {
        var offset = 2
        var segments: [UInt16: [(sequence: UInt32, data: Data)]] = [:]
        var order: [UInt16] = []
        while offset + 4 <= file.count {
            guard file[offset] == 0xFF else { break }
            let marker = file[offset + 1]
            if marker == 0xD8 || marker == 0x01 || (0xD0...0xD7).contains(marker) { offset += 2; continue }
            if marker == 0xDA || marker == 0xD9 { break } // 图像数据开始：后面不会再有 APP 段
            let length = Int(file[offset + 2]) << 8 | Int(file[offset + 3])
            guard length >= 2, offset + 2 + length <= file.count else { break }
            let segment = offset + 4..<offset + 2 + length
            if marker == 0xEB, segment.count >= 8, file[segment.lowerBound] == 0x4A, file[segment.lowerBound + 1] == 0x50 {
                let instance = UInt16(file[segment.lowerBound + 2]) << 8 | UInt16(file[segment.lowerBound + 3])
                let sequence = JUMBFParser.readUInt32(file, segment.lowerBound + 4)
                let body = Data(file[segment.lowerBound + 8..<segment.upperBound])
                if segments[instance] == nil { order.append(instance) }
                segments[instance, default: []].append((sequence, body))
            }
            offset += 2 + length
        }
        for instance in order {
            let parts = segments[instance, default: []].sorted { $0.sequence < $1.sequence }
            guard var store = parts.first?.data, store.count >= 8 else { continue }
            let headerLength = JUMBFParser.readUInt32(store, store.startIndex) == 1 ? 16 : 8
            for part in parts.dropFirst() where part.data.count > headerLength {
                store.append(part.data.dropFirst(headerLength))
            }
            store = Data(store)
            if isC2PAStore(store) { return Found(store: store, location: "JPEG 的 APP11 段（\(parts.count) 段）") }
        }
        return nil
    }

    // MARK: - PNG：caBX 块

    static func png(_ file: Data) -> Found? {
        var offset = 8
        while offset + 12 <= file.count {
            let length = Int(JUMBFParser.readUInt32(file, offset))
            let type = String(decoding: file[offset + 4..<offset + 8], as: UTF8.self)
            guard offset + 12 + length <= file.count else { break }
            if type == "caBX" {
                let store = Data(file[offset + 8..<offset + 8 + length])
                if isC2PAStore(store) { return Found(store: store, location: "PNG 的 caBX 块") }
            }
            if type == "IEND" { break }
            offset += 12 + length
        }
        return nil
    }

    // MARK: - WebP：RIFF 里的 C2PA 块

    static func riff(_ file: Data) -> Found? {
        var offset = 12
        while offset + 8 <= file.count {
            let id = String(decoding: file[offset..<offset + 4], as: UTF8.self)
            let length = Int(file[offset + 4]) | Int(file[offset + 5]) << 8 | Int(file[offset + 6]) << 16 | Int(file[offset + 7]) << 24
            guard offset + 8 + length <= file.count else { break }
            if id == "C2PA" {
                let store = Data(file[offset + 8..<offset + 8 + length])
                if isC2PAStore(store) { return Found(store: store, location: "WebP 的 C2PA 块") }
            }
            offset += 8 + length + (length & 1)
        }
        return nil
    }

    // MARK: - TIFF / DNG：标签 52545

    static func tiff(_ file: Data) -> Found? {
        let little = file[0] == 0x49
        func u16(_ offset: Int) -> Int {
            guard offset + 2 <= file.count else { return 0 }
            return little ? Int(file[offset]) | Int(file[offset + 1]) << 8 : Int(file[offset]) << 8 | Int(file[offset + 1])
        }
        func u32(_ offset: Int) -> Int {
            guard offset + 4 <= file.count else { return 0 }
            let bytes = (0..<4).map { Int(file[offset + $0]) }
            return little ? bytes[0] | bytes[1] << 8 | bytes[2] << 16 | bytes[3] << 24 : bytes[0] << 24 | bytes[1] << 16 | bytes[2] << 8 | bytes[3]
        }
        let ifd = u32(4)
        let count = u16(ifd)
        guard count > 0, count < 1000 else { return nil }
        for index in 0..<count {
            let entry = ifd + 2 + index * 12
            guard entry + 12 <= file.count else { break }
            if u16(entry) == 52545 {
                let length = u32(entry + 4)
                let start = length <= 4 ? entry + 8 : u32(entry + 8)
                guard start >= 0, start + length <= file.count else { return nil }
                let store = Data(file[start..<start + length])
                return isC2PAStore(store) ? Found(store: store, location: "TIFF 标签 52545") : nil
            }
        }
        return nil
    }

    // MARK: - HEIC / AVIF / MP4 等：顶层的 C2PA uuid 盒子

    static let bmffUUID: [UInt8] = [0xD8, 0xFE, 0xC3, 0xD6, 0x1B, 0x0E, 0x48, 0x3C, 0x92, 0x97, 0x58, 0x28, 0x87, 0x7E, 0xC4, 0x81]

    /// uuid 盒子：用户类型(16) 版本和标志(4) 用途（以 0 结尾的字符串，"manifest"）默克尔偏移(8)，然后是清单仓库。
    static func bmff(_ file: Data) -> Found? {
        var offset = 0
        while offset + 8 <= file.count {
            var size = Int(JUMBFParser.readUInt32(file, offset))
            let type = String(decoding: file[offset + 4..<offset + 8], as: UTF8.self)
            var header = 8
            if size == 1 {
                guard offset + 16 <= file.count else { break }
                size = Int(clamping: JUMBFParser.readUInt64(file, offset + 8))
                header = 16
            } else if size == 0 {
                size = file.count - offset
            }
            guard size >= header, offset + size <= file.count else { break }
            if type == "uuid", size >= header + 16, Array(file[offset + header..<offset + header + 16]) == bmffUUID {
                var cursor = offset + header + 16 + 4
                let end = offset + size
                if let zero = file[cursor..<end].firstIndex(of: 0) {
                    let purpose = String(decoding: file[cursor..<zero], as: UTF8.self)
                    cursor = zero + 1 + 8
                    if purpose == "manifest", cursor < end {
                        let store = Data(file[cursor..<end])
                        if isC2PAStore(store) { return Found(store: store, location: "媒体文件的 C2PA uuid 盒子") }
                    }
                }
            }
            offset += size
        }
        return nil
    }

    /// 最外层是标签为 c2pa 的超级盒子。
    static func isC2PAStore(_ data: Data) -> Bool {
        guard let first = JUMBFParser.parse(data).first else { return false }
        return first.type == "jumb" && first.label == "c2pa"
    }

    /// 其他格式的兜底：文件里出现了 C2PA 清单仓库的特征（jumb + jumd + c2pa），但格式暂不支持解析。
    static func containsC2PASignature(_ file: Data) -> Bool {
        let pattern = Data("jumdc2pa".utf8)
        return file.range(of: pattern) != nil
    }
}
