#if DEBUG
import AppKit

/// --screenshot-check <目录>：不打开系统截图工具，拿一张画好的图走「截完图之后」的流程，
/// 检查小窗马上出现（识别中）、识别完换成原文和译文、没识别到文字、识别中途关掉这几种情况，并截图。
@MainActor
enum DebugScreenshotCheck {
    private static var failures = 0

    static func run(_ services: AppServices, output: URL) async {
        let panel = services.translate.panel
        await pause(1.5)

        // 1. 识别要 2.4 秒：小窗马上出现，显示截图和「正在识别」（过 1 秒显示秒数）。
        let text = makeImage(lines: [
            "The quick fix didn't land because the CI pipeline",
            "timed out on the integration tests, so we rolled back",
            "and will try again after the dependency upgrade.",
        ])
        let started = Date()
        panel.showRecognizing(text, sourceApp: nil) { image in
            try? await Task.sleep(for: .seconds(2.4))
            return await ScreenTextRecognizer.recognizeInBackground(image)
        }
        check("1a 截完图小窗马上出现", panel.isVisible && panel.state.recognition != nil)
        await pause(1.6)
        snapshot(output, "1-recognizing")
        check("1b 识别中显示「正在识别」", panel.state.recognition != nil && panel.model.input.isEmpty)
        await pause(2.6)
        log("识别用时 \(String(format: "%.1f", Date().timeIntervalSince(started))) 秒，原文：\(panel.model.input.replacingOccurrences(of: "\n", with: " ⏎ "))")
        check("1c 识别完换成原文", panel.state.recognition == nil && panel.model.input.contains("pipeline"))
        await pause(1.5)
        check("1d 接着翻译", panel.model.isComplete && panel.model.bestResult != nil)
        snapshot(output, "2-done")

        // 2. 空白图：同一个小窗里提示没识别到文字。
        panel.showRecognizing(makeImage(lines: []), sourceApp: nil)
        await pause(1.5)
        check("2 没识别到文字 → 同一个小窗里提示", panel.isVisible && panel.state.notice == .nothingRecognized && panel.state.recognition == nil)
        snapshot(output, "3-nothing")

        // 3. 识别中途关掉：结果不再弹出来。
        panel.showRecognizing(text, sourceApp: nil) { image in
            try? await Task.sleep(for: .seconds(1.2))
            return await ScreenTextRecognizer.recognizeInBackground(image)
        }
        await pause(0.4)
        panel.close()
        await pause(2.0)
        check("3 识别中关掉 → 结果不弹出", !panel.isVisible && panel.state.recognition == nil && panel.model.input.isEmpty)

        log("结束：\(failures == 0 ? "全部通过" : "\(failures) 项没通过")")
    }

    /// 白底黑字的「截图」（2 倍像素，像 Retina 屏上截的）。
    private static func makeImage(lines: [String]) -> CGImage {
        let width = 1400, height = 360
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        for (index, line) in lines.enumerated() {
            NSAttributedString(string: line, attributes: [.font: NSFont.systemFont(ofSize: 40), .foregroundColor: NSColor.black])
                .draw(at: NSPoint(x: 48, y: height - 90 - index * 80))
        }
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()!
    }

    private static func snapshot(_ output: URL, _ name: String) {
        AppDelegate.snapshotWindows(to: output.appendingPathComponent(name, isDirectory: true))
    }

    private static func check(_ name: String, _ passed: Bool) {
        if !passed { failures += 1 }
        log("\(passed ? "PASS" : "FAIL") \(name)")
    }

    private static func log(_ message: String) {
        NSLog("SyTools screenshot-check: \(message)")
    }

    private static func pause(_ seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }
}
#endif
