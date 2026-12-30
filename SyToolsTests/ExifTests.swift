import AppKit
import CryptoKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import SyTools

// MARK: - 写法

@Suite("照片信息：写法")
struct ExifFormatterTests {
    @Test func exposureTriangle() {
        #expect(ExifFormatter.exposureTime(0.008333) == "1/120 秒")
        #expect(ExifFormatter.exposureTime(0.0004) == "1/2500 秒")
        #expect(ExifFormatter.exposureTime(1.0 / 3) == "1/3 秒")
        #expect(ExifFormatter.exposureTime(2.5) == "2.5 秒")
        #expect(ExifFormatter.fNumber(1.78) == "ƒ/1.78")
        #expect(ExifFormatter.fNumber(2.8) == "ƒ/2.8")
        #expect(ExifFormatter.fNumber(11) == "ƒ/11")
        #expect(ExifFormatter.apertureFromAPEX(2.97) == "ƒ/2.8")
        #expect(ExifFormatter.shutterFromAPEX(6.9) == "1/119 秒" || ExifFormatter.shutterFromAPEX(6.9) == "1/120 秒")
    }

    @Test func exposureBiasUsesThirds() {
        #expect(ExifFormatter.exposureBias(0) == "±0 EV")
        #expect(ExifFormatter.exposureBias(-0.33) == "−1/3 EV")
        #expect(ExifFormatter.exposureBias(0.67) == "+2/3 EV")
        #expect(ExifFormatter.exposureBias(-1.33) == "−1 1/3 EV")
        #expect(ExifFormatter.exposureBias(0.7) == "+0.7 EV")
        #expect(ExifFormatter.exposureBias(2) == "+2 EV")
    }

    @Test func focalAndLens() {
        #expect(ExifFormatter.focalLength(6.765, equivalent: 26) == "6.77 mm（等效 26 mm）")
        #expect(ExifFormatter.focalLength(50, equivalent: 50) == "50 mm")
        #expect(ExifFormatter.lensSpecification([24, 70, 2.8, 2.8]) == "24–70 mm ƒ/2.8")
        #expect(ExifFormatter.lensSpecification([18, 55, 3.5, 5.6]) == "18–55 mm ƒ/3.5–5.6")
        #expect(ExifFormatter.lensSpecification([6.765, 6.765, 1.78, 1.78]) == "6.77 mm ƒ/1.78")
        #expect(ExifFormatter.lensSpecification([0, 0, 0, 0]) == nil)
    }

    @Test func flashIsSpelledOut() {
        #expect(ExifFormatter.flash(16) == "未闪光 · 强制关闭")
        #expect(ExifFormatter.flash(25) == "闪光 · 自动模式")
        #expect(ExifFormatter.flash(0x59) == "闪光 · 自动模式 · 防红眼")
        #expect(ExifFormatter.flash(0x0F) == "闪光 · 强制闪光 · 检测到回闪")
        #expect(ExifFormatter.flash(32) == "没有闪光灯")
    }

    @Test func datesKeepTheirOwnTimeZone() {
        #expect(ExifFormatter.exifDate("2026:10:01 17:42:08", offset: "+08:00") == "2026 年 10 月 1 日 周四 17:42:08（UTC+8）")
        #expect(ExifFormatter.exifDate("2026:10:01 17:42:08", offset: "+08:00", subsecond: "12") == "2026 年 10 月 1 日 周四 17:42:08.12（UTC+8）")
        // 没有时区：不去猜。
        #expect(ExifFormatter.exifDate("2026:10:01 17:42:08") == "2026 年 10 月 1 日 周四 17:42:08（时区未知）")
        #expect(ExifFormatter.timeZoneText("-05:30") == "UTC−5:30")
        #expect(ExifFormatter.timeZoneText("+00:00") == "UTC")
        #expect(ExifFormatter.exifDate("    :  :     :  :  ") == ":  :     :  :")
    }

