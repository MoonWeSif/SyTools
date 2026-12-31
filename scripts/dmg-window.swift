// 布置 DMG 打开后的窗口：画背景图，写好图标位置。由 scripts/make-dmg.sh 调用：
//   swift scripts/dmg-window.swift <已挂载的磁盘> <App 文件名> <「应用程序」替身的文件名>
//
// 访达把窗口布局存在 .DS_Store 里。通常的做法是用 AppleScript 操作访达来生成，但那要弹窗口、要授权，
// 在云端机器上不可靠，所以这里直接写这个文件。格式没有官方文档，这里只写用得到的部分：
// 一个「伙伴分配器」文件，里面是一棵只有一个节点的 B 树，每条记录是（文件名，属性，值）。
import AppKit

guard CommandLine.arguments.count == 4 else {
    FileHandle.standardError.write(Data("用法：dmg-window.swift <磁盘> <App 文件名> <替身文件名>\n".utf8))
    exit(1)
}
let volume = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let appName = CommandLine.arguments[2]
let linkName = CommandLine.arguments[3]

// 单位都是点，原点在左上角。
let content = NSSize(width: 600, height: 400)
let titleBar: CGFloat = 32
let iconSize: CGFloat = 128
let appCenter = NSPoint(x: 155, y: 180)
let linkCenter = NSPoint(x: 445, y: 180)

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(1)
}

// MARK: - 背景图（普通屏和 Retina 各一份，放在同一个 TIFF 里）

func background(scale: CGFloat) -> NSBitmapImageRep {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(content.width * scale), pixelsHigh: Int(content.height * scale),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )?.retagging(with: .sRGB) else { fail("画不了背景图") }
    rep.size = content
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    NSGradient(starting: NSColor(srgbRed: 0.985, green: 0.985, blue: 1, alpha: 1),
               ending: NSColor(srgbRed: 0.925, green: 0.937, blue: 0.985, alpha: 1))?
        .draw(in: NSRect(origin: .zero, size: content), angle: -90)

    // 箭头，用图标的紫到蓝。AppKit 的原点在左下角，要翻过来。
    let y = content.height - appCenter.y
    let arrow = NSBezierPath()
    arrow.move(to: NSPoint(x: 262, y: y))
    arrow.line(to: NSPoint(x: 336, y: y))
    arrow.move(to: NSPoint(x: 314, y: y + 22))
    arrow.line(to: NSPoint(x: 336, y: y))
    arrow.line(to: NSPoint(x: 314, y: y - 22))
    let outline = arrow.cgPath.copy(strokingWithWidth: 8, lineCap: .round, lineJoin: .round, miterLimit: 10)
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(cgPath: outline).addClip()
    NSGradient(starting: NSColor(srgbRed: 0.56, green: 0.47, blue: 1, alpha: 1),
               ending: NSColor(srgbRed: 0.157, green: 0.478, blue: 1, alpha: 1))?
        .draw(in: NSRect(x: 258, y: y - 30, width: 84, height: 60), angle: 0)
    NSGraphicsContext.restoreGraphicsState()

    let style = NSMutableParagraphStyle()
    style.alignment = .center
    NSAttributedString(string: "把 SyTools 拖到「应用程序」文件夹", attributes: [
        .font: NSFont.systemFont(ofSize: 15, weight: .medium),
        .foregroundColor: NSColor(srgbRed: 0.28, green: 0.30, blue: 0.38, alpha: 1),
        .paragraphStyle: style,
    ]).draw(in: NSRect(x: 0, y: 52, width: content.width, height: 24))
    return rep
}

let folder = volume.appendingPathComponent(".background", isDirectory: true)
let picture = folder.appendingPathComponent("background.tiff")
do {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    guard let tiff = NSBitmapImageRep.representationOfImageReps(
        in: [background(scale: 1), background(scale: 2)], using: .tiff, properties: [.compressionMethod: NSBitmapImageRep.TIFFCompression.lzw.rawValue]
    ) else { fail("存不了背景图") }
    try tiff.write(to: picture)
} catch { fail("写背景图失败：\(error.localizedDescription)") }

// MARK: - 背景图的位置：旧式「替身」和新式「书签」都写，不同版本的访达认的不一样

/// 旧式替身。生成它的函数早已不在 Swift 里开放，但系统里一直有，只能按名字取。
func aliasRecord(of url: URL) -> Data? {
    typealias NewAlias = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>, UInt32, UnsafeMutablePointer<UnsafeMutablePointer<UnsafeMutableRawPointer?>?>, UnsafeMutablePointer<UInt8>?) -> Int32
    typealias HandleSize = @convention(c) (UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> Int
    guard let library = dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY),
          let make = dlsym(library, "FSNewAliasFromPath"), let measure = dlsym(library, "GetHandleSize") else { return nil }
    var handle: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
    guard unsafeBitCast(make, to: NewAlias.self)(nil, url.path, 0, &handle, nil) == 0,
          let handle, let bytes = handle.pointee else { return nil }
    return Data(bytes: bytes, count: unsafeBitCast(measure, to: HandleSize.self)(handle))
}

