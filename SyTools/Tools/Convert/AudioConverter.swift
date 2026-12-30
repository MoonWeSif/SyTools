import AVFoundation
import CoreMedia
import Foundation

/// 音频（以及视频里的声音）：系统能读的用 AVFoundation；MP3、Opus 和系统读不了的格式用 ffmpeg。
nonisolated enum AudioConverter {
    static func convert(_ request: ConvertRequest, progress: @escaping ConvertProgress) async throws {
        let format = request.format
        let needsFFmpeg = format == .mp3 || format == .opus
        let readable = await systemCanRead(request.source)
        if needsFFmpeg || !readable {
            guard request.tools.has(.ffmpeg) else {
                throw needsFFmpeg ? ConvertError.needsTool(.ffmpeg) : ConvertError.unreadable("系统读不了这个文件；装了 ffmpeg 就能转（brew install ffmpeg）")
            }
            try await FFmpeg.convertAudio(request, progress: progress)
            return
        }
        if format == .flac {
            try await writeFLAC(request, progress: progress)
        } else {
            try await writeWithAssetWriter(request, progress: progress)
        }
    }

    /// 系统能不能读出这个文件里的声音。
    static func systemCanRead(_ url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        guard (try? await asset.load(.isReadable)) == true else { return false }
        return ((try? await asset.loadTracks(withMediaType: .audio)) ?? []).isEmpty == false
    }

    // MARK: - AVAssetReader → AVAssetWriter（AAC、ALAC、WAV、AIFF）

    struct SourceAudio {
        let asset: AVURLAsset
        let track: AVAssetTrack
        let duration: Double
        let sampleRate: Double
        let channels: Int
        let bitsPerChannel: Int
    }

    static func loadSource(_ url: URL) async throws -> SourceAudio {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw ConvertError.unreadable("这个文件里没有声音") }
        let duration = try await asset.load(.duration).seconds
        let description = try await track.load(.formatDescriptions).first
        let basic = description.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
        return SourceAudio(
            asset: asset, track: track, duration: duration.isFinite ? duration : 0,
            sampleRate: basic.map { $0.mSampleRate } ?? 44_100,
            channels: Int(basic?.mChannelsPerFrame ?? 2),
            bitsPerChannel: Int(basic?.mBitsPerChannel ?? 16)
        )
    }

    /// 目标采样率、声道（AAC 最高 48 kHz；多声道一律混成立体声）。
    static func targetLayout(_ source: SourceAudio, options: AudioOptions, format: OutputFormat) -> (rate: Double, channels: Int) {
        var rate = options.sampleRate > 0 ? Double(options.sampleRate) : source.sampleRate
        if format == .m4aAAC { rate = min(rate, 48_000) }
        if rate <= 0 { rate = 44_100 }
        let channels = options.mono ? 1 : max(1, min(source.channels, 2))
        return (rate, channels)
    }

    static func channelLayout(_ channels: Int) -> Data {
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo
        return Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
    }

    static func writeWithAssetWriter(_ request: ConvertRequest, progress: @escaping ConvertProgress) async throws {
        let source = try await loadSource(request.source)
        let (rate, channels) = targetLayout(source, options: request.options.audio, format: request.format)
        let bitDepth = source.bitsPerChannel > 16 ? 24 : 16

        let reader = try AVAssetReader(asset: source.asset)
        let output = AVAssetReaderTrackOutput(track: source.track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: channels,
            AVChannelLayoutKey: channelLayout(channels),
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw ConvertError.unreadable("读不了这个文件里的声音") }
        reader.add(output)

        let (fileType, settings) = writerSettings(request.format, rate: rate, channels: channels, bitDepth: bitDepth, bitrate: request.options.audio.bitrate)
        let writer = try AVAssetWriter(outputURL: request.output, fileType: fileType)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { throw ConvertError.unsupported("系统写不了 \(request.format.title)") }
        writer.add(input)
        if fileType == .m4a {
            // 歌曲信息（标题、歌手、专辑、封面）带过去。
            writer.metadata = (try? await source.asset.load(.metadata)) ?? []
        }
        try await MediaPump.run(reader: reader, writer: writer, pairs: [(output, input)], duration: source.duration, progress: progress)
    }

    static func writerSettings(_ format: OutputFormat, rate: Double, channels: Int, bitDepth: Int, bitrate: Int) -> (AVFileType, [String: Any]) {
        let common: [String: Any] = [AVSampleRateKey: rate, AVNumberOfChannelsKey: channels, AVChannelLayoutKey: channelLayout(channels)]
        switch format {
        case .m4aALAC:
            return (.m4a, common.merging([AVFormatIDKey: kAudioFormatAppleLossless, AVEncoderBitDepthHintKey: bitDepth]) { $1 })
        case .wav, .aiff:
            return (format == .wav ? .wav : .aiff, common.merging([
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: bitDepth, AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: format == .aiff, AVLinearPCMIsNonInterleaved: false,
            ]) { $1 })
        default:
            // AAC：码率按声道折算（单声道减半），落在编码器能接受的范围里。
            let perChannel = channels == 1 ? bitrate / 2 : bitrate
            return (.m4a, common.merging([AVFormatIDKey: kAudioFormatMPEG4AAC, AVEncoderBitRateKey: max(32, min(perChannel, 320)) * 1000]) { $1 })
        }
    }

    // MARK: - FLAC（AVAudioFile）

    static func writeFLAC(_ request: ConvertRequest, progress: @escaping ConvertProgress) async throws {
        let source = try await loadSource(request.source)
        let (rate, channels) = targetLayout(source, options: request.options.audio, format: request.format)
        let reader = try AVAssetReader(asset: source.asset)
        // 只有下面那条单独的线程会用它。
        nonisolated(unsafe) let output = AVAssetReaderTrackOutput(track: source.track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: channels,
            AVChannelLayoutKey: channelLayout(channels),
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: true,
        ])
        guard reader.canAdd(output) else { throw ConvertError.unreadable("读不了这个文件里的声音") }
        reader.add(output)
        guard let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: AVAudioChannelCount(channels), interleaved: false) else {
            throw ConvertError.failed("准备 FLAC 失败")
        }
        let file = try AVAudioFile(forWriting: request.output, settings: [
            AVFormatIDKey: kAudioFormatFLAC,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: channels,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        guard reader.startReading() else { throw ConvertError.unreadable(reader.error?.localizedDescription ?? "读不了这个文件") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        let duration = source.duration
        try await BlockingWork.run { cancelled in
            while let sample = output.copyNextSampleBuffer() {
                if cancelled.isSet { throw CancellationError() }
                let frames = CMSampleBufferGetNumSamples(sample)
                guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(frames)) else { continue }
                buffer.frameLength = AVAudioFrameCount(frames)
                let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList)
                guard status == noErr else { throw ConvertError.failed("读取声音数据失败（\(status)）") }
                try file.write(from: buffer)
                if duration > 0 {
                    progress(min(1, CMSampleBufferGetPresentationTimeStamp(sample).seconds / duration))
                }
            }
        }
        if reader.status == .failed { throw ConvertError.failed(reader.error?.localizedDescription ?? "读取失败") }
        progress(1)
    }
}