    @Test func locationFormats() {
        #expect(ExifFormatter.coordinate(31.2304, ref: "N", positive: "N", negative: "S") == "31°13′49.4″ N（31.230400°）")
        #expect(ExifFormatter.coordinate(33.8688, ref: "S", positive: "N", negative: "S") == "33°52′07.7″ S（-33.868800°）")
        #expect(ExifFormatter.altitude(12.5, ref: 0) == "海平面以上 12.5 米")
        #expect(ExifFormatter.altitude(3, ref: 1) == "海平面以下 3 米")
        #expect(ExifFormatter.direction(271.3, ref: "T") == "271.3°（西）")
        #expect(ExifFormatter.direction(44, ref: "M") == "44°（东北，磁北）")
        #expect(ExifFormatter.speed(3.6, ref: "K") == "3.6 km/h")
        #expect(ExifFormatter.gpsTime(.array([.integer(9), .integer(42), .number(8.5)]), date: "2026:10:01") == "2026-10-01 09:42:08 UTC")
    }

    @Test func iptcDateAndTime() {
        #expect(ExifFormatter.iptcDate("20261001", time: "174208+0800") == "2026 年 10 月 1 日 周四 17:42:08（UTC+8）")
        #expect(ExifFormatter.iptcDate("20261001", time: "174208") == "2026 年 10 月 1 日 周四 17:42:08（时区未知）")
        #expect(ExifFormatter.iptcDate("20261001", time: nil) == "2026 年 10 月 1 日 周四")
        #expect(ExifFormatter.iptcDate("bad", time: nil) == "bad")
    }

    @Test func versionsAndMisc() {
        #expect(ExifFormatter.version(.array([.integer(2), .integer(3), .integer(2)])) == "2.32")
        #expect(ExifFormatter.version(.string("0232")) == "2.32")
        #expect(ExifFormatter.version(.array([0x30, 0x32, 0x33, 0x32].map { MetaValue.integer($0) })) == "2.32")
        #expect(ExifFormatter.version(.array([.integer(2), .integer(2), .integer(0), .integer(0)]), dotted: true) == "2.2.0.0")
        #expect(ExifFormatter.components([1, 2, 3, 0]) == "Y Cb Cr")
        #expect(ExifFormatter.megapixels(width: 4032, height: 3024) == "1219 万像素")
        #expect(ExifFormatter.distance(0.45) == "45 厘米")
        #expect(ExifFormatter.distance(4_294_967_295) == "无穷远")
        #expect(ExifFields.digitalSourceTypeName("http://cv.iptc.org/newscodes/digitalsourcetype/trainedAlgorithmicMedia") == "AI 生成")
        #expect(ExifFields.c2paAssertionName("c2pa.ingredient__1") == "原始素材")
        #expect(ExifFields.c2paAssertionName("c2pa.thumbnail.claim.jpeg") == "签名时的缩略图")
    }
}

// MARK: - 读取和分组

/// 造一张各组信息都写满的 JPEG。
private func makeTestJPEG() throws -> URL {
    let context = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("sytools-exif-\(UUID().uuidString).jpg")
    let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
    let properties: [CFString: Any] = [
        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "FUJIFILM", kCGImagePropertyTIFFModel: "X-T5", kCGImagePropertyTIFFSoftware: "Test 1.0"],
        kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifExposureTime: 0.004, kCGImagePropertyExifFNumber: 2.8, kCGImagePropertyExifISOSpeedRatings: [200],
            kCGImagePropertyExifFocalLength: 33.0, kCGImagePropertyExifFocalLenIn35mmFilm: 50,
            kCGImagePropertyExifDateTimeOriginal: "2026:10:01 17:42:08", kCGImagePropertyExifOffsetTimeOriginal: "+08:00",
            kCGImagePropertyExifFlash: 16, kCGImagePropertyExifMeteringMode: 5, kCGImagePropertyExifExposureProgram: 3,
            kCGImagePropertyExifLensModel: "XF33mmF1.4 R LM WR", kCGImagePropertyExifExposureBiasValue: -0.33,
        ],
        kCGImagePropertyGPSDictionary: [
            kCGImagePropertyGPSLatitude: 31.2304, kCGImagePropertyGPSLatitudeRef: "N",
            kCGImagePropertyGPSLongitude: 121.4737, kCGImagePropertyGPSLongitudeRef: "E",
            kCGImagePropertyGPSAltitude: 12.5, kCGImagePropertyGPSImgDirection: 271.3,
        ],
        kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCKeywords: ["测试", "外滩"], kCGImagePropertyIPTCCopyrightNotice: "© Test"],
    ]
    CGImageDestinationAddImage(destination, context.makeImage()!, properties as CFDictionary)
    #expect(CGImageDestinationFinalize(destination))
    return url
}

