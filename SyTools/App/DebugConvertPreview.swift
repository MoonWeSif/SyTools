#if DEBUG
import AppKit
import Quartz

/// 格式转换预览栏的调试参数：--convert-side source|output 选预览哪一边；
/// --convert-quicklook-check 模拟按空格，检查快速查看面板由格式转换窗口接管、内容对不对，再关上。
enum DebugConvertPreview {
    static var side: ConvertPreviewSide = .output
    /// --convert-expand-options：各组的「更多选项」一开始就展开。
    static var expandOptions = false

    static func checkQuickLook(_ controller: ConvertWindowController) {
        guard let window = controller.windowIfLoaded,
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ",
                                           isARepeat: false, keyCode: 49)
        else {
            log("没有窗口")
            return
        }
        // 调试版不在前台：先让窗口成为本应用的主窗口（不会激活应用、不抢键盘），面板才会顺着它的响应链找内容。
        window.makeMain()
        window.makeKey()
        log("主窗口=\(window.isMainWindow) 键盘窗口=\(window.isKeyWindow)")
        var chain: [String] = []
        var responder: NSResponder? = window.firstResponder
        while let current = responder, chain.count < 40 {
            chain.append(String(describing: type(of: current)))
            responder = current.nextResponder
        }
        log("响应链里有快速查看=\(chain.contains("ConvertQuickLook"))（\(chain.suffix(3).joined(separator: " → "))）")
        window.sendEvent(event)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            let urls = controller.quickLook.urls
            let panel = QLPreviewPanel.sharedPreviewPanelExists() ? QLPreviewPanel.shared() : nil
            log("按空格后：面板内容来自格式转换=\((panel?.dataSource as AnyObject?) === controller.quickLook) 面板显示=\(panel?.isVisible ?? false) "
                + "项数=\(urls.count) 第一项=\(urls.first?.lastPathComponent ?? "-") 面板当前项=\((panel?.currentPreviewItem as? NSURL)?.lastPathComponent ?? "-")")
            controller.quickLook.toggle(urls)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                log("再切换一次后：还开着=\(controller.quickLook.isShowing)")
            }
        }
    }

    private static func log(_ message: String) {
        NSLog("SyTools quicklook-check: \(message)")
    }
}
#endif
