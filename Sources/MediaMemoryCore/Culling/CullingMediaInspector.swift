@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers
@preconcurrency import Vision

/// A successful read of the indexed source version. This is a sampled-file
/// fingerprint check, not a cryptographic guarantee about every source byte.
public struct CullingSourceToken: Equatable, Sendable {
    public let assetID: String
    public let fingerprint: String
    public let verifiedAt: Date
}

public struct CullingPhotoMetadata: Equatable, Sendable {
    /// Dimensions before applying EXIF orientation.
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let orientation: Int
    public let captureDate: Date?
    public let camera: String?
    public let format: String
    public let isRaw: Bool
    public let limitations: [String]

    public var displayWidth: Int { (5...8).contains(orientation) ? pixelHeight : pixelWidth }
    public var displayHeight: Int { (5...8).contains(orientation) ? pixelWidth : pixelHeight }
}

/// CGImage is immutable; ImageIO decoding occurs away from the main actor.
public struct CullingPhotoImage: @unchecked Sendable {
    public let image: CGImage
    public let metadata: CullingPhotoMetadata
    public let sourceToken: CullingSourceToken
    public let isFullResolution: Bool
}

public struct CullingPhotoAnalysis: Equatable, Sendable {
    public let sourceToken: CullingSourceToken
    public let metadata: CullingPhotoMetadata
    /// The native Vision score, -1...1. It is neither a star rating nor importance.
    public let aestheticScore: Double?
    public let isUtility: Bool?
    public let perceptualHash: UInt64?
    public let luminanceVariance: Double
    public let limitations: [String]
}

public struct CullingVideoThumbnail: @unchecked Sendable {
    public let image: CGImage
    public let requestedTimeMS: Int64
    /// AVFoundation's actual source timestamp, without clamping to the request.
    public let actualTimeMS: Int64
    public let sourceToken: CullingSourceToken
    public let limitations: [String]
}

/// Measurements of displayed pixels, not RAW sensor exposure or a focus verdict.
struct CullingImageMetrics: Codable, Equatable, Sendable {
    let measuredWidth: Int
    let measuredHeight: Int
    let meanLuminance: Double
    let shadowFraction: Double
    let highlightFraction: Double
    let laplacianVariance: Double
    let edgeDensity: Double
}

struct CullingFaceSignal: Codable, Equatable, Sendable {
    let region: [Double]
    let detectionConfidence: Double
    let captureQuality: Double?
}

struct CullingDetailEvidence: @unchecked Sendable {
    let image: CGImage
    let label: String
    let region: [Double]
    let sourcePixelDetail: Bool
    let metrics: CullingImageMetrics
}

struct CullingPhotoEvidence: @unchecked Sendable {
    let overview: CGImage
    let metadata: CullingPhotoMetadata
    let metrics: CullingImageMetrics
    let aestheticScore: Double?
    let faces: [CullingFaceSignal]
    let details: [CullingDetailEvidence]
    let perceptualHash: UInt64?
    let luminanceVariance: Double
    let limitations: [String]
    let sourceToken: CullingSourceToken
}

/// Overview evidence never claims native detail. A review may request up to
/// three normalized, top-left source regions; an empty list uses local subject
/// detection, preserving the original analysis behavior.
enum CullingPhotoEvidenceMode: Hashable, Sendable {
    case overview
    case nativeReview(regions: [[Double]])
}

public enum CullingInspectionError: Error, LocalizedError, Equatable, Sendable {
    case wrongMediaKind
    case sourcePathMismatch
    case sourceChanged
    case unreadableImage
    case invalidImageDimensions
    case fullResolutionLimit
    case rawFullResolutionUnavailable
    case unreliableRawDecode
    case invalidEvidenceRegions
    case lowerResolutionDecode
    case invalidVideoTime

    public var errorDescription: String? {
        switch self {
        case .wrongMediaKind: "此操作不适用于这类素材。"
        case .sourcePathMismatch: "原片路径与素材记录不一致，请刷新媒体库。"
        case .sourceChanged: "原片版本已变化，请重新扫描并查看原片。"
        case .unreadableImage: "系统无法解码这张图片。"
        case .invalidImageDimensions: "图片尺寸无效或超过安全解码范围。"
        case .fullResolutionLimit: "图片超过原尺寸查看的内存预算（6400 万像素）；请在专业图像软件中核对细节。"
        case .rawFullResolutionUnavailable: "系统 RAW 解码器无法提供完整原始像素；当前只能查看预览，请用 RAW 显影软件核对细节。"
        case .unreliableRawDecode: "RAW 解码结果近乎纯黑，无法区分原片内容与系统解码异常；未据此生成评级，请核对系统解码权限和原片。"
        case .invalidEvidenceRegions: "原尺寸复核区域无效；最多支持三个原图归一化区域。"
        case .lowerResolutionDecode: "系统只返回了较小预览，不能作为原尺寸细节查看。"
        case .invalidVideoTime: "视频取帧时间无效。"
        }
    }
}