/// 所有行的编号（含子行）。
private func rowIDs(_ sections: [ExifSection]) -> Set<String> {
    var ids = Set<String>()
    func collect(_ row: ExifRow) { ids.insert(row.id); row.children.forEach(collect) }
    func walk(_ section: ExifSection) { section.rows.forEach(collect); section.subsections.forEach(walk) }
    sections.forEach(walk)
    return ids
}

@Suite("照片信息：读取和分组")
struct ExifPresentationTests {
    @Test func readsAndSummarizesAPhoto() throws {
        let url = try makeTestJPEG()
        defer { try? FileManager.default.removeItem(at: url) }
        let metadata = PhotoMetadataReader.read(url)
        #expect(metadata.readError == nil)
        #expect(metadata.containerType == "public.jpeg")
        #expect(metadata.c2pa == nil)

        let summary = ExifPresenter.summary(metadata)
        #expect(summary.camera == "FUJIFILM X-T5")
        #expect(summary.lens == "XF33mmF1.4 R LM WR")
        #expect(summary.parameters == ["ƒ/2.8", "1/250 秒", "ISO 200", "33 mm（等效 50 mm）", "−1/3 EV", "未闪光"])
        #expect(summary.date == "2026 年 10 月 1 日 周四 17:42:08（UTC+8）")
        #expect(summary.dimensions == "64 × 48 · 3,072 像素")
        #expect(summary.location?.hasPrefix("31°13′49.4″ N · 121°28′25.3″ E · 海拔 12 米 · 朝西") == true || summary.location?.hasPrefix("31°13′49.4″ N · 121°28′25.3″ E · 海拔 13 米 · 朝西") == true)
        #expect(summary.latitude == 31.2304)
        #expect(summary.badges.first == "JPEG")
    }

    /// 读到的每个字段都要出现在某一组里（并进别的行的 N/S 这类除外）。
    @Test func everyFieldIsShownSomewhere() throws {
        var metadata = PhotoMetadataReader.read(try makeTestJPEG())
        // 再加一些字段表里没有的：未知分组、已知分组里的未知字段、顶层未知字段。
        metadata.properties.append(MetaEntry(key: "{Mystery}", value: .dictionary([MetaEntry(key: "Foo", value: .string("bar")),
                                                                                   MetaEntry(key: "Nested", value: .dictionary([MetaEntry(key: "A", value: .integer(1))]))])))
        metadata.properties.append(MetaEntry(key: "SomethingNew", value: .integer(7)))
        let sections = ExifPresenter.sections(metadata)
        let ids = rowIDs(sections)
        for entry in metadata.properties {
            if let fields = entry.value.entries, entry.key.hasPrefix("{") || ExifFields.dictionaryGroups[entry.key] != nil {
                for field in fields {
                    if case .hidden = ExifFields.spec(field.key, in: entry.key)?.format { continue }
                    #expect(ids.contains("\(entry.key)/\(field.key)"), "缺少 \(entry.key)/\(field.key)")
                }
            } else {
                #expect(ids.contains(entry.key), "缺少 \(entry.key)")
            }
        }
        #expect(ids.contains("{Mystery}/Nested/A"))
        // 没有中文名的字段归到「其他」，按字典分小组。
        let other = try #require(sections.first { $0.id == ExifGroup.other.rawValue })
        #expect(other.subsections.contains { $0.title == "Mystery" })
    }