/// 把读出来的样本一路喂给写入端（音频、视频共用）。支持取消，报进度。
///
/// 用一个循环轮流照看每条轨道，不用 requestMediaDataWhenReady：写入端出错时系统可能不再回调，
/// 另一条轨道就会一直等下去。这里每一轮都检查出错和取消，保证一定会结束。
nonisolated enum MediaPump {
    static func run(reader: AVAssetReader, writer: AVAssetWriter, pairs: [(AVAssetReaderOutput, AVAssetWriterInput)],
                    duration: Double, progress: @escaping ConvertProgress) async throws {
        guard reader.startReading() else { throw ConvertError.unreadable(reader.error?.localizedDescription ?? "读不了这个文件") }
        guard writer.startWriting() else { throw ConvertError.failed(writer.error?.localizedDescription ?? "写不了输出文件") }
        writer.startSession(atSourceTime: .zero)

        let box = PumpBox(writer: writer, pairs: pairs)
        try await BlockingWork.run { cancelled in
            box.loop(cancelled: cancelled, duration: duration, progress: progress)
        }
        if Task.isCancelled {
            reader.cancelReading()
            writer.cancelWriting()
            throw ConvertError.cancelled
        }
        if reader.status == .failed {
            writer.cancelWriting()
            throw ConvertError.failed(reader.error?.localizedDescription ?? "读取失败")
        }
        if writer.status == .failed {
            reader.cancelReading()
            throw ConvertError.failed(writer.error?.localizedDescription ?? "写入失败")
        }
        await writer.finishWriting()
        if writer.status != .completed {
            throw ConvertError.failed(writer.error?.localizedDescription ?? "写入失败")
        }
        progress(1)
    }
}

/// 要干等系统的活（读写音视频）放到单独的线程上做。
///
/// Swift 并发的线程数和核数一样多，不能拿来干等：几个转换一起占满后，别的任务都动不了，点「取消」也没有反应。
nonisolated enum BlockingWork {
    static func run<T: Sendable>(_ body: @escaping @Sendable (CancelFlag) throws -> T) async throws -> T {
        let cancelled = CancelFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue(label: "com.syferie.SyTools.media", qos: .userInitiated, autoreleaseFrequency: .workItem).async {
                    continuation.resume(with: Result { try body(cancelled) })
                }
            }
        } onCancel: {
            cancelled.set()
        }
    }
}

/// 轮询循环（在单独的线程上跑，见 BlockingWork）。
private nonisolated final class PumpBox: @unchecked Sendable {
    let writer: AVAssetWriter
    let pairs: [(AVAssetReaderOutput, AVAssetWriterInput)]

    init(writer: AVAssetWriter, pairs: [(AVAssetReaderOutput, AVAssetWriterInput)]) {
        self.writer = writer
        self.pairs = pairs
    }

    func loop(cancelled: CancelFlag, duration: Double, progress: ConvertProgress) {
        var finished = Array(repeating: false, count: pairs.count)
        var lastReported = -1.0
        while finished.contains(false) {
            if cancelled.isSet || writer.status == .failed { return }
            var didWork = false
            for index in pairs.indices where !finished[index] {
                let (output, input) = pairs[index]
                while input.isReadyForMoreMediaData {
                    if cancelled.isSet { return }
                    guard let sample = output.copyNextSampleBuffer() else {
                        input.markAsFinished()
                        finished[index] = true
                        break
                    }
                    guard input.append(sample) else { return }
                    didWork = true
                    // 第一条轨道（视频优先）报进度，变化超过 1% 才报。
                    if index == 0, duration > 0 {
                        let value = min(0.99, CMSampleBufferGetPresentationTimeStamp(sample).seconds / duration)
                        if value - lastReported >= 0.01 {
                            lastReported = value
                            progress(value)
                        }
                    }
                }
            }
            if !didWork { usleep(2_000) }
        }
    }
}

/// 线程安全的一次性标记。
nonisolated final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    /// 第一次调用返回 true。
    func setIfNotSet() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if value { return false }
        value = true
        return true
    }
}