/// Read-only inspection of a caller-authorized source URL. It never acquires a
/// wider bookmark, writes sidecars, invokes remote models, or changes a grade.
public actor CullingMediaInspector {
    public static let shared = CullingMediaInspector()
    // Shared across instances, including after a timeout: a system decoder that
    // ignores cancellation must not allow another decode to pile up behind it.
    private static let operationGate = AsyncOperationGate()
    private static let maximumFullResolutionPixels = 64_000_000
    private static let maximumPreviewSourcePixels = 256_000_000
    private static let maximumImageDimension = 65_536
    private static let maximumOutputBytes = 512 * 1_024 * 1_024

    private struct EvidenceCacheKey: Hashable {
        let assetID: String
        let path: String
        let fingerprint: String
        let mode: CullingPhotoEvidenceMode
    }
    private struct EvidenceCacheEntry {
        let evidence: CullingPhotoEvidence
        var byteCount: Int
        var comparisonJPEG: Data?
    }
    private var evidenceCache: [EvidenceCacheKey: EvidenceCacheEntry] = [:]
    private var evidenceCacheOrder: [EvidenceCacheKey] = []
    private var evidenceCacheBytes = 0
    private let evidenceCacheByteLimit: Int
    private let evidenceCacheEntryLimit: Int

    public init() {
        evidenceCacheByteLimit = 48 * 1_024 * 1_024
        evidenceCacheEntryLimit = 8
    }

    /// Smaller budgets make the memory and invalidation contract testable
    /// without creating a large collection or invoking any real models.
    init(evidenceCacheByteLimit: Int, evidenceCacheEntryLimit: Int) {
        self.evidenceCacheByteLimit = max(0, min(48 * 1_024 * 1_024, evidenceCacheByteLimit))
        self.evidenceCacheEntryLimit = max(0, min(8, evidenceCacheEntryLimit))
    }

    var evidenceCacheUsage: (entries: Int, bytes: Int) { (evidenceCache.count, evidenceCacheBytes) }

    /// Analyze the same oriented whole-image pixels used by the visual model.
    /// A missing signal is explicit nil, never a neutral or fabricated score.
    nonisolated static func aestheticScore(for image: CGImage) throws -> Double? {
        try Task.checkCancellation()
        do {
            let request = VNCalculateImageAestheticsScoresRequest()
            request.revision = VNCalculateImageAestheticsScoresRequestRevision1
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            try Task.checkCancellation()
            guard let score = request.results?.first?.overallScore,
                  score.isFinite, (-1...1).contains(score) else { return nil }
            return Double(score)
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    /// Call after cancelling and draining the old analysis worker, so it cannot
    /// repopulate evidence for an explicit fresh analysis.
    public func clearAnalysisEvidence(assetIDs: Set<String>) {
        for key in Array(evidenceCache.keys) where assetIDs.contains(key.assetID) {
            removeCachedEvidence(key)
        }
    }

    public func verifySource(asset: MediaAssetRecord, url: URL) async throws -> CullingSourceToken {
        try await PipelineTiming.measure("culling_verify", id: PipelineTiming.cullingID) {
            try await perform(name: "原片核对", timeout: .seconds(12)) {
                let snapshot = try Self.beginRead(asset: asset, url: url)
                return try Self.finishRead(asset: asset, url: url, snapshot: snapshot)
            }
        }
    }

    /// Lightweight, source-checked grouping metadata and a fixed overview signature.
    /// Uses local Vision scene evidence, without a VLM or quality predictor, and does
    /// not reuse a native-review rendering or a score report's mutable hash.
    public func groupingFeature(asset: MediaAssetRecord, url: URL) async throws -> CullingGroupingFeature {
        try await perform(name: "照片分组特征", timeout: .seconds(40), priority: .background) {
            guard asset.mediaKind == .image else { throw CullingInspectionError.wrongMediaKind }
            let snapshot = try Self.beginRead(asset: asset, url: url)
            guard let source = CGImageSourceCreateWithURL(url as CFURL,
                [kCGImageSourceShouldCache: false] as CFDictionary),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
                throw CullingInspectionError.unreadableImage
            }
            let metadata = try Self.photoMetadata(source: source, url: url)
            let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
            let capture = CullingCaptureTime.parse(
                localTime: exif[kCGImagePropertyExifDateTimeOriginal] as? String,
                subsecond: exif[kCGImagePropertyExifSubsecTimeOriginal] as? String,
                offset: exif[kCGImagePropertyExifOffsetTimeOriginal] as? String)
            let rawSerial = (exif[kCGImagePropertyExifBodySerialNumber] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let serial = rawSerial.flatMap { value -> String? in
                guard !value.isEmpty, value.count <= 256, !value.allSatisfy({ $0 == "0" }),
                      value.lowercased() != "unknown" else { return nil }
                return value
            }
            var feature = CullingGroupingFeature(assetID: asset.id, sourceFingerprint: asset.fingerprint,
                captureTime: capture, cameraSerial: serial,
                displayWidth: metadata.displayWidth, displayHeight: metadata.displayHeight)
            do {
                let decoded = try Self.decodeAutoOverview(asset: asset, url: url)
                let signature = Self.visualSignature(decoded.image)
                feature.perceptualHash = signature.hash
                // visualSignature measures 0...255 luminance samples; grouping's
                // variance threshold is deliberately in normalized 0...1 units.
                feature.normalizedLuminanceVariance = signature.variance / (255 * 255)
                feature.displayWidth = decoded.metadata.displayWidth
                feature.displayHeight = decoded.metadata.displayHeight
                do { feature.sceneDescriptor = try CullingSceneDescriptor.extract(from: decoded.image) }
                catch is CancellationError { throw CancellationError() }
                catch { feature.sceneFailure = String(error.localizedDescription.prefix(512)) }
            } catch is CancellationError { throw CancellationError() }
            catch CullingInspectionError.sourceChanged { throw CullingInspectionError.sourceChanged }
            catch {
                // Metadata still provides a burst candidate. An undecodable frame
                // remains a visible/unverifiable member, never an implicit loser.
                feature.state = .metadataOnly
                feature.errorMessage = String(error.localizedDescription.prefix(512))
            }
            _ = try Self.finishRead(asset: asset, url: url, snapshot: snapshot)
            return feature
        }
    }

    public func learnedAesthetic(asset: MediaAssetRecord, url: URL) async throws -> CullingLearnedAesthetic? {
        try await PipelineTiming.measure("culling_calibration", id: PipelineTiming.cullingID) {
            try await perform(name: "整体审美预测", timeout: .seconds(35), priority: .background) {
                let snapshot = try Self.beginRead(asset: asset, url: url)
                let prediction: CullingLearnedAesthetic?
                do { prediction = try CullingLearnedScoring.predict(url: url) }
                catch { try Task.checkCancellation(); prediction = nil }
                _ = try Self.finishRead(asset: asset, url: url, snapshot: snapshot)
                return prediction
            }
        }
    }

    public func photoPreview(asset: MediaAssetRecord, url: URL,
                             maximumPixelSize: Int = 2_560) async throws -> CullingPhotoImage {
        try await perform(name: "图片预览", timeout: .seconds(25)) {
            try Self.decodePhoto(asset: asset, url: url,
                                 maximumPixelSize: min(4_096, max(32, maximumPixelSize)), full: false)
        }
    }

    public func photoFullResolution(asset: MediaAssetRecord, url: URL) async throws -> CullingPhotoImage {
        try await perform(name: "原尺寸图片", timeout: .seconds(35)) {
            try Self.decodePhoto(asset: asset, url: url, maximumPixelSize: nil, full: true)
        }
    }

    public func analyzePhoto(asset: MediaAssetRecord, url: URL) async throws -> CullingPhotoAnalysis {
        try await perform(name: "本机照片分析", timeout: .seconds(40), priority: .background) {
            let decoded = try Self.decodePhoto(asset: asset, url: url, maximumPixelSize: 1_280, full: false)
            let signature = Self.visualSignature(decoded.image)
            var limitations = decoded.metadata.limitations
            var score: Double?
            var utility: Bool?
            try Task.checkCancellation()
            do {
                let request = VNCalculateImageAestheticsScoresRequest()
                let handler = VNImageRequestHandler(cgImage: decoded.image, options: [:])
                try handler.perform([request])
                if let observation = request.results?.first, observation.overallScore.isFinite {
                    score = Double(observation.overallScore)
                    utility = observation.isUtility
                } else {
                    limitations.append("本机审美分析未返回结果。")
                }
            } catch {
                try Task.checkCancellation()
                limitations.append("本机审美分析不可用；仍可手动评级。")
            }
            try Task.checkCancellation()
            // Analysis is tied to the decoded version. Recheck after Vision as
            // it may have run for seconds while the source was externally edited.
            let snapshot = try Self.beginRead(asset: asset, url: url)
            let token = try Self.finishRead(asset: asset, url: url, snapshot: snapshot)
            limitations.append("审美分只作排序参考，不代表清晰度、睁眼、内容重要性或删除建议。")
            return CullingPhotoAnalysis(sourceToken: token, metadata: decoded.metadata,
                aestheticScore: score, isUtility: utility, perceptualHash: signature.hash,
                luminanceVariance: signature.variance, limitations: limitations)
        }
    }

    /// Bounded, version-checked evidence. The overview path does not create a
    /// native-size output or run Vision. Native review only retains independent
    /// <=1024-pixel crops, never a full-resolution image provider.
    func autoPhotoEvidence(asset: MediaAssetRecord, url: URL,
        mode: CullingPhotoEvidenceMode = .nativeReview(regions: [])) async throws -> CullingPhotoEvidence {
        try Task.checkCancellation()
        guard asset.mediaKind == .image else { throw CullingInspectionError.wrongMediaKind }
        if case let .nativeReview(regions) = mode {
            guard regions.count <= 3, regions.allSatisfy(Self.validEvidenceRegion) else {
                throw CullingInspectionError.invalidEvidenceRegions
            }
        }
        let key = EvidenceCacheKey(assetID: asset.id, path: url.standardizedFileURL.path,
            fingerprint: asset.fingerprint, mode: mode)
        if let cached = evidenceCache[key] {
            do { _ = try await verifySource(asset: asset, url: url) }
            catch { removeCachedEvidence(key); throw error }
            try Task.checkCancellation()
            evidenceCacheOrder.removeAll { $0 == key }
            evidenceCacheOrder.append(key)
            return cached.evidence
        }
        let evidence: CullingPhotoEvidence
        switch mode {
        case .overview:
            evidence = try await perform(name: "选片总览证据", timeout: .seconds(35), priority: .background) {
                let preview = try Self.decodeAutoOverview(asset: asset, url: url)
                let signature = Self.visualSignature(preview.image)
                return CullingPhotoEvidence(overview: preview.image, metadata: preview.metadata,
                    metrics: try Self.pixelMetrics(preview.image), aestheticScore: nil, faces: [], details: [],
                    perceptualHash: signature.hash, luminanceVariance: signature.variance,
                    limitations: preview.metadata.limitations + ["本轮仅检查预览，不确认微小失焦、抖动或眼部状态；需要时另取原始像素复核。"],
                    sourceToken: preview.sourceToken)
            }
        case let .nativeReview(regions):
            let overviewKey = EvidenceCacheKey(assetID: asset.id, path: url.standardizedFileURL.path,
                fingerprint: asset.fingerprint, mode: .overview)
            evidence = try await nativePhotoEvidence(asset: asset, url: url, requestedRegions: regions,
                cachedOverview: evidenceCache[overviewKey]?.evidence)
        }
        try Task.checkCancellation()
        cacheEvidence(evidence, key: key)
        return evidence
    }

    private func nativePhotoEvidence(asset: MediaAssetRecord, url: URL,
        requestedRegions: [[Double]], cachedOverview: CullingPhotoEvidence?) async throws -> CullingPhotoEvidence {
        try await perform(name: "选片照片原尺寸证据", timeout: .seconds(65), priority: .background) {
            let preview: CullingPhotoImage
            if let cachedOverview {
                preview = CullingPhotoImage(image: cachedOverview.overview, metadata: cachedOverview.metadata,
                    sourceToken: cachedOverview.sourceToken, isFullResolution: false)
            } else {
                preview = try Self.decodeAutoOverview(asset: asset, url: url)
            }
            var overview = preview.image
            var metadata = preview.metadata
            var limitations = preview.metadata.limitations
            var native: CGImage?
            do {
                let decoded = try Self.decodePhoto(asset: asset, url: url, maximumPixelSize: nil, full: true)
                native = decoded.image
                metadata = decoded.metadata
                if metadata.isRaw {
                    // A native RAW review uses a single sensor rendering for
                    // its overview and crops. Embedded previews can differ in
                    // crop, tone curve, or camera processing.
                    overview = try Self.independentOverview(decoded.image, maximumDimension: 1_600)
                    limitations = decoded.metadata.limitations
                }
            } catch is CancellationError { throw CancellationError() }
            catch CullingInspectionError.sourceChanged { throw CullingInspectionError.sourceChanged }
            catch {
                limitations.append("未取得原尺寸细节；失焦、微抖和闭眼仅能标为待核对，不能据此淘汰。")
            }
            let signature = Self.visualSignature(overview)
            let metrics = try Self.pixelMetrics(overview)
            if metadata.isRaw, metrics.meanLuminance < 0.002, metrics.laplacianVariance < 0.01 {
                throw CullingInspectionError.unreliableRawDecode
            }
            var aesthetic: Double?
            var faces: [CullingFaceSignal] = []
            var focusRegions: [(String, [Double])] = requestedRegions.enumerated().map {
                ("指定复核区域 \($0.offset + 1) 的原尺寸细节", $0.element)
            }
            if requestedRegions.isEmpty {
                do {
                    aesthetic = try Self.aestheticScore(for: overview)
                    if aesthetic == nil { limitations.append("本机审美指标不可用。") }
                } catch {
                    try Task.checkCancellation()
                    limitations.append("本机审美指标不可用。")
                }
                try Task.checkCancellation()
                do {
                    let request = VNDetectFaceCaptureQualityRequest()
                    request.revision = VNDetectFaceCaptureQualityRequestRevision3
                    try VNImageRequestHandler(cgImage: overview, options: [:]).perform([request])
                    let detected: [VNFaceObservation] = request.results ?? []
                    let sortedFaces = detected.sorted { left, right in
                        let leftArea = left.boundingBox.width * left.boundingBox.height
                        let rightArea = right.boundingBox.width * right.boundingBox.height
                        return leftArea > rightArea
                    }
                    for observation in sortedFaces.prefix(3) {
                        guard let region = Self.topLeftRegion(observation.boundingBox) else { continue }
                        let quality = observation.faceCaptureQuality.map { Double($0) }
                        faces.append(CullingFaceSignal(region: region, detectionConfidence: Double(observation.confidence),
                            captureQuality: quality?.isFinite == true ? quality : nil))
                    }
                    focusRegions = faces.prefix(2).enumerated().map { ("人脸区域 \($0.offset + 1) 的原尺寸细节", $0.element.region) }
                } catch {
                    try Task.checkCancellation()
                    limitations.append("人脸捕获质量检测不可用；不能据此判断睁眼或人脸清晰度。")
                }
                try Task.checkCancellation()
                if focusRegions.count < 2 {
                    do {
                        let request = VNGenerateAttentionBasedSaliencyImageRequest()
                        try VNImageRequestHandler(cgImage: overview, options: [:]).perform([request])
                        if let box = request.results?.first?.salientObjects?.first?.boundingBox,
                           let region = Self.topLeftRegion(box) {
                            focusRegions.append(("视觉关注区域细节（主体位置候选）", region))
                        }
                    } catch {
                        try Task.checkCancellation()
                        limitations.append("主体候选定位不可用。")
                    }
                }
            }
            if focusRegions.isEmpty { focusRegions = [("中心区域细节（不保证是主体）", [0.25, 0.25, 0.5, 0.5])] }
            var details: [CullingDetailEvidence] = []
            if let native {
                for (label, region) in focusRegions.prefix(3) {
                    try Task.checkCancellation()
                    if let crop = Self.sourcePixelCrop(native, around: region) {
                        details.append(CullingDetailEvidence(image: crop.image, label: label,
                            region: crop.region, sourcePixelDetail: true,
                            metrics: try Self.pixelMetrics(crop.image, maximumDimension: 1_024)))
                    }
                }
            }
            let snapshot = try Self.beginRead(asset: asset, url: url)
            let token = try Self.finishRead(asset: asset, url: url, snapshot: snapshot)
            return CullingPhotoEvidence(overview: overview, metadata: metadata, metrics: metrics,
                aestheticScore: aesthetic, faces: faces, details: details,
                perceptualHash: signature.hash, luminanceVariance: signature.variance,
                limitations: limitations, sourceToken: token)
        }
    }

    /// 成对换序复核会再次使用同一张总览。复用已经核验的同一像素对象，
    /// 编码字节计入既有预算，不为 JPEG 挤出已解码的图像。
    func comparisonOverview(_ evidence: CullingPhotoEvidence) throws -> Data {
        try Task.checkCancellation()
        let key = evidenceCacheOrder.last { evidenceCache[$0]?.evidence.overview === evidence.overview }
        if let key, let jpeg = evidenceCache[key]?.comparisonJPEG {
            PipelineTiming.mark("comparison_jpeg_hit", id: PipelineTiming.cullingID)
            return jpeg
        }
        let jpeg = try CullingComparisonService.encode(evidence.overview, maximumDimension: 768)
        if let key, jpeg.count <= evidenceCacheByteLimit - evidenceCacheBytes {
            evidenceCache[key]?.comparisonJPEG = jpeg
            evidenceCache[key]?.byteCount += jpeg.count
            evidenceCacheBytes += jpeg.count
        }
        return jpeg
    }

    private func removeCachedEvidence(_ key: EvidenceCacheKey) {
        if let removed = evidenceCache.removeValue(forKey: key) { evidenceCacheBytes -= removed.byteCount }
        evidenceCacheOrder.removeAll { $0 == key }
    }

    private func cacheEvidence(_ evidence: CullingPhotoEvidence, key: EvidenceCacheKey) {
        let images = [evidence.overview] + evidence.details.map(\.image)
        let byteCount = images.reduce(0) { $0 + $1.bytesPerRow * $1.height }
        guard evidenceCacheEntryLimit > 0, byteCount <= evidenceCacheByteLimit else { return }
        removeCachedEvidence(key)
        while evidenceCache.count >= evidenceCacheEntryLimit || evidenceCacheBytes + byteCount > evidenceCacheByteLimit {
            guard let oldest = evidenceCacheOrder.first else { return }
            removeCachedEvidence(oldest)
        }
        evidenceCache[key] = EvidenceCacheEntry(evidence: evidence, byteCount: byteCount)
        evidenceCacheOrder.append(key)
        evidenceCacheBytes += byteCount
    }

    private nonisolated static func validEvidenceRegion(_ region: [Double]) -> Bool {
        region.count == 4 && region.allSatisfy(\.isFinite) && region[0] >= 0 && region[1] >= 0
            && region[2] > 0 && region[3] > 0 && region[0] + region[2] <= 1 && region[1] + region[3] <= 1
    }

    private nonisolated static func decodeAutoOverview(asset: MediaAssetRecord, url: URL) throws -> CullingPhotoImage {
        guard asset.mediaKind == .image else { throw CullingInspectionError.wrongMediaKind }
        let snapshot = try beginRead(asset: asset, url: url)
        return try autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL,
                [kCGImageSourceShouldCache: false] as CFDictionary) else { throw CullingInspectionError.unreadableImage }
            var metadata = try photoMetadata(source: source, url: url)
            let genuineRaw = UTType(metadata.format)?.conforms(to: .rawImage) == true
            var options: [CFString: Any] = [kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1_600, kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceShouldAllowFloat: false]
            // For real RAW, first request only its embedded preview. The
            // "Always" option needlessly runs a sensor decode for each file.
            if !genuineRaw { options[kCGImageSourceCreateThumbnailFromImageIfAbsent] = true }
            var decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            let minimumLongEdge = min(1_024, max(metadata.displayWidth, metadata.displayHeight))
            let needsLargerPreview = decoded.map { max($0.width, $0.height) < minimumLongEdge } ?? true
            let looksBlack = try decoded.map { try suspiciousBlack($0) } ?? false
            if genuineRaw && (needsLargerPreview || looksBlack) {
                let raw = try decodeRawImage(asset: asset, url: url, snapshot: snapshot,
                    previewMetadata: metadata, maximumPixelSize: 1_600)
                decoded = raw.image
                metadata = raw.metadata
            } else if !genuineRaw && needsLargerPreview {
                options[kCGImageSourceCreateThumbnailFromImageAlways] = true
                decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            }
            guard let decoded, max(decoded.width, decoded.height) <= 1_602 else {
                throw CullingInspectionError.unreadableImage
            }
            // Detach from ImageIO/Core Image providers before returning or
            // caching; a thumbnail must not keep a RAW source allocation alive.
            let overview = try independentOverview(decoded, maximumDimension: 1_600)
            if metadata.isRaw, try suspiciousBlack(overview) { throw CullingInspectionError.unreliableRawDecode }
            let token = try finishRead(asset: asset, url: url, snapshot: snapshot)
            return CullingPhotoImage(image: overview, metadata: metadata, sourceToken: token, isFullResolution: false)
        }
    }

    private nonisolated static func suspiciousBlack(_ image: CGImage) throws -> Bool {
        let metrics = try pixelMetrics(image, maximumDimension: 128)
        return metrics.meanLuminance < 0.002 && metrics.laplacianVariance < 0.01
    }

    private nonisolated static func independentOverview(_ image: CGImage, maximumDimension: Int) throws -> CGImage {
        let ratio = min(1, Double(maximumDimension) / Double(max(image.width, image.height)))
        let width = max(1, Int(Double(image.width) * ratio)), height = max(1, Int(Double(image.height) * ratio))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw CullingInspectionError.unreadableImage }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let result = context.makeImage() else { throw CullingInspectionError.unreadableImage }
        return result
    }

    nonisolated static func pixelMetrics(_ image: CGImage, maximumDimension: Int = 512) throws -> CullingImageMetrics {
        let scale = min(1, Double(max(16, min(1_024, maximumDimension))) / Double(max(image.width, image.height)))
        let width = max(3, Int(Double(image.width) * scale)), height = max(3, Int(Double(image.height) * scale))
        var values = [UInt8](repeating: 0, count: width * height)
        let drawn = values.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .high
            context.setFillColor(gray: 0.5, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { throw CullingInspectionError.unreadableImage }
        var sum = 0.0, dark = 0, light = 0
        for value in values { sum += Double(value); if value <= 5 { dark += 1 }; if value >= 250 { light += 1 } }
        var lapSum = 0.0, lapSquare = 0.0, edges = 0
        let count = (width - 2) * (height - 2)
        for y in 1..<(height - 1) {
            if y % 64 == 0 { try Task.checkCancellation() }
            for x in 1..<(width - 1) {
                let i = y * width + x
                let lap = Double(Int(values[i - 1]) + Int(values[i + 1]) + Int(values[i - width]) + Int(values[i + width]) - 4 * Int(values[i]))
                lapSum += lap; lapSquare += lap * lap
                let gradient = abs(Int(values[i + 1]) - Int(values[i - 1])) + abs(Int(values[i + width]) - Int(values[i - width]))
                if gradient > 40 { edges += 1 }
            }
        }
        let total = Double(values.count), n = Double(count), lapMean = lapSum / n
        return CullingImageMetrics(measuredWidth: width, measuredHeight: height, meanLuminance: sum / total / 255,
            shadowFraction: Double(dark) / total, highlightFraction: Double(light) / total,
            laplacianVariance: max(0, lapSquare / n - lapMean * lapMean), edgeDensity: Double(edges) / n)
    }

    private nonisolated static func topLeftRegion(_ box: CGRect) -> [Double]? {
        let box = box.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !box.isNull, box.width > 0, box.height > 0,
              [box.minX, box.minY, box.width, box.height].allSatisfy(\.isFinite) else { return nil }
        return [Double(box.minX), Double(1 - box.maxY), Double(box.width), Double(box.height)]
    }

    private nonisolated static func sourcePixelCrop(_ image: CGImage, around region: [Double]) -> (image: CGImage, region: [Double])? {
        guard region.count == 4 else { return nil }
        let width = Double(image.width), height = Double(image.height)
        let cropWidth = min(width, max(384, min(1_024, region[2] * width * 1.4)))
        let cropHeight = min(height, max(384, min(1_024, region[3] * height * 1.4)))
        let x = min(max(0, (region[0] + region[2] / 2) * width - cropWidth / 2), width - cropWidth)
        let y = min(max(0, (region[1] + region[3] / 2) * height - cropHeight / 2), height - cropHeight)
        let rect = CGRect(x: floor(x), y: floor(y), width: floor(cropWidth), height: floor(cropHeight))
        guard let cropped = image.cropping(to: rect),
              let context = CGContext(data: nil, width: cropped.width, height: cropped.height,
                bitsPerComponent: 8, bytesPerRow: cropped.width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // Materialize independent pixels; CGImage.cropping alone retains the
        // original full-resolution image provider and its entire allocation.
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: cropped.width, height: cropped.height))
        guard let copy = context.makeImage() else { return nil }
        return (copy, [rect.minX / width, rect.minY / height, rect.width / width, rect.height / height])
    }

    public func videoThumbnail(asset: MediaAssetRecord, url: URL, timeMS: Int64,
                               maximumPixelSize: Int = 1_280) async throws -> CullingVideoThumbnail {
        try await videoThumbnail(asset: asset, url: url, timeMS: timeMS, maximumPixelSize: maximumPixelSize, generator: nil)
    }

    // Keep only the decoder between requests. Each frame has its own timeout,
    // cancellation, priority, source checks and lifetime.
    nonisolated func sampleVideo(asset: MediaAssetRecord, url: URL, times: [Int64], maximumPixelSize: Int,
                                 reuse: Bool, consume: (CullingVideoThumbnail) throws -> Void) async throws {
        var generator: AVAssetImageGenerator?
        if reuse {
            guard asset.mediaKind == .video else { throw CullingInspectionError.wrongMediaKind }
            _ = try await verifySource(asset: asset, url: url)
            generator = Self.videoGenerator(url: url, maximumPixelSize: maximumPixelSize)
        }
        for time in times {
            try Task.checkCancellation()
            let frame = try await videoThumbnail(asset: asset, url: url, timeMS: time,
                maximumPixelSize: maximumPixelSize, generator: generator)
            try consume(frame)
        }
    }

    private nonisolated static func videoGenerator(url: URL, maximumPixelSize: Int) -> AVAssetImageGenerator {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        let maximumSize = min(2_560, max(32, maximumPixelSize))
        generator.maximumSize = CGSize(width: maximumSize, height: maximumSize)
        generator.requestedTimeToleranceBefore = CMTime(value: 100, timescale: 1_000)
        generator.requestedTimeToleranceAfter = CMTime(value: 100, timescale: 1_000)
        return generator
    }

    private nonisolated func videoThumbnail(asset: MediaAssetRecord, url: URL, timeMS: Int64, maximumPixelSize: Int,
                                generator shared: AVAssetImageGenerator?) async throws -> CullingVideoThumbnail {
        try await perform(name: "视频预览", timeout: .seconds(25)) {
            guard asset.mediaKind == .video else { throw CullingInspectionError.wrongMediaKind }
            guard timeMS >= 0, timeMS < max(1, asset.durationMS) else {
                throw CullingInspectionError.invalidVideoTime
            }
            let snapshot = try Self.beginRead(asset: asset, url: url)
            let generator = shared ?? Self.videoGenerator(url: url, maximumPixelSize: maximumPixelSize)
            return try await withTaskCancellationHandler {
                let (image, actualTime) = try await generator.image(at: CMTime(value: timeMS, timescale: 1_000))
                try Task.checkCancellation()
                let actualSeconds = CMTimeGetSeconds(actualTime)
                guard actualSeconds.isFinite, actualSeconds >= 0,
                      actualSeconds * 1_000 < Double(Int64.max) else {
                    throw CullingInspectionError.invalidVideoTime
                }
                let token = try Self.finishRead(asset: asset, url: url, snapshot: snapshot)
                return CullingVideoThumbnail(image: image, requestedTimeMS: timeMS,
                    actualTimeMS: Int64((actualSeconds * 1_000).rounded()), sourceToken: token,
                    limitations: ["缩略图仅表示所示时间点；不能代表整段视频的画面、声音或技术质量。",
                                  "系统显示未应用用户的 Log LUT 或调色方案。"])
            } onCancel: {
                generator.cancelAllCGImageGeneration()
            }
        }
    }

    /// Candidate groups only. Every member must resemble the representative;
    /// avoiding transitive chaining prevents A≈B≈C from implying A≈C.
    public nonisolated static func similarityGroups(analyses: [String: CullingPhotoAnalysis]) -> [[String]] {
        var groups: [[String]] = []
        for id in analyses.keys.sorted() {
            guard let candidate = analyses[id], candidate.perceptualHash != nil,
                  candidate.luminanceVariance >= 20 else { continue }
            if let index = groups.firstIndex(where: { group in
                guard let reference = analyses[group[0]],
                      let lhs = reference.perceptualHash, let rhs = candidate.perceptualHash else { return false }
                let lhsAspect = Double(reference.metadata.displayWidth) / Double(max(1, reference.metadata.displayHeight))
                let rhsAspect = Double(candidate.metadata.displayWidth) / Double(max(1, candidate.metadata.displayHeight))
                return abs(log(lhsAspect / rhsAspect)) < 0.08 && (lhs ^ rhs).nonzeroBitCount <= 6
            }) {
                groups[index].append(id)
            } else {
                groups.append([id])
            }
        }
        return groups.filter { $0.count > 1 }
    }

    private nonisolated func perform<T: Sendable>(name: String, timeout: Duration,
        priority: AsyncOperationPriority = .foreground,
        operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let gate = Self.operationGate
        return try await AsyncTimeout.run(for: timeout, operationName: name) {
            let trace = PipelineTiming.cullingID
            try await PipelineTiming.measure("culling_inspector_gate", id: trace) {
                try await gate.acquire(priority: priority)
            }
            let worker = Task.detached(priority: priority == .foreground ? .userInitiated : .utility) {
                do {
                    try Task.checkCancellation()
                    let result = try await PipelineTiming.measure("culling_inspector_work", id: trace) {
                        try await operation()
                    }
                    try Task.checkCancellation()
                    await gate.release()
                    return result
                } catch {
                    await gate.release()
                    throw error
                }
            }
            return try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
        }
    }

    private nonisolated static func beginRead(asset: MediaAssetRecord, url: URL) throws -> MediaFileSnapshot {
        try Task.checkCancellation()
        guard url.isFileURL, url.standardizedFileURL.path == URL(fileURLWithPath: asset.standardizedPath).standardizedFileURL.path else {
            throw CullingInspectionError.sourcePathMismatch
        }
        let snapshot = try FileFingerprint.snapshot(for: url)
        guard snapshot.fileSize == asset.fileSize,
              try FileFingerprint.lightFingerprint(for: url, snapshot: snapshot) == asset.fingerprint else {
            throw CullingInspectionError.sourceChanged
        }
        try Task.checkCancellation()
        return snapshot
    }

    private nonisolated static func finishRead(asset: MediaAssetRecord, url: URL,
                                               snapshot: MediaFileSnapshot) throws -> CullingSourceToken {
        try Task.checkCancellation()
        let after = try FileFingerprint.snapshot(for: url)
        guard after == snapshot,
              try FileFingerprint.lightFingerprint(for: url, snapshot: after) == asset.fingerprint,
              try FileFingerprint.snapshot(for: url) == after else {
            throw CullingInspectionError.sourceChanged
        }
        try Task.checkCancellation()
        return CullingSourceToken(assetID: asset.id, fingerprint: asset.fingerprint, verifiedAt: Date())
    }

    private nonisolated static func decodePhoto(asset: MediaAssetRecord, url: URL,
        maximumPixelSize: Int?, full: Bool) throws -> CullingPhotoImage {
        guard asset.mediaKind == .image else { throw CullingInspectionError.wrongMediaKind }
        let snapshot = try beginRead(asset: asset, url: url)
        return try autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL,
                [kCGImageSourceShouldCache: false] as CFDictionary) else {
                throw CullingInspectionError.unreadableImage
            }
            let metadata = try photoMetadata(source: source, url: url)
            if full {
                if metadata.isRaw {
                    return try decodeRawFullResolution(asset: asset, url: url, snapshot: snapshot,
                                                       previewMetadata: metadata)
                }
                guard metadata.pixelWidth <= maximumFullResolutionPixels / metadata.pixelHeight else {
                    throw CullingInspectionError.fullResolutionLimit
                }
            }
            try Task.checkCancellation()
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize ?? max(metadata.pixelWidth, metadata.pixelHeight),
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceShouldAllowFloat: false
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                throw CullingInspectionError.unreadableImage
            }
            guard image.bytesPerRow <= maximumOutputBytes / max(1, image.height) else {
                throw CullingInspectionError.fullResolutionLimit
            }
            if let maximumPixelSize, max(image.width, image.height) > maximumPixelSize {
                throw CullingInspectionError.invalidImageDimensions
            }
            if full && (image.width != metadata.displayWidth || image.height != metadata.displayHeight) {
                throw CullingInspectionError.lowerResolutionDecode
            }
            let token = try finishRead(asset: asset, url: url, snapshot: snapshot)
            return CullingPhotoImage(image: image, metadata: metadata, sourceToken: token,
                                     isFullResolution: full)
        }
    }

    private nonisolated static func decodeRawFullResolution(asset: MediaAssetRecord, url: URL,
        snapshot: MediaFileSnapshot, previewMetadata: CullingPhotoMetadata) throws -> CullingPhotoImage {
        try decodeRawImage(asset: asset, url: url, snapshot: snapshot,
            previewMetadata: previewMetadata, maximumPixelSize: nil)
    }

    private nonisolated static func decodeRawImage(asset: MediaAssetRecord, url: URL,
        snapshot: MediaFileSnapshot, previewMetadata: CullingPhotoMetadata,
        maximumPixelSize: Int?) throws -> CullingPhotoImage {
        // CIRAWFilter's outputImage decodes sensor data. Its previewImage is
        // deliberately never used for full-resolution inspection.
        // CIRAWFilter also accepts ordinary TIFF/JPEG files. A RAW-looking
        // extension alone cannot establish that its output decodes sensor data.
        guard UTType(previewMetadata.format)?.conforms(to: .rawImage) == true,
              let raw = CIRAWFilter(imageURL: url) else {
            throw CullingInspectionError.rawFullResolutionUnavailable
        }
        let size = raw.nativeSize
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              size.width <= Double(maximumImageDimension), size.height <= Double(maximumImageDimension) else {
            throw CullingInspectionError.invalidImageDimensions
        }
        let width = Int(size.width), height = Int(size.height)
        let sourcePixelLimit = maximumPixelSize == nil ? maximumFullResolutionPixels : maximumPreviewSourcePixels
        guard width <= sourcePixelLimit / max(1, height) else {
            throw CullingInspectionError.fullResolutionLimit
        }
        raw.scaleFactor = maximumPixelSize.map { min(1, Float($0) / Float(max(width, height))) } ?? 1
        raw.isDraftModeEnabled = false
        raw.extendedDynamicRangeAmount = 0
        let orientation = Int(raw.orientation.rawValue)
        let metadata = CullingPhotoMetadata(pixelWidth: width, pixelHeight: height,
            orientation: orientation, captureDate: previewMetadata.captureDate,
            camera: previewMetadata.camera, format: previewMetadata.format, isRaw: true,
            limitations: ["RAW 经本机 Core Image 原始数据解码，采用系统默认显影与 SDR 显示；未应用用户的显影预设。",
                          maximumPixelSize == nil
                            ? "原尺寸图可核对细节，色彩和明暗仍应在最终显影流程中判断。"
                            : "这是缩小显影预览，不是原始像素细节；未据此确认微小失焦或眼部状态。"])
        try Task.checkCancellation()
        guard let output = raw.outputImage, !output.extent.isInfinite, !output.extent.isNull,
              output.extent.width > 0, output.extent.height > 0 else {
            throw CullingInspectionError.rawFullResolutionUnavailable
        }
        if let maximumPixelSize {
            guard max(output.extent.width, output.extent.height) <= Double(maximumPixelSize + 2) else {
                throw CullingInspectionError.invalidImageDimensions
            }
        } else if output.extent.width != Double(metadata.displayWidth) || output.extent.height != Double(metadata.displayHeight) {
            throw CullingInspectionError.rawFullResolutionUnavailable
        }
        // Limit source pixels before rendering, use 8-bit SDR output, disable
        // retained intermediate caches, and release the context after this read.
        // Core Image still owns its transient decoder working memory.
        let context = CIContext(options: [.cacheIntermediates: false])
        defer { context.clearCaches() }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let image = context.createCGImage(output, from: output.extent,
                  format: .RGBA8, colorSpace: colorSpace) else {
            throw CullingInspectionError.rawFullResolutionUnavailable
        }
        if maximumPixelSize == nil && (image.width != metadata.displayWidth || image.height != metadata.displayHeight) {
            throw CullingInspectionError.rawFullResolutionUnavailable
        }
        let token = try finishRead(asset: asset, url: url, snapshot: snapshot)
        return CullingPhotoImage(image: image, metadata: metadata, sourceToken: token, isFullResolution: maximumPixelSize == nil)
    }

    private nonisolated static func photoMetadata(source: CGImageSource, url: URL) throws -> CullingPhotoMetadata {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, width <= maximumImageDimension, height <= maximumImageDimension,
              width <= maximumPreviewSourcePixels / height else {
            throw CullingInspectionError.invalidImageDimensions
        }
        let orientationValue = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let orientation = (1...8).contains(orientationValue) ? orientationValue : 1
        let typeID = CGImageSourceGetType(source).map { $0 as String } ?? "unknown"
        let rawExtensions: Set<String> = ["dng", "cr2", "cr3", "nef", "nrw", "arw", "srf", "sr2", "raf", "rw2", "orf", "pef", "srw", "3fr", "fff", "iiq", "rwl", "raw"]
        let isRaw = UTType(typeID)?.conforms(to: .rawImage) == true || rawExtensions.contains(url.pathExtension.lowercased())
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        var limitations = ["使用系统图像解码显示；不替代 RAW 显影或 HDR 色彩校验。"]
        var captureDate: Date?
        if let text = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.isLenient = false
            if let offset = exif[kCGImagePropertyExifOffsetTimeOriginal] as? String {
                formatter.dateFormat = "yyyy:MM:dd HH:mm:ssXXXXX"
                captureDate = formatter.date(from: text + offset)
            } else {
                formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
                formatter.timeZone = .current
                captureDate = formatter.date(from: text)
                limitations.append("拍摄时间没有时区信息，按本机时区解释。")
            }
        }
        let cameraParts = [tiff[kCGImagePropertyTIFFMake] as? String, tiff[kCGImagePropertyTIFFModel] as? String]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if isRaw { limitations.append("RAW 仅显示系统可解码预览，可能是内嵌 JPEG；不用于判断原始像素细节。") }
        return CullingPhotoMetadata(pixelWidth: width, pixelHeight: height, orientation: orientation,
            captureDate: captureDate, camera: cameraParts.isEmpty ? nil : cameraParts.joined(separator: " "),
            format: typeID, isRaw: isRaw, limitations: limitations)
    }

    private nonisolated static func visualSignature(_ image: CGImage) -> (hash: UInt64?, variance: Double) {
        let width = 9, height = 8
        var samples = [UInt8](repeating: 0, count: width * height)
        let drawn = samples.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .high
            context.setFillColor(gray: 0.5, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return (nil, 0) }
        let mean = samples.reduce(0.0) { $0 + Double($1) } / Double(samples.count)
        let variance = samples.reduce(0.0) { $0 + pow(Double($1) - mean, 2) } / Double(samples.count)
        guard variance >= 20 else { return (nil, variance) }
        var hash: UInt64 = 0
        for row in 0..<height {
            for column in 0..<8 where samples[row * width + column] > samples[row * width + column + 1] {
                hash |= UInt64(1) << UInt64(row * 8 + column)
            }
        }
        return (hash, variance)
    }
}
