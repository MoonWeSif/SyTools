import Foundation

/// 内置的文档互转程序 Weavon（docs/converter-design.md 17）：放在 App 的 Contents/Helpers 里，当子进程运行。
/// 它崩溃、卡死、占太多内存，都只影响正在转的这一份。
nonisolated struct WeavonEngine: Sendable, Equatable {
    /// 和 Vendor/Weavon/README.md 里写的一致。
    static let version = "0.3.3"
    static let bundled = WeavonEngine(executable: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/weavon"))

    var executable: URL
    /// 超过这么久没转完就停掉。
    var timeout: TimeInterval = 30

    /// 交给它的一份文件。
    struct Input: Sendable {
        var file: URL
        /// 按什么格式读（Weavon 的格式名）。
        var reader: String
        /// 相对路径的图片从这个文件夹找。
        var resources: URL?
    }

    /// 转换时要告诉用户的情况。
    struct Report: Sendable, Equatable {
        /// 没能带上的图片（找不到，或者在网上）。
        var missingImages = 0
    }

    /// 转一份。相对路径（附带图片的文件夹）按 currentDirectory 算，默认是输出文件所在的文件夹。
    @discardableResult
    func run(_ input: Input, to writer: String, output: URL, arguments: [String] = [], currentDirectory: URL? = nil) async throws -> Report {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw ConvertError.failed("App 里缺少文档转换程序，请重新安装 SyTools")
        }
        var options = [
            // 不读文件旁边的 weavon.yaml，也不读用户自己的 pandoc 模板：同一份文件在哪转结果都一样。
            "--no-config", "--data-dir", "/var/empty",
            // 不联网。本机的图片照样能读（--sandbox 会连文档旁边的图片也不让读）。
            "--offline",
            "--max-memory=2048",
            "--lua-filter", try MarkdownRenderer.resource("weavon-filter", "lua").path,
            "-f", input.reader, "-t", writer, "-o", output.path,
        ]
        if let resources = input.resources { options += ["--resource-path", resources.path] }
        options += arguments
        options.append(input.file.path)
        do {
            let result = try await ProcessRunner.execute(executable.path, options, currentDirectory: currentDirectory ?? output.deletingLastPathComponent(),
                                                         environment: Self.environment, timeout: timeout)
            return Self.report(result.errors)
        } catch let failure as ProcessRunner.Failure {
            throw ConvertError.failed(Self.explain(failure))
        } catch is ProcessRunner.TimedOut {
            throw ConvertError.failed("超过 \(Int(timeout)) 秒还没转完，已经停下")
        }
    }

    /// 只给最少的环境变量：结果不受用户终端配置影响。
    private static var environment: [String: String] {
        ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory(), "LANG": "en_US.UTF-8"]
    }

    static func report(_ errors: String) -> Report {
        Report(missingImages: errors.split(separator: "\n").filter { $0.contains("replacing image with description") }.count)
    }

    /// 把英文报错换成看得懂的话。
    static func explain(_ failure: ProcessRunner.Failure) -> String {
        let message = failure.message
        func mentions(_ words: String...) -> Bool { words.contains { message.localizedCaseInsensitiveContains($0) } }
        if failure.status == 251 { return "文档太大，超过了内存上限" }
        if mentions("cut off", "central directory", "not enough bytes", "couldn't unpack") { return "文件不完整或已经损坏" }
        if mentions("external entity", "compression ratio", "exceed") { return "文件内容不正常，为了安全没有转换" }
        return "转换失败：\(message.split(separator: "\n").last.map(String.init) ?? "没有说明原因")"
    }
}
