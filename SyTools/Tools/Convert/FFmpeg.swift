import Foundation

/// 用本机装的 ffmpeg 转换：MP3、Opus、WebM，以及系统读不了的格式（MKV、WebM、AVI、OGG……）。
nonisolated enum FFmpeg {
    /// 媒体时长（秒），用 ffprobe；读不到返回 0（进度条就只转圈）。
    static func duration(of url: URL, tools: ToolAvailability) async -> Double {
        guard let ffmpeg = tools.path(.ffmpeg) else { return 0 }
        let ffprobe = (ffmpeg as NSString).deletingLastPathComponent + "/ffprobe"
        guard FileManager.default.isExecutableFile(atPath: ffprobe),
              let output = try? await ProcessRunner.run(ffprobe, ["-v", "error", "-show_entries", "format=duration", "-of", "default=nw=1:nk=1", url.path])
        else { return 0 }
        return Double(output.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    /// 视频的宽高（缩放时算目标尺寸用）。
    static func videoSize(of url: URL, tools: ToolAvailability) async -> (width: Int, height: Int)? {
        guard let ffmpeg = tools.path(.ffmpeg) else { return nil }
        let ffprobe = (ffmpeg as NSString).deletingLastPathComponent + "/ffprobe"
        guard let output = try? await ProcessRunner.run(ffprobe, ["-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height",
                                                                  "-of", "csv=p=0:s=x", url.path]) else { return nil }
        let parts = output.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "x").compactMap { Int($0) }
        return parts.count == 2 ? (parts[0], parts[1]) : nil
    }

    /// 跑 ffmpeg：-progress 输出解析成进度。出错时把 ffmpeg 最后几行错误信息给用户看。
    static func run(_ arguments: [String], input: URL, output: URL, tools: ToolAvailability, progress: @escaping ConvertProgress) async throws {
        guard let ffmpeg = tools.path(.ffmpeg) else { throw ConvertError.needsTool(.ffmpeg) }
        let total = await duration(of: input, tools: tools)
        let full = ["-nostdin", "-hide_banner", "-loglevel", "error", "-n", "-i", input.path] + arguments
            + ["-progress", "pipe:1", "-nostats", output.path]
        do {
            _ = try await ProcessRunner.run(ffmpeg, full, onLine: { line in
                guard total > 0, line.hasPrefix("out_time_us=") || line.hasPrefix("out_time_ms=") else { return }
                if let micro = Double(line.split(separator: "=").last ?? "") {
                    progress(min(0.99, max(0, micro / 1_000_000 / total)))
                }
            })
        } catch let failure as ProcessRunner.Failure {
            throw ConvertError.failed("ffmpeg 转换失败：\(failure.message.isEmpty ? "退出码 \(failure.status)" : failure.message)")
        }
        progress(1)
    }

    // MARK: - 音频

    static func convertAudio(_ request: ConvertRequest, progress: @escaping ConvertProgress) async throws {
        let options = request.options.audio
        var arguments = ["-vn", "-map", "0:a:0", "-map_metadata", "0"]
        if options.sampleRate > 0 { arguments += ["-ar", String(options.sampleRate)] }
        if options.mono { arguments += ["-ac", "1"] } else { arguments += ["-ac", "2"] }
        let bitrate = "\(max(32, min(options.bitrate, 320)))k"
        switch request.format {
        case .mp3: arguments += ["-c:a", "libmp3lame", "-b:a", bitrate, "-id3v2_version", "3"]
        case .opus: arguments += ["-c:a", "libopus", "-b:a", "\(max(32, min(options.bitrate, 256)))k"]
        case .m4aAAC: arguments += ["-c:a", "aac", "-b:a", bitrate]
        case .m4aALAC: arguments += ["-c:a", "alac"]
        case .wav: arguments += ["-c:a", "pcm_s16le"]
        case .aiff: arguments += ["-c:a", "pcm_s16be"]
        case .flac: arguments += ["-c:a", "flac"]
        default: throw ConvertError.unsupported("音频不能转成 \(request.format.title)")
        }
        try await run(arguments, input: request.source, output: request.output, tools: request.tools, progress: progress)
    }

    // MARK: - 视频

    /// 目标尺寸：按短边缩到指定分辨率，不放大，宽高取偶数。
    static func scaledSize(width: Int, height: Int, shortEdge: Int?) -> (Int, Int) {
        guard let shortEdge, min(width, height) > shortEdge else { return (width - width % 2, height - height % 2) }
        let scale = Double(shortEdge) / Double(min(width, height))
        func even(_ value: Double) -> Int { max(2, Int((value / 2).rounded()) * 2) }
        return (even(Double(width) * scale), even(Double(height) * scale))
    }

    static func convertVideo(_ request: ConvertRequest, progress: @escaping ConvertProgress) async throws {
        let options = request.options.video
        var arguments: [String] = ["-map_metadata", "0"]
        var filters: [String] = []
        if let size = await videoSize(of: request.source, tools: request.tools) {
            let (width, height) = scaledSize(width: size.width, height: size.height, shortEdge: options.resolution.shortEdge)
            if width != size.width || height != size.height { filters.append("scale=\(width):\(height)") }
        }
        let crf: (h264: Int, hevc: Int, vp9: Int) = switch options.compression {
        case .high: (19, 23, 28)
        case .balanced: (23, 27, 32)
        case .small: (28, 31, 37)
        }
        switch request.format {
        case .mp4H264, .movH264:
            arguments += ["-c:v", "libx264", "-preset", "medium", "-crf", String(crf.h264), "-pix_fmt", "yuv420p"]
        case .mp4HEVC, .movHEVC:
            arguments += ["-c:v", "libx265", "-preset", "medium", "-crf", String(crf.hevc), "-tag:v", "hvc1", "-pix_fmt", "yuv420p"]
        case .movProRes:
            arguments += ["-c:v", "prores_ks", "-profile:v", "2"]
        case .webm:
            arguments += ["-c:v", "libvpx-vp9", "-crf", String(crf.vp9), "-b:v", "0", "-row-mt", "1", "-deadline", "good", "-cpu-used", "2"]
        case .animatedGIF:
            // 先生成调色板再用它（比默认的 256 色好看得多）。
            var gifFilters = ["fps=\(options.gifFPS)"]
            if options.gifWidth > 0 { gifFilters.append("scale=\(options.gifWidth):-2:flags=lanczos") }
            let chain = gifFilters.joined(separator: ",")
            arguments = options.gifMaxSeconds > 0 ? ["-t", String(options.gifMaxSeconds)] : []
            arguments += ["-filter_complex", "[0:v]\(chain),split[a][b];[a]palettegen=stats_mode=diff[p];[b][p]paletteuse=dither=bayer:bayer_scale=5", "-loop", "0"]
            try await run(arguments, input: request.source, output: request.output, tools: request.tools, progress: progress)
            return
        default:
            throw ConvertError.unsupported("视频不能转成 \(request.format.title)")
        }
        if !filters.isEmpty { arguments += ["-vf", filters.joined(separator: ",")] }
        if options.removeAudio {
            arguments += ["-an"]
        } else if request.format == .webm {
            arguments += ["-c:a", "libopus", "-b:a", "128k"]
        } else if request.format == .movProRes {
            arguments += ["-c:a", "pcm_s16le"]
        } else {
            arguments += ["-c:a", "aac", "-b:a", "160k"]
        }
        if request.format.fileExtension == "mp4" { arguments += ["-movflags", "+faststart"] }
        if options.removeLocation { arguments += ["-metadata", "location=", "-metadata", "location-eng=", "-metadata", "com.apple.quicktime.location.ISO6709="] }
        try await run(arguments, input: request.source, output: request.output, tools: request.tools, progress: progress)
    }
}