    @Test func groupsAreOrderedAndXMPIsDeduplicated() throws {
        let url = try makeTestJPEG()
        defer { try? FileManager.default.removeItem(at: url) }
        let sections = ExifPresenter.sections(PhotoMetadataReader.read(url))
        let titles = sections.map(\.title)
        #expect(titles.prefix(4) == ["相机与镜头", "曝光", "时间", "位置"])
        // 系统把 EXIF、GPS 也换成 XMP 给出来：这些不再在 XMP 组里重复。
        let xmpKeys = sections.first { $0.id == ExifGroup.xmp.rawValue }?.subsections.flatMap { $0.rows.map(\.key) } ?? []
        #expect(!xmpKeys.contains { $0.hasPrefix("exif:") || $0.hasPrefix("tiff:") })
        #expect(!xmpKeys.contains("dc:rights"))
        // 曝光组的前几行是光圈、快门、ISO。
        let exposure = try #require(sections.first { $0.id == ExifGroup.exposure.rawValue })
        #expect(exposure.rows.prefix(3).map(\.label) == ["光圈", "快门", "ISO"])
        let flash = try #require(exposure.rows.first { $0.key == "Flash" })
        #expect(flash.value == "未闪光 · 强制关闭")
        #expect(flash.raw == "16")
    }

    @Test func searchKeepsMatchingRowsOnly() throws {
        let url = try makeTestJPEG()
        defer { try? FileManager.default.removeItem(at: url) }
        let sections = ExifPresenter.sections(PhotoMetadataReader.read(url))
        let filtered = sections.compactMap { $0.filtered("镜头") }
        #expect(filtered.map(\.title) == ["相机与镜头"])
        #expect(sections.compactMap { $0.filtered("ExposureTime") }.flatMap(\.rows).map(\.label) == ["快门"])
        #expect(sections.compactMap { $0.filtered("没有这个字段") }.isEmpty)
    }

    @Test func readsSystemHEICAndNonImages() throws {
        if let heic = try? FileManager.default.contentsOfDirectory(atPath: "/System/Library/Desktop Pictures").first(where: { $0.hasSuffix(".heic") }) {
            let metadata = PhotoMetadataReader.read(URL(fileURLWithPath: "/System/Library/Desktop Pictures/\(heic)"))
            #expect(metadata.readError == nil)
            #expect(metadata.imageCount >= 1)
            #expect(ExifPresenter.summary(metadata).badges.contains("HEIC"))
        }
        let text = FileManager.default.temporaryDirectory.appendingPathComponent("sytools-exif-\(UUID().uuidString).txt")
        try "not an image".write(to: text, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: text) }
        #expect(PhotoMetadataReader.read(text).readError != nil)
    }

    @Test func copiesAsTextAndJSON() throws {
        let url = try makeTestJPEG()
        defer { try? FileManager.default.removeItem(at: url) }
        let metadata = PhotoMetadataReader.read(url)
        let text = ExifPresenter.plainText(metadata, presentation: ExifPresenter.present(metadata))
        #expect(text.contains("【曝光】"))
        #expect(text.contains("快门：1/250 秒"))
        let json = ExifPresenter.json(metadata)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect((object["properties"] as? [String: Any])?["{Exif}"] != nil)
    }

    @Test func iccHeaderIsParsed() throws {
        let data = try #require(CGColorSpace(name: CGColorSpace.displayP3)?.copyICCData() as Data?)
        let icc = try #require(PhotoMetadataReader.parseICCHeader(data))
        #expect(icc.colorSpace == "RGB")
        #expect(icc.deviceClass == "mntr")
        #expect(icc.size == data.count)
    }
}

// MARK: - C2PA

/// 拼 JUMBF 盒子。
private func box(_ type: String, _ payload: Data) -> Data {
    var data = Data()
    data.append(contentsOf: withUnsafeBytes(of: UInt32(payload.count + 8).bigEndian, Array.init))
    data.append(Data(type.utf8))
    data.append(payload)
    return data
}

private func superbox(_ label: String, _ children: [Data]) -> Data {
    var description = Data(repeating: 0, count: 16)
    description.append(0x03)
    description.append(Data(label.utf8))
    description.append(0)
    return box("jumb", box("jumd", description) + children.reduce(Data(), +))
}

private func cborBox(_ value: CBOR) -> Data { box("cbor", CBOREncoder.encode(value)) }

