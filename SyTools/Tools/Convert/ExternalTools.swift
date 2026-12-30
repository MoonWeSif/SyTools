import Foundation

/// 本机装的外部工具（ffmpeg、cwebp）。不打包进 SyTools：有就用，没有就只用系统能力。
nonisolated struct ToolAvailability: Sendable, Equatable {
    var paths: [ExternalTool: String] = [:]
    var versions: [ExternalTool: String] = [:]
    /// 内置的文档互转程序。测试里换成别的，模拟崩溃、卡死。
    var weavon = WeavonEngine.bundled

    func has(_ tool: ExternalTool) -> Bool { paths[tool] != nil }
    func path(_ tool: ExternalTool) -> String? { paths[tool] }

    func isAvailable(_ format: OutputFormat) -> Bool {
        format.requiredTool.map(has) ?? true
    }

    /// 图形界面启动的 App 拿不到终端里的 PATH，固定找这几个地方。
    static let searchDirectories = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin"]

    static func detect() -> ToolAvailability {
        var result = ToolAvailability()
        let environmentPath = ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":").map(String.init) ?? []
        for tool in ExternalTool.allCases {
            let candidates = (searchDirectories + environmentPath).map { "\($0)/\(tool.rawValue)" }
            guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { continue }
            result.paths[tool] = path
            result.versions[tool] = version(of: tool, at: path)
        }
        return result
    }

    private static func version(of tool: ExternalTool, at path: String) -> String? {
        let arguments: [String] = switch tool {
        case .ffmpeg: ["-hide_banner", "-version"]
        case .cwebp: ["-version"]
        }
        guard let output = try? ProcessRunner.runSync(path, arguments, timeout: 5) else { return nil }
        let line = output.split(separator: "\n").first.map(String.init) ?? ""
        switch tool {
        case .ffmpeg: return line.components(separatedBy: " ").dropFirst(2).first
        case .cwebp: return line.trimmingCharacters(in: .whitespaces)
        }
    }
}

/// 运行外部程序。任务被取消时结束子进程，不留下在后台跑的 ffmpeg。
nonisolated enum ProcessRunner {
    struct Failure: Error {
        let status: Int32
        let message: String
    }

    struct Output: Sendable {
        var text: String
        /// 标准错误（只留最后 16 KB）。
        var errors: String
    }

    /// 超过限定时间还没跑完，已经结束掉。
    struct TimedOut: Error {}

    /// 异步运行；每读到一行标准输出调用一次 onLine（ffmpeg 的 -progress 进度）。返回标准输出全文。
    static func run(_ executable: String, _ arguments: [String], currentDirectory: URL? = nil,
                    onLine: (@Sendable (String) -> Void)? = nil) async throws -> String {
        try await execute(executable, arguments, currentDirectory: currentDirectory, onLine: onLine).text
    }

    /// 同上，另外能指定环境变量和时限，并带回错误输出（警告）。
    static func execute(_ executable: String, _ arguments: [String], currentDirectory: URL? = nil, environment: [String: String]? = nil,
                        timeout: TimeInterval? = nil, onLine: (@Sendable (String) -> Void)? = nil) async throws -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }
        let stop = StopReason()
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice

        let collector = OutputCollector(onLine: onLine)
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { collector.appendOutput(data) }
        }
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { collector.appendError(data) }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Output, Error>) in
                process.terminationHandler = { process in
                    output.fileHandleForReading.readabilityHandler = nil
                    errors.fileHandleForReading.readabilityHandler = nil
                    collector.appendOutput(output.fileHandleForReading.readDataToEndOfFile())
                    collector.appendError(errors.fileHandleForReading.readDataToEndOfFile())
                    if stop.reason == .timeout {
                        continuation.resume(throwing: TimedOut())
                    } else if stop.reason == .cancelled {
                        continuation.resume(throwing: ConvertError.cancelled)
                    } else if process.terminationReason == .uncaughtSignal {
                        // 不是我们结束的：程序自己崩溃了。
                        continuation.resume(throwing: Failure(status: process.terminationStatus, message: "程序意外退出"))
                    } else if process.terminationStatus == 0 {
                        continuation.resume(returning: Output(text: collector.output, errors: collector.errors))
                    } else {
                        continuation.resume(throwing: Failure(status: process.terminationStatus, message: collector.lastErrorLines))
                    }
                }
                do {
                    try process.run()
                    if stop.reason == .cancelled { process.terminate() }
                    if let timeout {
                        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                            guard process.isRunning, stop.set(.timeout) else { return }
                            process.terminate()
                            // 不理会 SIGTERM 的，再等两秒强制结束。
                            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                            }
                        }
                    }
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: ConvertError.failed("打不开 \(URL(fileURLWithPath: executable).lastPathComponent)：\(error.localizedDescription)"))
                }
            }
        } onCancel: {
            _ = stop.set(.cancelled)
            if process.isRunning { process.terminate() }
        }
    }

    /// 同步运行（只用于读版本号这类很快的命令）。
    static func runSync(_ executable: String, _ arguments: [String], timeout: TimeInterval) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline { usleep(10_000) }
        if process.isRunning { process.terminate() }
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }
}

/// 子进程是被谁结束的：取消、超时，都不是就是它自己退出。先到的算数。
private nonisolated final class StopReason: @unchecked Sendable {
    enum Reason { case cancelled, timeout }
    private let lock = NSLock()
    private var value: Reason?

    var reason: Reason? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ reason: Reason) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard value == nil else { return false }
        value = reason
        return true
    }
}

/// 收集子进程输出（在读取线程上调用，加锁）。
private nonisolated final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var outputData = Data()
    private var errorData = Data()
    private var pendingLine = ""
    private let onLine: (@Sendable (String) -> Void)?

    init(onLine: (@Sendable (String) -> Void)?) {
        self.onLine = onLine
    }

    func appendOutput(_ data: Data) {
        guard !data.isEmpty else { return }
        var lines: [String] = []
        lock.lock()
        outputData.append(data)
        if onLine != nil {
            pendingLine += String(decoding: data, as: UTF8.self)
            while let newline = pendingLine.firstIndex(of: "\n") {
                lines.append(String(pendingLine[..<newline]))
                pendingLine = String(pendingLine[pendingLine.index(after: newline)...])
            }
        }
        lock.unlock()
        lines.forEach { onLine?($0) }
    }

    func appendError(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        errorData.append(data)
        // 只留最后 16 KB：ffmpeg 的日志可能很长。
        if errorData.count > 16_384 { errorData = errorData.suffix(16_384) }
        lock.unlock()
    }

    var output: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: outputData, as: UTF8.self)
    }

    var errors: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: errorData, as: UTF8.self)
    }

    /// 出错时给用户看的：错误输出的最后几行。
    var lastErrorLines: String {
        lock.lock()
        defer { lock.unlock() }
        let lines = String(decoding: errorData, as: UTF8.self).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return lines.suffix(3).joined(separator: "\n")
    }
}
