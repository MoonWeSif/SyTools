import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Vision

/// 「辅助功能」权限：读选中文字、模拟拷贝 / 粘贴都要用。
enum AccessibilityPermission {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// 没授权时弹出系统的授权提示（系统只在第一次弹，之后要去系统设置里打开）。
    @discardableResult
    static func requestIfNeeded() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// 「屏幕录制」权限：截图翻译要用。
enum ScreenRecordingPermission {
    static var isGranted: Bool { CGPreflightScreenCaptureAccess() }

    @discardableResult
    static func request() -> Bool { CGRequestScreenCaptureAccess() }

    static func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// 剪贴板的完整备份（所有条目、所有类型），模拟拷贝后原样恢复用户原来的内容。
struct PasteboardSnapshot {
    private let items: [[NSPasteboard.PasteboardType: Data]]

    init(_ pasteboard: NSPasteboard) {
        items = (pasteboard.pasteboardItems ?? []).map { item in
            var values: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) { values[type] = data }
            }
            return values
        }
    }

    var isEmpty: Bool { items.isEmpty }

    func restore(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        guard !items.isEmpty else { return }
        let restored = items.map { values -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in values { item.setData(data, forType: type) }
            return item
        }
        pasteboard.writeObjects(restored)
    }
}

/// 模拟按键（⌘C、⌘V）。需要辅助功能权限。
enum KeyPoster {
    /// 等用户松开修饰键：⌥D 触发时 ⌥ 还按着，这时发 ⌘C 会变成 ⌥⌘C。最多等 0.6 秒。
    static func waitForModifiersReleased() async {
        let mask: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
        for _ in 0..<60 {
            if CGEventSource.flagsState(.combinedSessionState).intersection(mask).isEmpty { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    static func press(_ keyCode: Int, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .privateState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: false)
        down?.flags = flags
        up?.flags = flags
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}

/// 读取前台 App 里选中的文字：先读辅助功能接口，读不到再模拟 ⌘C（读完把剪贴板恢复原样）。
enum SelectionReader {
    enum Result: Equatable {
        case text(String)
        case empty
        case needsPermission
    }

    static func read() async -> Result {
        guard AccessibilityPermission.isTrusted else {
            AccessibilityPermission.requestIfNeeded()
            return .needsPermission
        }
        if let text = accessibilitySelectedText(), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .text(text)
        }
        if let text = await copySelection(), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .text(text)
        }
        return .empty
    }

    /// 大多数原生 App 能直接读到；VS Code、终端、微信、Word 等读不到，走拷贝。
    static func accessibilitySelectedText() -> String? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.3)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID()
        else { return nil }
        let element = focused as! AXUIElement
        var selected: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &selected) == .success else { return nil }
        return selected as? String
    }

    /// 模拟 ⌘C：记下剪贴板的变化次数，按下后最多等 0.4 秒看有没有变，读完恢复原来的内容。
    static func copySelection(pasteboard: NSPasteboard = .general) async -> String? {
        await KeyPoster.waitForModifiersReleased()
        let snapshot = PasteboardSnapshot(pasteboard)
        let before = pasteboard.changeCount
        KeyPoster.press(kVK_ANSI_C, flags: .maskCommand)
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(10))
            if pasteboard.changeCount != before { break }
        }
        guard pasteboard.changeCount != before else { return nil }
        // 有的 App 先清空再写入：稍等一下再读。
        try? await Task.sleep(for: .milliseconds(30))
        let text = pasteboard.string(forType: .string)
        snapshot.restore(to: pasteboard)
        return text
    }
}

/// 把文字贴回原来的 App：放进剪贴板，切回那个 App，模拟 ⌘V（选中的原文会被替换）。
enum PasteBack {
    enum Result { case pasted, needsPermission }

    static func paste(_ text: String, into app: NSRunningApplication?) async -> Result {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        guard AccessibilityPermission.isTrusted else {
            AccessibilityPermission.requestIfNeeded()
            return .needsPermission
        }
        app?.activate()
        try? await Task.sleep(for: .milliseconds(180))
        await KeyPoster.waitForModifiersReleased()
        KeyPoster.press(kVK_ANSI_V, flags: .maskCommand)
        return .pasted
    }
}

/// 截图翻译：用系统的截图工具框选一块区域，再用 Vision 识别文字。
enum ScreenTextRecognizer {
    /// 框选截图的结果。截到图就马上返回，识别文字另外做（小窗先出来，见 `TranslatePanelController.showRecognizing`）。
    enum Capture {
        case image(CGImage)
        case cancelled
        case needsPermission
        case failed(String)
    }

    /// 调起系统的框选截图（和 ⇧⌘4 一样），等用户框选完。
    static func capture() async -> Capture {
        guard ScreenRecordingPermission.isGranted else {
            ScreenRecordingPermission.request()
            return .needsPermission
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sytools-ocr-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        // -i 框选（空格切换窗口），-x 不出声。用户按 Esc 时不生成文件。
        process.arguments = ["-i", "-x", url.path]
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                process.terminationHandler = { _ in continuation.resume() }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } catch {
            return .failed("打不开系统截图工具：\(error.localizedDescription)")
        }
        // 先把文件整个读进内存再解码：返回后临时文件就删了，不能留给之后按需读取。
        guard let data = try? Data(contentsOf: url),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return .cancelled }
        return .image(image)
    }

    /// 在后台识别文字（大选区、字密时要一两秒），不卡界面。
    static func recognizeInBackground(_ image: CGImage) async -> String? {
        // 识别时会干等系统，要用单独的线程，见 BlockingWork。
        try? await BlockingWork.run { _ in recognize(image) }
    }

    /// 缩小成小窗里显示的缩略图（长边不超过 maxPixels），原图可能是 5K 的。
    nonisolated static func thumbnail(of image: CGImage, maxPixels: Int = 840) -> CGImage {
        let longest = max(image.width, image.height)
        guard longest > maxPixels else { return image }
        let scale = Double(maxPixels) / Double(longest)
        let width = max(1, Int(Double(image.width) * scale)), height = max(1, Int(Double(image.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }

    nonisolated static func recognize(_ image: CGImage) -> String? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR"]
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        return joinLines(lines)
    }

    /// 识别结果按行返回：英文行之间用空格接上（一句话常被折成几行），中文直接接上；
    /// 行末是句号等结束符号时保留换行。
    nonisolated static func joinLines(_ lines: [String]) -> String {
        var result = ""
        for line in lines.map({ $0.trimmingCharacters(in: .whitespaces) }) where !line.isEmpty {
            guard let last = result.last else {
                result = line
                continue
            }
            if "。！？.!?:：;；".contains(last) {
                result += "\n" + line
            } else if FuzzyMatcher.containsCJK(String(last)) || FuzzyMatcher.containsCJK(String(line.prefix(1))) {
                result += line
            } else if last == "-" {
                result.removeLast()
                result += line
            } else {
                result += " " + line
            }
        }
        return result
    }
}