/// 一份最小的清单仓库：一个内容哈希断言、一份声明（登记了断言的哈希）。
private func makeStore(dataHash: Data, exclusion: Range<Int>, tamperAssertion: Bool = false) -> Data {
    let hashAssertion = CBOR.map([
        CBORPair(key: .text("exclusions"), value: .array([.map([
            CBORPair(key: .text("start"), value: .unsigned(UInt64(exclusion.lowerBound))),
            CBORPair(key: .text("length"), value: .unsigned(UInt64(exclusion.count))),
        ])])),
        CBORPair(key: .text("name"), value: .text("jumbf manifest")),
        CBORPair(key: .text("hash"), value: .bytes(dataHash)),
    ])
    let assertionBox = superbox("c2pa.hash.data", [cborBox(hashAssertion)])
    let assertionPayload = assertionBox.dropFirst(8)
    var assertionHash = Data(SHA256.hash(data: assertionPayload))
    if tamperAssertion { assertionHash[0] ^= 0xFF }
    let claim = CBOR.map([
        CBORPair(key: .text("claim_generator"), value: .text("SyTools tests")),
        CBORPair(key: .text("dc:title"), value: .text("test.jpg")),
        CBORPair(key: .text("assertions"), value: .array([.map([
            CBORPair(key: .text("url"), value: .text("self#jumbf=c2pa.assertions/c2pa.hash.data")),
            CBORPair(key: .text("hash"), value: .bytes(assertionHash)),
        ])])),
        CBORPair(key: .text("alg"), value: .text("sha256")),
    ])
    let manifest = superbox("urn:uuid:test", [
        superbox("c2pa.assertions", [assertionBox]),
        superbox("c2pa.claim", [cborBox(claim)]),
    ])
    return superbox("c2pa", [manifest])
}

/// JPEG：SOI + APP11（清单仓库，分两段）+ 其余数据。内容哈希排除 APP11 段。
private func makeC2PAJPEG(body: Data, tamperAssertion: Bool = false) -> Data {
    func app11(_ store: Data) -> Data {
        // 分成两段，第二段重复盒子头（LBox、TBox），和 JPEG XT 的写法一样。
        let split = store.count / 2
        let header = store.prefix(8)
        let parts = [store.prefix(split), header + store.dropFirst(split)]
        var data = Data()
        for (index, part) in parts.enumerated() {
            var segment = Data([0x4A, 0x50, 0x00, 0x01])
            segment.append(contentsOf: withUnsafeBytes(of: UInt32(index + 1).bigEndian, Array.init))
            segment.append(part)
            data.append(contentsOf: [0xFF, 0xEB])
            data.append(contentsOf: withUnsafeBytes(of: UInt16(segment.count + 2).bigEndian, Array.init))
            data.append(segment)
        }
        return data
    }
    let soi = Data([0xFF, 0xD8])
    // 占位的排除范围用同一量级的数，CBOR 编码长度才和真实的一样。
    let placeholder = app11(makeStore(dataHash: Data(repeating: 0, count: 32), exclusion: 2..<1002))
    let exclusion = 2..<(2 + placeholder.count)
    let hash = Data(SHA256.hash(data: soi + body))
    let segments = app11(makeStore(dataHash: hash, exclusion: exclusion, tamperAssertion: tamperAssertion))
    return soi + segments + body
}

@Suite("照片信息：内容凭证（C2PA）")
struct C2PATests {
    @Test func cborRoundTripsAndDecodesTags() throws {
        let value = CBOR.map([
            CBORPair(key: .text("a"), value: .array([.unsigned(1), .negative(-24), .bytes(Data([1, 2])), .bool(true), .null])),
            CBORPair(key: .unsigned(33), value: .text("中文")),
            CBORPair(key: .text("f"), value: .float(1.5)),
        ])
        #expect(try CBORDecoder.decode(CBOREncoder.encode(value)) == value)
        // 半精度浮点、不定长数组、日期标签
        #expect(try CBORDecoder.decode(Data([0xF9, 0x3C, 0x00])) == .float(1.0))
        #expect(try CBORDecoder.decode(Data([0x9F, 0x01, 0x02, 0xFF])) == .array([.unsigned(1), .unsigned(2)]))
        let tagged = try CBORDecoder.decode(CBOREncoder.encode(.tagged(0, .text("2026-10-01T09:42:08Z"))))
        if case .date = tagged.metaValue {} else { Issue.record("日期标签没有转成日期") }
        // 损坏的数据抛错，不崩溃。
        #expect(throws: CBORError.self) { try CBORDecoder.decode(Data([0x5A, 0xFF, 0xFF, 0xFF, 0xFF])) }
    }

