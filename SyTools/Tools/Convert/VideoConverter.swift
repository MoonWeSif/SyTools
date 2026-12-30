import AVFoundation
import CoreMedia
import ImageIO
import UniformTypeIdentifiers

/// 视频：系统能读的用 AVFoundation 重新编码；WebM 和系统读不了的格式（MKV、AVI……）用 ffmpeg。
/// 选音频格式就是提取声音（交给 AudioConverter）。
nonisolated enum VideoConverter {
    static func convert(_ request: ConvertRequest, progress: @escaping ConvertProgress) async throws {
        if request.format.category == .audio {
            try await AudioConverter.convert(request, progress: progress)
            return
        }
        let readable = await systemCanRead(request.source)
        if request.format == .webm || !readable {
            guard request.tools.has(.ffmpeg) else {
                throw request.format == .webm ? ConvertError.needsTool(.ffmpeg) : ConvertError.unreadable("系统读不了这个视频；装了 ffmpeg 就能转（brew install ffmpeg）")
            }
            try await FFmpeg.convertVideo(request, progress: progress)
            return
        }
        if request.format == .animatedGIF {
            // ffmpeg 生成调色板的 GIF 明显更好看；没装就用系统的。
            if request.tools.has(.ffmpeg) {
                try await FFmpeg.convertVideo(request, progress: progress)
            } else {
                try await makeGIF(request, progress: progress)
            }
            return
        }
        try await transcode(request, progress: progress)
    }

    static func systemCanRead(_ url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        guard (try? await asset.load(.isReadable)) == true else { return false }
        return ((try? await asset.loadTracks(withMediaType: .video)) ?? []).isEmpty == false
    }

    // MARK: - 重新编码

    struct Plan {
        var codec: AVVideoCodecType
        var fileType: AVFileType
    }

    static func plan(for format: OutputFormat) throws -> Plan {
        switch format {
        case .mp4H264: Plan(codec: .h264, fileType: .mp4)
        case .mp4HEVC: Plan(codec: .hevc, fileType: .mp4)
        case .movH264: Plan(codec: .h264, fileType: .mov)
        case .movHEVC: Plan(codec: .hevc, fileType: .mov)
        case .movProRes: Plan(codec: .proRes422, fileType: .mov)
        default: throw ConvertError.unsupported("视频不能转成 \(format.title)")
        }
    }

    /// 编码尺寸：按显示方向的短边缩到目标分辨率，不放大，宽高取偶数。
    static func encodedSize(natural: CGSize, transform: CGAffineTransform, shortEdge: Int?) -> CGSize {
        let display = natural.applying(transform)
        let shortSide = min(abs(display.width), abs(display.height))
        var scale = 1.0
        if let shortEdge, shortSide > CGFloat(shortEdge) { scale = Double(shortEdge) / Double(shortSide) }
        func even(_ value: CGFloat) -> CGFloat { max(2, (value * scale / 2).rounded() * 2) }
        return CGSize(width: even(natural.width), height: even(natural.height))
    }

    /// 码率：像素数 × 帧率 × 每像素比特（HEVC 打 6 折），夹在 0.3–100 Mbps。
    static func bitrate(size: CGSize, fps: Double, compression: VideoCompression, codec: AVVideoCodecType) -> Int {
        let frameRate = fps > 1 ? min(fps, 120) : 30
        var value = Double(size.width * size.height) * frameRate * compression.bitsPerPixel
        if codec == .hevc { value *= 0.6 }
        return Int(max(300_000, min(value, 100_000_000)))
    }

    static func isHDR(_ descriptions: [CMFormatDescription]) -> Bool {
        descriptions.contains { description in
            guard let transfer = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String else { return false }
            return transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
                || transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
        }
    }

    static func transcode(_ request: ConvertRequest, progress: @escaping ConvertProgress) async throws {
        let options = request.options.video
        let plan = try plan(for: request.format)
        let asset = AVURLAsset(url: request.source)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else { throw ConvertError.unreadable("这个文件里没有画面") }
        let (natural, transform, fps, descriptions) = try await videoTrack.load(.naturalSize, .preferredTransform, .nominalFrameRate, .formatDescriptions)
        let duration = try await asset.load(.duration).seconds

        // HDR（iPhone 拍的 HLG / 杜比视界）：自己解码会丢掉 HDR、颜色发灰，交给系统的导出（会正确转换或保留 HDR）。
        if isHDR(descriptions) {
            try await exportWithPreset(asset: asset, request: request, plan: plan, duration: duration, progress: progress)
            return
        }

        let size = encodedSize(natural: natural, transform: transform, shortEdge: options.resolution.shortEdge)
        let reader = try AVAssetReader(asset: asset)
        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else { throw ConvertError.unreadable("读不了这个视频的画面") }
        reader.add(videoOutput)

        var videoSettings: [String: Any] = [
            AVVideoCodecKey: plan.codec,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoScalingModeKey: AVVideoScalingModeResize,
        ]
        if plan.codec != .proRes422 {
            var compression: [String: Any] = [
                AVVideoAverageBitRateKey: bitrate(size: size, fps: Double(fps), compression: options.compression, codec: plan.codec),
                AVVideoExpectedSourceFrameRateKey: fps > 1 ? Int(fps.rounded()) : 30,
                AVVideoMaxKeyFrameIntervalKey: max(1, Int((fps > 1 ? fps : 30) * 2)),
            ]
            if plan.codec == .h264 { compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
            videoSettings[AVVideoCompressionPropertiesKey] = compression
        }
        let writer = try AVAssetWriter(outputURL: request.output, fileType: plan.fileType)
        writer.shouldOptimizeForNetworkUse = plan.fileType == .mp4
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = transform
        guard writer.canAdd(videoInput) else { throw ConvertError.unsupported("系统写不了 \(request.format.title)") }
        writer.add(videoInput)
        var pairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = [(videoOutput, videoInput)]

        if !options.removeAudio, let audioTrack = try await asset.loadTracks(withMediaType: .audio).first {
            let audioOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
                AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVChannelLayoutKey: AudioConverter.channelLayout(2),
            ])
            let audioSettings: [String: Any] = plan.codec == .proRes422
                ? [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVChannelLayoutKey: AudioConverter.channelLayout(2),
                   AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
                : [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                   AVChannelLayoutKey: AudioConverter.channelLayout(2), AVEncoderBitRateKey: 160_000]
            let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            audioInput.expectsMediaDataInRealTime = false
            if reader.canAdd(audioOutput), writer.canAdd(audioInput) {
                reader.add(audioOutput)
                writer.add(audioInput)
                pairs.append((audioOutput, audioInput))
            }
        }
        writer.metadata = filteredMetadata((try? await asset.load(.metadata)) ?? [], removeLocation: options.removeLocation)
        try await MediaPump.run(reader: reader, writer: writer, pairs: pairs, duration: duration, progress: progress)
    }

    /// 去掉位置信息（QuickTime 的 location.ISO6709、©xyz）。
    static func filteredMetadata(_ items: [AVMetadataItem], removeLocation: Bool) -> [AVMetadataItem] {
        guard removeLocation else { return items }
        return items.filter { item in
            let identifier = item.identifier?.rawValue.lowercased() ?? ""
            return !identifier.contains("location") && !identifier.contains("xyz")
        }
    }

    /// 系统导出预设（HDR 视频用）：压缩程度只影响分辨率的选择。
    static func exportWithPreset(asset: AVURLAsset, request: ConvertRequest, plan: Plan, duration: Double, progress: @escaping ConvertProgress) async throws {
        let resolution = request.options.video.resolution
        let preset: String = switch (plan.codec, resolution) {
        case (.proRes422, _): AVAssetExportPresetAppleProRes422LPCM
        case (.hevc, .original): AVAssetExportPresetHEVCHighestQuality
        case (.hevc, .uhd): AVAssetExportPresetHEVC3840x2160
        case (.hevc, _): AVAssetExportPresetHEVC1920x1080
        case (_, .original): AVAssetExportPresetHighestQuality
        case (_, .uhd): AVAssetExportPreset3840x2160
        case (_, .fullHD): AVAssetExportPreset1920x1080
        case (_, .hd): AVAssetExportPreset1280x720
        case (_, .sd): AVAssetExportPreset640x480
        }
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { throw ConvertError.unsupported("系统没有合适的导出方式") }
        session.shouldOptimizeForNetworkUse = plan.fileType == .mp4
        session.metadata = filteredMetadata((try? await asset.load(.metadata)) ?? [], removeLocation: request.options.video.removeLocation)
        if request.options.video.removeAudio {
            let composition = AVMutableComposition()
            if let track = try await asset.loadTracks(withMediaType: .video).first,
               let compositionTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
                try compositionTrack.insertTimeRange(CMTimeRange(start: .zero, duration: try await asset.load(.duration)), of: track, at: .zero)
                compositionTrack.preferredTransform = try await track.load(.preferredTransform)
            }
            guard let trimmed = AVAssetExportSession(asset: composition, presetName: preset) else { throw ConvertError.unsupported("系统没有合适的导出方式") }
            try await export(trimmed, to: request.output, fileType: plan.fileType, progress: progress)
            return
        }
        try await export(session, to: request.output, fileType: plan.fileType, progress: progress)
    }

    private static func export(_ session: AVAssetExportSession, to url: URL, fileType: AVFileType, progress: @escaping ConvertProgress) async throws {
        let watcher = Task {
            for await state in session.states(updateInterval: 0.3) {
                if case let .exporting(exportProgress) = state { progress(min(0.99, exportProgress.fractionCompleted)) }
            }
        }
        defer { watcher.cancel() }
        do {
            try await session.export(to: url, as: fileType)
        } catch is CancellationError {
            throw ConvertError.cancelled
        } catch {
            throw ConvertError.failed("导出失败：\(error.localizedDescription)")
        }
        progress(1)
    }

    // MARK: - GIF（系统）

    static func makeGIF(_ request: ConvertRequest, progress: @escaping ConvertProgress) async throws {
        let options = request.options.video
        let asset = AVURLAsset(url: request.source)
        let duration = try await asset.load(.duration).seconds
        guard duration > 0, let track = try await asset.loadTracks(withMediaType: .video).first else { throw ConvertError.unreadable("这个文件里没有画面") }
        let (natural, transform) = try await track.load(.naturalSize, .preferredTransform)
        let display = natural.applying(transform)
        let aspect = abs(display.height) / max(1, abs(display.width))

        let fps = Double(max(1, min(options.gifFPS, 30)))
        let length = options.gifMaxSeconds > 0 ? min(duration, Double(options.gifMaxSeconds)) : duration
        let frameCount = max(1, Int((length * fps).rounded(.down)))
        let width = options.gifWidth > 0 ? min(Double(options.gifWidth), abs(display.width)) : abs(display.width)

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: width, height: (width * aspect).rounded())
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5 / fps, preferredTimescale: 600)

        guard let destination = CGImageDestinationCreateWithURL(request.output as CFURL, UTType.gif.identifier as CFString, frameCount, nil) else {
            throw ConvertError.failed("写入 GIF 失败")
        }
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let frameProperties = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1 / fps]] as CFDictionary
        let times = (0..<frameCount).map { CMTime(seconds: Double($0) / fps, preferredTimescale: 600) }
        // 帧数事先告诉了 ImageIO，个别帧取不出来时用上一帧补上，总数不能少。
        var written = 0
        var previous: CGImage?
        var missing = 0
        for await result in generator.images(for: times) {
            try Task.checkCancellation()
            if let image = try? result.image {
                for _ in 0..<missing { CGImageDestinationAddImage(destination, image, frameProperties) }
                written += missing
                missing = 0
                CGImageDestinationAddImage(destination, image, frameProperties)
                previous = image
                written += 1
            } else if let previous {
                CGImageDestinationAddImage(destination, previous, frameProperties)
                written += 1
            } else {
                missing += 1
            }
            progress(min(0.99, Double(written) / Double(frameCount)))
        }
        guard written == frameCount, CGImageDestinationFinalize(destination) else { throw ConvertError.failed("写入 GIF 失败") }
        progress(1)
    }
}
