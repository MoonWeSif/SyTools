import AppKit
import Combine
import SwiftUI

extension Notification.Name {
    /// object 为发生变化的域名；为 nil 表示全部失效。
    static let faviconDidChange = Notification.Name("SyTools.faviconDidChange")
}

/// 一个网站图标，以及它能不能铺满整个图标块（足够大且四角不透明，例如 apple-touch-icon）。
struct Favicon {
    let image: NSImage
    let fillsTile: Bool
    let pixelWidth: Int

    init?(data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        pixelWidth = cgImage.width
        fillsTile = cgImage.width >= 64 && cgImage.height >= 64 && Self.cornersAreOpaque(cgImage)
    }

    /// 只看四个角附近的像素：透明背景的图标角上是透明的。
    private static func cornersAreOpaque(_ image: CGImage) -> Bool {
        let width = image.width
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return false }
        let inset = max(1, width / 32)
        let points = [(inset, inset), (width - 1 - inset, inset), (inset, height - 1 - inset), (width - 1 - inset, height - 1 - inset)]
        return points.allSatisfy { x, y in pixels[(y * width + x) * 4 + 3] >= 242 }
    }
}

/// 网站图标缓存：内存 + 磁盘（~/Library/Caches）。获取失败的域名 3 天内不再重试。
final class FaviconService {
    static let shared = FaviconService()

    private var memory: [String: Favicon] = [:]
    private var inflight: [String: Task<Data?, Never>] = [:]
    private var misses: [String: Date]
    /// 以前缓存的小图标已经尝试过换成高清图标的域名（只试一次）。
    private var upgraded: Set<String>
    private let directory = AppPaths.faviconDirectory
    private var missesURL: URL { directory.appendingPathComponent("misses.json") }
    private var upgradedURL: URL { directory.appendingPathComponent("upgraded.json") }

    private init() {
        let directory = AppPaths.faviconDirectory
        if let data = try? Data(contentsOf: directory.appendingPathComponent("misses.json")),
           let stored = try? JSONDecoder().decode([String: Date].self, from: data) {
            misses = stored
        } else {
            misses = [:]
        }
        if let data = try? Data(contentsOf: directory.appendingPathComponent("upgraded.json")),
           let stored = try? JSONDecoder().decode([String].self, from: data) {
            upgraded = Set(stored)
        } else {
            upgraded = []
        }
    }

    var isEnabled: Bool {
        UserDefaults.standard.object(forKey: SettingsKey.fetchFavicons) as? Bool ?? true
    }

    func cachedFavicon(host: String) -> Favicon? {
        guard !host.isEmpty else { return nil }
        if let favicon = memory[host] { return favicon }
        guard let data = try? Data(contentsOf: fileURL(for: host)), let favicon = Favicon(data: data) else { return nil }
        memory[host] = favicon
        return favicon
    }

    func favicon(host: String, scheme: String) async -> Favicon? {
        if let cached = cachedFavicon(host: host) {
            upgradeIfSmall(cached, host: host, scheme: scheme)
            return cached
        }
        guard isEnabled, !host.isEmpty else { return nil }
        if let missed = misses[host], Date().timeIntervalSince(missed) < 3 * 86_400 { return nil }

        let data = await download(host: host, scheme: scheme)
        if let favicon = memory[host] { return favicon }
        guard let data, let favicon = Favicon(data: data) else {
            misses[host] = Date()
            saveMisses()
            return nil
        }
        store(data, favicon, host: host)
        return favicon
    }

    /// 以前的版本只取到了小图标（例如 16 px 的 favicon.ico）：后台再试一次高清图标，取到更大的就替换。
    private func upgradeIfSmall(_ cached: Favicon, host: String, scheme: String) {
        guard isEnabled, cached.pixelWidth < 64, !upgraded.contains(host), inflight[host] == nil else { return }
        upgraded.insert(host)
        saveUpgraded()
        Task {
            guard let data = await download(host: host, scheme: scheme),
                  let favicon = Favicon(data: data),
                  favicon.pixelWidth > cached.pixelWidth
            else { return }
            store(data, favicon, host: host)
            NotificationCenter.default.post(name: .faviconDidChange, object: host)
        }
    }

    private func download(host: String, scheme: String) async -> Data? {
        let task: Task<Data?, Never>
        if let existing = inflight[host] {
            task = existing
        } else {
            task = Task.detached(priority: .utility) {
                await FaviconFetcher.fetch(host: host, scheme: scheme)
            }
            inflight[host] = task
        }
        let data = await task.value
        inflight[host] = nil
        return data
    }

    private func store(_ data: Data, _ favicon: Favicon, host: String) {
        try? data.write(to: fileURL(for: host), options: .atomic)
        memory[host] = favicon
    }

    func refresh(hosts: [String]) {
        for host in Set(hosts) where !host.isEmpty {
            memory[host] = nil
            misses[host] = nil
            try? FileManager.default.removeItem(at: fileURL(for: host))
            NotificationCenter.default.post(name: .faviconDidChange, object: host)
        }
        saveMisses()
    }

    func clearCache() {
        memory.removeAll()
        misses.removeAll()
        upgraded.removeAll()
        if let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for file in files { try? FileManager.default.removeItem(at: file) }
        }
        NotificationCenter.default.post(name: .faviconDidChange, object: nil)
    }

    private func fileURL(for host: String) -> URL {
        let safe = host.replacingOccurrences(of: "/", with: "_")
        return directory.appendingPathComponent("\(safe).png")
    }

    private func saveMisses() {
        if let data = try? JSONEncoder().encode(misses) {
            try? data.write(to: missesURL, options: .atomic)
        }
    }

    private func saveUpgraded() {
        if let data = try? JSONEncoder().encode(upgraded.sorted()) {
            try? data.write(to: upgradedURL, options: .atomic)
        }
    }
}