    @Test func readsManifestAndVerifiesHashesInJPEG() throws {
        let body = Data((0..<500).map { UInt8($0 % 251) }) + Data([0xFF, 0xD9])
        let file = makeC2PAJPEG(body: body)
        let report = try #require(C2PAReader.read(file: file))
        #expect(report.location.contains("APP11"))
        let manifest = try #require(report.active)
        #expect(manifest.label == "urn:uuid:test")
        #expect(manifest.generator == "SyTools tests")
        #expect(manifest.title == "test.jpg")
        #expect(manifest.validation.content == .passed("文件内容和签名时一致（SHA256）"))
        #expect(manifest.validation.assertions == .passed("1 个断言都和声明一致"))
        if case .failed = manifest.validation.signature {} else { Issue.record("没有签名应当判为失败") }
        #expect(manifest.assertions.first?.hashMatches == true)

        // 改动图像数据：内容哈希不一致。
        var tampered = file
        tampered[tampered.count - 10] ^= 0xFF
        let changed = try #require(C2PAReader.read(file: tampered)?.active)
        if case .failed = changed.validation.content {} else { Issue.record("改过的文件没有被识别出来") }

        // 断言和声明登记的哈希不一致。
        let badClaim = try #require(C2PAReader.read(file: makeC2PAJPEG(body: body, tamperAssertion: true))?.active)
        if case .failed = badClaim.validation.assertions {} else { Issue.record("断言哈希不一致没有被识别出来") }
        #expect(badClaim.assertions.first?.hashMatches == false)
    }

    @Test func locatesStoreInPNGWebPAndBMFF() throws {
        let store = makeStore(dataHash: Data(repeating: 0, count: 32), exclusion: 0..<1)

        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        png.append(contentsOf: withUnsafeBytes(of: UInt32(store.count).bigEndian, Array.init))
        png.append(Data("caBX".utf8) + store + Data(repeating: 0, count: 4))
        png.append(Data([0, 0, 0, 0]) + Data("IEND".utf8) + Data(repeating: 0, count: 4))
        #expect(C2PALocator.locate(in: png)?.location == "PNG 的 caBX 块")

        var webp = Data("RIFF".utf8) + Data(repeating: 0, count: 4) + Data("WEBP".utf8)
        webp.append(Data("C2PA".utf8))
        webp.append(contentsOf: withUnsafeBytes(of: UInt32(store.count).littleEndian, Array.init))
        webp.append(store)
        #expect(C2PALocator.locate(in: webp)?.location == "WebP 的 C2PA 块")

        var uuidPayload = Data(C2PALocator.bmffUUID) + Data(repeating: 0, count: 4) + Data("manifest".utf8) + Data([0]) + Data(repeating: 0, count: 8)
        uuidPayload.append(store)
        let ftyp = box("ftyp", Data("heic".utf8) + Data(repeating: 0, count: 4))
        let heif = ftyp + box("uuid", uuidPayload)
        #expect(C2PALocator.locate(in: heif)?.location == "媒体文件的 C2PA uuid 盒子")
        #expect(C2PAReader.read(file: heif)?.manifests.count == 1)

        // 不是 C2PA 的 JPEG：没有内容凭证。
        #expect(C2PAReader.read(file: Data([0xFF, 0xD8, 0xFF, 0xD9])) == nil)
    }

