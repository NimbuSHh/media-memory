@preconcurrency import AVFoundation
import Foundation

public enum AudioExtractionError: Error, LocalizedError, Sendable {
    case missingAudioTrack
    case cannotCreateReaderOutput
    case cannotStart(String)
    case appendFailed(String)
    case finishFailed(String)
    case emptyAudio(String)

    public var errorDescription: String? {
        switch self {
        case .missingAudioTrack:
            "视频没有音轨。"
        case .cannotCreateReaderOutput:
            "无法创建音频读取输出。"
        case let .cannotStart(message):
            "无法开始提取音频：\(message)"
        case let .appendFailed(message):
            "写入音频片段失败：\(message)"
        case let .finishFailed(message):
            "完成音频片段失败：\(message)"
        case let .emptyAudio(message):
            "该片段音轨没有可解码的音频数据（\(message)），无法做语音识别。"
        }
    }
}

/// 直接从源视频的指定时间范围解码出 16 kHz 单声道 16 位 PCM WAV。
/// 使用强制解码设置（非 passthrough），单次读取单次写出，不经过
/// 中间容器与 afconvert——任何解码失败都会带着明确原因抛出，
/// 不会静默产出无法解析的音频文件。
public enum AudioSegmentExtractor {
    static func pcmSettings() -> [String: Any] {[
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 16_000,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false
    ]}

    public static func extractWAV(
        assetURL: URL,
        startMS: Int64,
        endMS: Int64,
        destinationURL: URL
    ) async throws -> URL {
        try await extractWAV(input: MediaInput(url: assetURL), startMS: startMS,
                             endMS: endMS, destinationURL: destinationURL)
    }

    static func extractWAV(
        input: MediaInput, startMS: Int64, endMS: Int64, destinationURL: URL
    ) async throws -> URL {
        try await input.decode { source in
            try await extractWAV(asset: source.makeAsset(), startMS: startMS,
                                 endMS: endMS, destinationURL: destinationURL)
        }
    }

    private static func extractWAV(
        asset: AVURLAsset, startMS: Int64, endMS: Int64, destinationURL: URL
    ) async throws -> URL {
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else {
            throw AudioExtractionError.missingAudioTrack
        }

        let timeRange = CMTimeRange(
            start: CMTime(value: startMS, timescale: 1_000),
            duration: CMTime(value: endMS - startMS, timescale: 1_000)
        )
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = timeRange
        let readerOutput = AVAssetReaderTrackOutput(track: track, outputSettings: pcmSettings())
        readerOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(readerOutput) else {
            throw AudioExtractionError.cannotCreateReaderOutput
        }
        reader.add(readerOutput)

        let writer = try AVAssetWriter(outputURL: destinationURL, fileType: .wav)
        let writerInput = AVAssetWriterInput(mediaType: .audio, outputSettings: pcmSettings())
        writerInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(writerInput) else {
            throw AudioExtractionError.cannotStart("无法创建 WAV 写入输入")
        }
        writer.add(writerInput)
        let cancellationHandle = AudioExtractionCancellationHandle(reader: reader, writer: writer)

        return try await withTaskCancellationHandler {
            do {
                guard writer.startWriting(), reader.startReading() else {
                    throw AudioExtractionError.cannotStart(
                        writer.error?.localizedDescription
                            ?? reader.error?.localizedDescription
                            ?? "未知错误"
                    )
                }
                writer.startSession(atSourceTime: timeRange.start)

                var sampleCount = 0
                while reader.status == .reading {
                    try Task.checkCancellation()
                    if !writerInput.isReadyForMoreMediaData {
                        try await Task.sleep(for: .milliseconds(2))
                        continue
                    }
                    guard let sample = readerOutput.copyNextSampleBuffer() else {
                        break
                    }
                    guard writerInput.append(sample) else {
                        throw AudioExtractionError.appendFailed(
                            writer.error?.localizedDescription ?? "未知错误"
                        )
                    }
                    sampleCount += 1
                }
                try Task.checkCancellation()
                if reader.status == .failed {
                    throw AudioExtractionError.appendFailed(
                        reader.error?.localizedDescription ?? "未知错误"
                    )
                }
                guard sampleCount > 0 else {
                    throw AudioExtractionError.emptyAudio(asset.url.lastPathComponent)
                }
                writerInput.markAsFinished()
                await writer.finishWriting()
                try Task.checkCancellation()
                guard writer.status == .completed else {
                    throw AudioExtractionError.finishFailed(
                        writer.error?.localizedDescription ?? "未知错误"
                    )
                }
                return destinationURL
            } catch {
                reader.cancelReading()
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: destinationURL)
                throw error
            }
        } onCancel: {
            cancellationHandle.cancel()
        }
    }
}

/// AVAssetReader/Writer cancellation is documented as callable while work is in
/// progress, but the Objective-C classes are not annotated Sendable.
private final class AudioExtractionCancellationHandle: @unchecked Sendable {
    private let reader: AVAssetReader
    private let writer: AVAssetWriter

    init(reader: AVAssetReader, writer: AVAssetWriter) {
        self.reader = reader
        self.writer = writer
    }

    func cancel() {
        reader.cancelReading()
        writer.cancelWriting()
    }
}

/// 把静音检测读取的同一批 PCM 交给与独立提取相同的 WAV 编码器。
/// 只接收从零开始的连续 PCM。调用方必须使用独立提取的相同时段并确认已读至 EOF。
final class WholeClipAudioWriter {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let url: URL
    private let endSample: Int64
    private var sampleCount: Int64 = 0
    private var complete = false

    init(url: URL, durationMS: Int64) throws {
        self.url = url
        endSample = durationMS * 16
        writer = try AVAssetWriter(outputURL: url, fileType: .wav)
        input = AVAssetWriterInput(mediaType: .audio, outputSettings: AudioSegmentExtractor.pcmSettings())
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { throw AudioExtractionError.cannotCreateReaderOutput }
        writer.add(input)
        guard writer.startWriting() else { throw AudioExtractionError.cannotStart("短片音频") }
        writer.startSession(atSourceTime: .zero)
    }

    static func accepts(rate: Double, presentation: CMTime, start: Int64, count: Int,
                        previous: Int64, end: Int64) -> Bool {
        rate == 16_000 && start == previous && start >= 0 && start < end && count > 0 &&
            Int64(count) <= end - start && presentation.isNumeric &&
            CMTimeCompare(presentation, CMTime(value: start, timescale: 16_000)) == 0
    }

    func append(_ buffer: CMSampleBuffer, rate: Double, start: Int64, count: Int) -> Bool {
        guard Self.accepts(rate: rate, presentation: CMSampleBufferGetPresentationTimeStamp(buffer),
                           start: start, count: count, previous: sampleCount, end: endSample),
              input.isReadyForMoreMediaData, input.append(buffer) else { return false }
        sampleCount += Int64(count)
        return true
    }

    func finish(readerStatus: AVAssetReader.Status) async -> Bool {
        // AAC priming and resampling can leave fewer samples than duration ×
        // sample rate. Never pad, truncate or infer EOF from a tolerance.
        guard readerStatus == .completed, sampleCount > 0, !Task.isCancelled else { return false }
        input.markAsFinished()
        await writer.finishWriting()
        complete = writer.status == .completed && !Task.isCancelled
        return complete
    }

    deinit {
        if !complete {
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: url)
        }
    }
}
