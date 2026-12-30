import AppKit

/// 访达右键 › 服务 / 快速操作里的 SyTools 项（Info.plist 的 NSServices 登记）。
final class FinderServiceProvider: NSObject {
    /// 「用 SyTools 查看照片信息」
    @objc func showPhotoInfo(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = Self.files(pasteboard)
        guard !urls.isEmpty else {
            error.pointee = "没有收到文件" as NSString
            return
        }
        AppServices.shared.exif.show(urls)
    }

    /// 「用 SyTools 转换格式」
    @objc func convertFiles(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = Self.files(pasteboard)
        guard !urls.isEmpty else {
            error.pointee = "没有收到文件" as NSString
            return
        }
        AppServices.shared.convert.show(urls)
    }

    private static func files(_ pasteboard: NSPasteboard) -> [URL] {
        (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
}
