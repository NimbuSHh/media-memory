@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct FrameSample: Equatable, Sendable {
    public let timeMS: Int64
    public let imageURL: URL
    public let perceptualHash: UInt64
    // 请求时刻、实际呈现时刻、持久化时刻三者一致才允许向描述车道交接。
    let matchesRequest: Bool

    init(timeMS: Int64, imageURL: URL, perceptualHash: UInt64, matchesRequest: Bool = true) {
        self.timeMS = timeMS
        self.imageURL = imageURL
        self.perceptualHash = perceptualHash
        self.matchesRequest = matchesRequest
    }
}

public enum FrameExtractionError: Error, LocalizedError, Sendable {
    case cannotWriteImage(String)
    case cannotReadImage(String)
    case cannotMeetThumbnailBudget(String)

    public var errorDescription: String? {
        switch self {
        case let .cannotWriteImage(path):
            "无法写入抽样帧：\(path)"
        case let .cannotReadImage(path):
            "无法读取抽样帧：\(path)"
        case let .cannotMeetThumbnailBudget(path):
            "无法在缩略图大小限制内保存画面：\(path)"
        }
    }
}

public enum FrameExtractor {
    public static let persistentThumbnailMaximumBytes = 4 * 1_024

    /// 图片资产与视频抽样帧共用同一表示：解码降采样到模型输入上限，产出
    /// 单个名义时刻（timeMS 0）的样本。下游 OCR、向量与持久化完全复用。
    public static func extractImageAsset(
        assetURL: URL,
        destinationDirectory: URL,
        maximumPixelSize: CGFloat = 1_280
    ) async throws -> FrameSample {
        try FileManager.default.createDirectory(
            at: destinationDirectory,
            withIntermediateDirectories: true
        )
        // 解码在非结构化后台任务里执行，调用方（处理车道）的取消默认
        // 传不进去；用显式标志把取消带进检查点，暂停后不再白写产物。
        let cancellation = CallerCancellationFlag()
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .utility) {
                guard let source = CGImageSourceCreateWithURL(assetURL as CFURL, nil) else {
                    throw FrameExtractionError.cannotReadImage(assetURL.path)
                }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize
                ]
                guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                    throw FrameExtractionError.cannotReadImage(assetURL.path)
                }
                try cancellation.checkCancelled()
                let hash = perceptualHash(image)
                let imageURL = destinationDirectory.appending(path: "image-000000000000.jpg")
                try writeJPEG(image, to: imageURL)
                return FrameSample(timeMS: 0, imageURL: imageURL, perceptualHash: hash)
            }.value
        } onCancel: {
            cancellation.cancel()
        }
    }

    public static func extract(
        assetURL: URL,
        startMS: Int64,
        endMS: Int64,
        destinationDirectory: URL
    ) async throws -> [FrameSample] {
        try await extract(input: MediaInput(url: assetURL), startMS: startMS,
                          endMS: endMS, destinationDirectory: destinationDirectory)
    }

    static func extract(
        input: MediaInput, startMS: Int64, endMS: Int64, destinationDirectory: URL
    ) async throws -> [FrameSample] {
        try await input.decode { source in
            try await extract(asset: source.makeAsset(), startMS: startMS,
                              endMS: endMS, destinationDirectory: destinationDirectory)
        }
    }

    private static func extract(
        asset: AVURLAsset, startMS: Int64, endMS: Int64, destinationDirectory: URL
    ) async throws -> [FrameSample] {
        try FileManager.default.createDirectory(
            at: destinationDirectory,
            withIntermediateDirectories: true
        )
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1_280, height: 1_280)
        generator.requestedTimeToleranceBefore = CMTime(value: 100, timescale: 1_000)
        generator.requestedTimeToleranceAfter = CMTime(value: 100, timescale: 1_000)

        var requestedTimes: [Int64] = []
        var time = startMS + min(500, max(0, (endMS - startMS) / 2))
        while time < endMS {
            requestedTimes.append(time)
            time += 1_000
        }
        if requestedTimes.isEmpty {
            requestedTimes = [(startMS + endMS) / 2]
        }

        return try await withTaskCancellationHandler {
            var frames: [FrameSample] = []
            var lastHash: UInt64?
            for requestedMS in requestedTimes {
                try Task.checkCancellation()
                let requested = CMTime(value: requestedMS, timescale: 1_000)
                let (image, actualTime) = try await generator.image(at: requested)
                try Task.checkCancellation()
                let actualMS = max(startMS, min(endMS - 1, milliseconds(actualTime)))
                let hash = perceptualHash(image)
                if let lastHash, (lastHash ^ hash).nonzeroBitCount <= 4 {
                    continue
                }
                let filename = String(format: "%012lld.jpg", actualMS)
                let imageURL = destinationDirectory.appending(path: filename)
                try writeJPEG(image, to: imageURL)
                frames.append(FrameSample(timeMS: actualMS, imageURL: imageURL, perceptualHash: hash,
                                          matchesRequest: actualMS == requestedMS && milliseconds(actualTime) == requestedMS))
                lastHash = hash
            }
            return frames
        } onCancel: {
            generator.cancelAllCGImageGeneration()
        }
    }

    /// Extracts model-quality frames at durable representative timestamps.
    /// These files are scratch inputs and must be removed by the caller.
    public static func extractAtTimes(
        assetURL: URL,
        timesMS: [Int64],
        destinationDirectory: URL
    ) async throws -> [FrameSample] {
        try await extractAtTimes(asset: AVURLAsset(url: assetURL), timesMS: timesMS, destinationDirectory: destinationDirectory) {
            FrameSample(timeMS: $0, imageURL: $1, perceptualHash: perceptualHash($2))
        }
    }

    // Description frames already have a durable selection. They need a time
    // and a JPEG, never a second perceptual comparison.
    static func descriptionImages(
        assetURL: URL, timesMS: [Int64], destinationDirectory: URL
    ) async throws -> [TimedImageInput] {
        try await descriptionImages(input: MediaInput(url: assetURL), timesMS: timesMS, destinationDirectory: destinationDirectory)
    }

    static func descriptionImages(
        input: MediaInput, timesMS: [Int64], destinationDirectory: URL
    ) async throws -> [TimedImageInput] {
        try await input.decode { source in
            try await extractAtTimes(asset: source.makeAsset(), timesMS: timesMS, destinationDirectory: destinationDirectory) {
                time, url, _ in TimedImageInput(timeMS: time, url: url)
            }
        }
    }

    private static func extractAtTimes<Result: Sendable>(
        asset: AVURLAsset, timesMS: [Int64], destinationDirectory: URL,
        makeResult: @Sendable (Int64, URL, CGImage) -> Result
    ) async throws -> [Result] {
        try FileManager.default.createDirectory(
            at: destinationDirectory,
            withIntermediateDirectories: true
        )
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1_280, height: 1_280)
        generator.requestedTimeToleranceBefore = CMTime(value: 100, timescale: 1_000)
        generator.requestedTimeToleranceAfter = CMTime(value: 100, timescale: 1_000)

        return try await withTaskCancellationHandler {
            var frames: [Result] = []
            for (index, requestedMS) in timesMS.enumerated() {
                try Task.checkCancellation()
                let (image, actualTime) = try await generator.image(
                    at: CMTime(value: requestedMS, timescale: 1_000)
                )
                let actualMS = max(0, milliseconds(actualTime))
                let filename = String(format: "%02d-%012lld.jpg", index, actualMS)
                let imageURL = destinationDirectory.appending(path: filename)
                try writeJPEG(image, to: imageURL)
                frames.append(makeResult(actualMS, imageURL, image))
            }
            return frames
        } onCancel: {
            generator.cancelAllCGImageGeneration()
        }
    }

    public static func representatives(from frames: [FrameSample], limit: Int = 8) -> [FrameSample] {
        guard frames.count > limit, limit > 1 else {
            return Array(frames.prefix(max(0, limit)))
        }
        return (0..<limit).map { index in
            let position = Int(
                (Double(index) * Double(frames.count - 1) / Double(limit - 1)).rounded()
            )
            return frames[position]
        }
    }

    /// Stores the smallest durable UI representation. Model inference always
    /// uses separately extracted source-resolution frames, never this file.
    public static func writePersistentThumbnail(
        from sourceURL: URL,
        to destinationURL: URL,
        maximumBytes: Int = FrameExtractor.persistentThumbnailMaximumBytes
    ) throws {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else {
            throw FrameExtractionError.cannotReadImage(sourceURL.path)
        }
        let pixelSizes = [128, 112, 96, 80, 64, 56, 48]
        let qualities: [Double] = [0.28, 0.20, 0.14, 0.08]

        for pixels in pixelSizes {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: pixels
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                options as CFDictionary
            ) else { continue }
            for quality in qualities {
                guard let data = jpegData(image, quality: quality) else { continue }
                if data.count <= max(1, maximumBytes) {
                    try FileManager.default.createDirectory(
                        at: destinationURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try data.write(to: destinationURL, options: .atomic)
                    return
                }
            }
        }
        throw FrameExtractionError.cannotMeetThumbnailBudget(destinationURL.path)
    }

    /// Rewrites an existing durable frame in place when it exceeds the current
    /// thumbnail budget. Safe to call repeatedly during startup maintenance.
    public static func compactPersistentThumbnail(
        at url: URL,
        maximumBytes: Int = FrameExtractor.persistentThumbnailMaximumBytes
    ) throws {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        if let size = values.fileSize, size <= maximumBytes { return }
        let temporary = url.deletingLastPathComponent()
            .appending(path: ".\(url.lastPathComponent).thumbnail-\(UUID().uuidString)")
        do {
            try writePersistentThumbnail(
                from: url,
                to: temporary,
                maximumBytes: maximumBytes
            )
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    private static func milliseconds(_ time: CMTime) -> Int64 {
        let seconds = CMTimeGetSeconds(time)
        guard seconds.isFinite else { return 0 }
        return Int64((seconds * 1_000).rounded())
    }

    private static func perceptualHash(_ image: CGImage) -> UInt64 {
        var pixels = [UInt8](repeating: 0, count: 64)
        pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(
                data: bytes.baseAddress,
                width: 8,
                height: 8,
                bitsPerComponent: 8,
                bytesPerRow: 8,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else {
                return
            }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let average = pixels.reduce(0) { $0 + Int($1) } / pixels.count
        return pixels.enumerated().reduce(UInt64(0)) { result, item in
            item.element >= average ? result | (UInt64(1) << UInt64(item.offset)) : result
        }
    }

    private static func writeJPEG(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw FrameExtractionError.cannotWriteImage(url.path)
        }
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            throw FrameExtractionError.cannotWriteImage(url.path)
        }
    }

    private static func jpegData(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

/// 把调用方任务的取消传进非结构化后台任务：onCancel 置位，后台任务在
/// 自己的检查点读取。锁开销极小，只在标志读写间短暂持有。
final class CallerCancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    func checkCancelled() throws {
        lock.lock()
        let isCancelled = cancelled
        lock.unlock()
        if isCancelled {
            throw CancellationError()
        }
    }
}