guard let bookmark = try? picture.bookmarkData() else { fail("生成不了背景图的书签") }

// MARK: - .DS_Store

extension Data {
    mutating func append(_ value: UInt32) { Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) } }
    mutating func append(ascii: String) { append(contentsOf: ascii.utf8) }
    func padded(to length: Int) -> Data { self + Data(count: Swift.max(0, length - count)) }
}

func record(_ file: String, _ key: String, blob: Data) -> Data {
    var data = Data()
    data.append(UInt32(file.utf16.count))
    for unit in file.utf16 { Swift.withUnsafeBytes(of: unit.bigEndian) { data.append(contentsOf: $0) } }
    data.append(ascii: key)
    data.append(ascii: "blob")
    data.append(UInt32(blob.count))
    data.append(blob)
    return data
}

func plist(_ values: [String: Any]) -> Data {
    guard let data = try? PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0) else { fail("写不了窗口设置") }
    return data
}

func position(_ point: NSPoint) -> Data {
    var data = Data()
    for value in [UInt32(point.x), UInt32(point.y), 0xFFFF_FFFF, 0xFFFF_0000] { data.append(value) }
    return data
}

let window = plist([
    "WindowBounds": "{{240, 180}, {\(Int(content.width)), \(Int(content.height + titleBar))}}",
    "ShowSidebar": false, "ContainerShowSidebar": false, "ShowToolbar": false, "ShowTabView": false,
    "ShowStatusBar": false, "ShowPathbar": false, "PreviewPaneVisibility": false, "SidebarWidth": 0,
])
var icons: [String: Any] = [
    "viewOptionsVersion": 1, "arrangeBy": "none", "iconSize": Double(iconSize), "textSize": 13.0,
    "labelOnBottom": true, "showIconPreview": false, "showItemInfo": false,
    "gridSpacing": 100.0, "gridOffsetX": 0.0, "gridOffsetY": 0.0, "scrollPositionX": 0.0, "scrollPositionY": 0.0,
    "backgroundType": 2, "backgroundColorRed": 1.0, "backgroundColorGreen": 1.0, "backgroundColorBlue": 1.0,
]
if let alias = aliasRecord(of: picture) { icons["backgroundImageAlias"] = alias }

// 记录要按文件名、再按属性名排好序。
let records = [
    record(".", "bwsp", blob: window),
    record(".", "icvp", blob: plist(icons)),
    record(".", "pBBk", blob: bookmark),
] + [(appName, appCenter), (linkName, linkCenter)]
    .sorted { Array($0.0.lowercased().utf16).lexicographicallyPrecedes(Array($1.0.lowercased().utf16)) }
    .map { record($0.0, "Iloc", blob: position($0.1)) }

// 三个块（位置都从文件第 4 字节算起，低 5 位是大小的对数）：0 号目录在 2048，1 号 B 树信息在 32，2 号节点在 nodeOffset。
let nodeLog = 13, nodeOffset = 1 << nodeLog
var node = Data()
node.append(UInt32(0))
node.append(UInt32(records.count))
records.forEach { node.append($0) }
guard node.count <= 1 << nodeLog else { fail("窗口布局放不下（\(node.count) 字节）") }

var tree = Data()
for value in [2, 0, UInt32(records.count), 1, 0x1000] { tree.append(value) }

var directory = Data()
directory.append(UInt32(3))
directory.append(UInt32(0))
var addresses = Data()
for value in [2048 | 11, 32 | 5, nodeOffset | nodeLog] { addresses.append(UInt32(value)) }
directory.append(addresses.padded(to: 1024))
directory.append(UInt32(1))
directory.append(contentsOf: [4])
directory.append(ascii: "DSDB")
directory.append(UInt32(1))
for power in 0..<32 {
    // 每种大小的空闲块：2 的 n 次方处正好有一块，除了已经用掉的三块。
    if power > 5, power < 31, power != 11, power != nodeLog {
        directory.append(UInt32(1))
        directory.append(UInt32(1) << UInt32(power))
    } else {
        directory.append(UInt32(0))
    }
}

var file = Data()
file.append(UInt32(1))
file.append(ascii: "Bud1")
for value in [2048, UInt32(directory.count), 2048] { file.append(value) }
file.append(contentsOf: [0, 0, 0x10, 0x0C, 0, 0, 0, 0x87, 0, 0, 0x20, 0x0B, 0, 0, 0, 0])
file = file.padded(to: 4 + 32) + tree
file = file.padded(to: 4 + 2048) + directory
file = file.padded(to: 4 + nodeOffset) + node.padded(to: 1 << nodeLog)
do { try file.write(to: volume.appendingPathComponent(".DS_Store")) } catch { fail("写窗口布局失败：\(error.localizedDescription)") }