    @Test func certificateAndTimestampParsing() throws {
        // 系统自带的根证书：能读出主体、颁发者、有效期。
        let query: [CFString: Any] = [kSecClass: kSecClassCertificate, kSecMatchLimit: kSecMatchLimitOne, kSecReturnRef: true,
                                      kSecMatchTrustedOnly: true]
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let certificate = result {
            let der = SecCertificateCopyData(certificate as! SecCertificate) as Data
            let info = try #require(CertificateInfo.parse(der))
            #expect(!info.subjectName.isEmpty)
            #expect(info.notBefore != nil && info.notAfter != nil)
        }
        #expect(CertificateInfo.displayName(["O": "OpenAI", "CN": "OpenAI"]) == "OpenAI")
        #expect(CertificateInfo.displayName(["O": "Adobe", "CN": "Content Credentials"]) == "Adobe · Content Credentials")
        #expect(TimestampToken.parse(Data([0x30, 0x00])).time == nil)
    }

    @Test func assertionFieldsGetChineseNames() {
        let content = MetaValue.dictionary([
            MetaEntry(key: "relationship", value: .string("parentOf")),
            MetaEntry(key: "actions", value: .array([.dictionary([
                MetaEntry(key: "action", value: .string("c2pa.created")),
                MetaEntry(key: "digitalSourceType", value: .string("http://cv.iptc.org/newscodes/digitalsourcetype/trainedAlgorithmicMedia")),
            ])])),
            MetaEntry(key: "customField", value: .integer(1)),
        ])
        let row = C2PAText.localize(ExifPresenter.makeRow(id: "a", key: "c2pa.actions", value: content, spec: nil, siblings: []))
        let relationship = row.children.first { $0.key == "relationship" }
        #expect(relationship?.label == "关系")
        #expect(relationship?.value == "原图")
        let action = row.children.first { $0.key == "actions" }?.children.first?.children
        #expect(action?.first { $0.key == "action" }?.value == "创建")
        #expect(action?.first { $0.key == "digitalSourceType" }?.value == "AI 生成")
        // 没有中文名的保持原字段名。
        #expect(row.children.first { $0.key == "customField" }?.isKnown == false)
    }

    @Test func validationOverallVerdict() {
        var validation = C2PAValidation(signature: .passed("签名完整"), content: .passed("一致"), assertions: .passed("一致"), certificate: .warning("不在信任列表"))
        #expect(validation.overall == .passed("签名有效"))
        validation.content = .notChecked("暂不支持")
        #expect(validation.overall == .passed("签名有效（内容未全部校验）"))
        validation.assertions = .failed("不一致")
        #expect(validation.overall == .failed("校验没有通过"))
    }
}

@Suite("照片信息：入口")
struct ExifEntryTests {
    @Test func launcherOffersFinderSelectionWhenFinderIsFrontmost() {
        let tool = ExifLauncherTool(controller: ExifWindowController())
        #expect(tool.rootSections(for: "", context: LauncherContext()).isEmpty)
        #expect(tool.rootSections(for: "完全不相关的东西", context: LauncherContext()).isEmpty)
        let plain = tool.rootSections(for: "exif", context: LauncherContext()).flatMap(\.items).map(\.title)
        #expect(plain == ["打开照片信息查看器"])
        let finder = NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == "com.apple.finder" }
        if let finder {
            let items = tool.rootSections(for: "照片信息", context: LauncherContext(frontmostApp: finder)).flatMap(\.items).map(\.title)
            #expect(items == ["查看访达所选照片的信息", "打开照片信息查看器"])
        }
    }

    @Test func viewerIsARegisteredToolWindow() {
        // 点 Dock 图标、没有窗口开着时，能回到照片信息窗口。
        #expect(WindowCoordinator.toolWindows[ExifWindowController.identifier] != nil)
        #expect(WindowCoordinator.toolWindows[WindowCoordinator.bookmarksIdentifier] != nil)
        #expect(WindowCoordinator.toolWindows[TranslateWindowController.identifier] != nil)
    }

    @Test func viewerOpensEachFileOnceAndRemoves() {
        let model = ExifViewerModel()
        let a = URL(fileURLWithPath: "/tmp/a.jpg"), b = URL(fileURLWithPath: "/tmp/b.jpg")
        #expect(model.open([a, b]) == 2)
        #expect(model.selectedID == a.path)
        #expect(model.open([b]) == 0)
        #expect(model.selectedID == b.path)
        model.remove(b.path)
        #expect(model.documents.map(\.id) == [a.path])
        #expect(model.selectedID == a.path)
    }
}

@Suite("照片信息：透明背景")
struct ExifTransparencyTests {
    /// 造一张 400×300 的图：可选带透明通道、左半边挖空、画棋盘格。
    private func makeImage(_ type: UTType, alpha: Bool, clearLeftHalf: Bool, checkerboard: Bool) throws -> URL {
        let (width, height) = (400, 300)
        let info = (alpha ? CGImageAlphaInfo.premultipliedLast : CGImageAlphaInfo.noneSkipLast).rawValue
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info))
        if checkerboard {
            for y in stride(from: 0, to: height, by: 20) {
                for x in stride(from: 0, to: width, by: 20) {
                    context.setFillColor(((x + y) / 20) % 2 == 0 ? CGColor(gray: 1, alpha: 1) : CGColor(gray: 0.8, alpha: 1))
                    context.fill(CGRect(x: x, y: y, width: 20, height: 20))
                }
            }
        } else {
            context.setFillColor(CGColor(red: 1, green: 0.3, blue: 0.2, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        if clearLeftHalf {
            context.clear(CGRect(x: 0, y: 0, width: 200, height: 300))
            // 中间一条半透明（30 像素宽，占 7.5%）。
            context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 0.5))
            context.fill(CGRect(x: 170, y: 0, width: 30, height: 300))
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sytools-alpha-\(UUID().uuidString).\(type.preferredFilenameExtension!)")
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        return url
    }

    @Test func tellsRealTransparencyFromDrawnCheckerboard() throws {
        let transparent = try makeImage(.png, alpha: true, clearLeftHalf: true, checkerboard: false)
        let opaqueWithAlpha = try makeImage(.png, alpha: true, clearLeftHalf: false, checkerboard: false)
        let drawnPNG = try makeImage(.png, alpha: false, clearLeftHalf: false, checkerboard: true)
        let drawnJPEG = try makeImage(.jpeg, alpha: false, clearLeftHalf: false, checkerboard: true)
        defer { [transparent, opaqueWithAlpha, drawnPNG, drawnJPEG].forEach { try? FileManager.default.removeItem(at: $0) } }

        let real = try #require(PhotoMetadataReader.read(transparent).transparency)
        #expect(real.hasAlphaChannel)
        #expect(abs(real.clearFraction - 0.425) < 0.001)
        #expect(abs(real.translucentFraction - 0.075) < 0.001)
        #expect(ExifFormatter.transparency(real) == "有透明背景：43% 的像素完全透明，7.5% 半透明")

        let opaque = try #require(PhotoMetadataReader.read(opaqueWithAlpha).transparency)
        #expect(ExifFormatter.transparency(opaque) == "有透明通道，但所有像素都不透明：看到的棋盘格是画出来的")

        for url in [drawnPNG, drawnJPEG] {
            let metadata = PhotoMetadataReader.read(url)
            #expect(ExifFormatter.transparency(try #require(metadata.transparency)) == "没有透明通道：看到的棋盘格是画出来的")
            #expect(!ExifPresenter.summary(metadata).isTransparent)
        }

        let summary = ExifPresenter.summary(PhotoMetadataReader.read(transparent))
        #expect(summary.isTransparent)
        #expect(summary.badges.contains("透明"))
        let image = try #require(ExifPresenter.sections(PhotoMetadataReader.read(transparent)).first { $0.id == ExifGroup.image.rawValue })
        #expect(image.rows.first { $0.key == "Transparency" }?.children.count == 2)
    }

    @Test func percentWording() {
        #expect(ExifFormatter.percent(0) == "0%")
        #expect(ExifFormatter.percent(0.0004) == "不到 0.1%")
        #expect(ExifFormatter.percent(0.075) == "7.5%")
        #expect(ExifFormatter.percent(0.4213) == "42%")
        #expect(ExifFormatter.percent(0.9996) == "超过 99.5%")
        #expect(ExifFormatter.percent(1) == "100%")
    }
}
