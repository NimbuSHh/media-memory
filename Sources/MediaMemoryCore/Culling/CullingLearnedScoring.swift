import CoreGraphics
import Foundation
import ImageIO
import Vision

/// Frozen regression trained against human overall aesthetics. The visual
/// predictor and final calibration are distinct from explanatory dimension scores.
enum CullingLearnedScoring {
    static let modelVersion = "photo-holistic-vision-ridge-20261028-v1"
    private struct Parameters: Decodable, Sendable {
        let schemaVersion: Int
        let modelVersion: String
        let featureRevision: Int
        let featureDimension: Int
        let preprocessing: String
        let visualWeights: [Double]
        let visualIntercept: Double
        let fusionWeights: [Double]
        let fusionIntercept: Double
        let recommendationThreshold: Double
    }
    private static let parameters: Parameters? = {
        guard let url = Bundle.module.url(forResource: "culling-aesthetics-v1", withExtension: "json"),
              let p = try? JSONDecoder().decode(Parameters.self, from: Data(contentsOf: url)),
              p.schemaVersion == 1, p.modelVersion == modelVersion,
              p.featureRevision == 2, p.featureDimension == 768,
              p.preprocessing == "imageio-exif-768-srgb-scalefit-v1",
              p.visualWeights.count == 768, p.visualWeights.allSatisfy(\.isFinite),
              p.visualIntercept.isFinite, p.fusionWeights.count == 5,
              p.fusionWeights.allSatisfy({ $0.isFinite && $0 >= 0 }), p.fusionIntercept.isFinite,
              p.recommendationThreshold.isFinite, (0.1...0.9).contains(p.recommendationThreshold) else { return nil }
        return p
    }()

    static func predict(vector: [Double]) throws -> CullingLearnedAesthetic {
        guard let p = parameters, vector.count == p.featureDimension, vector.allSatisfy(\.isFinite) else {
            throw CullingScoringError.invalidPhotoCalibration
        }
        let norm = sqrt(vector.reduce(0) { $0 + $1 * $1 })
        guard norm.isFinite, norm > 0 else { throw CullingScoringError.invalidPhotoCalibration }
        let value = p.visualIntercept + zip(vector, p.visualWeights).reduce(0) { $0 + ($1.0 / norm) * $1.1 }
        guard value.isFinite else { throw CullingScoringError.invalidPhotoCalibration }
        return CullingLearnedAesthetic(modelVersion: modelVersion, predictedMean: max(0, min(1, value)))
    }

    static func score(dimensions: [Double], visionScore: Double, learned: CullingLearnedAesthetic) throws -> Double {
        guard let p = parameters, dimensions.count == 3,
              dimensions.allSatisfy({ $0.isFinite && (0...5).contains($0) && $0 * 2 == ($0 * 2).rounded() }),
              visionScore.isFinite, (-1...1).contains(visionScore), learned.modelVersion == modelVersion,
              learned.predictedMean.isFinite, (0...1).contains(learned.predictedMean) else {
            throw CullingScoringError.invalidPhotoCalibration
        }
        let features = dimensions.map { $0 / 5 } + [(visionScore + 1) / 2, learned.predictedMean]
        let mean = max(0, min(1, p.fusionIntercept + zip(features, p.fusionWeights).reduce(0) { $0 + $1.0 * $1.1 }))
        let t = p.recommendationThreshold
        let value = mean <= t ? 3.5 * mean / t : 3.5 + 1.5 * (mean - t) / (1 - t)
        return (value * 100).rounded() / 100
    }

    /// This preprocessing is byte-for-byte equivalent in operations to the
    /// revision-2 extractor used to train and validate the frozen predictor.
    static func predict(url: URL) throws -> CullingLearnedAesthetic {
        try Task.checkCancellation()
        guard VNGenerateImageFeaturePrintRequest.supportedRevisions.contains(VNGenerateImageFeaturePrintRequestRevision2) else {
            throw CullingScoringError.invalidPhotoCalibration
        }
        // The URL's type hint is required for TIFF-derived RAW formats such as
        // Sony ARW; a byte-only source can misidentify them as undecodable TIFF.
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw CullingScoringError.invalidPhotoCalibration
        }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 768,
            kCGImageSourceShouldCacheImmediately: true]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              max(thumbnail.width, thumbnail.height) <= 768,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: thumbnail.width, height: thumbnail.height,
                  bitsPerComponent: 8, bytesPerRow: thumbnail.width * 4, space: space,
                  bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw CullingScoringError.invalidPhotoCalibration
        }
        context.interpolationQuality = .high
        context.draw(thumbnail, in: CGRect(x: 0, y: 0, width: thumbnail.width, height: thumbnail.height))
        guard let image = context.makeImage() else { throw CullingScoringError.invalidPhotoCalibration }
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = VNGenerateImageFeaturePrintRequestRevision2
        request.imageCropAndScaleOption = .scaleFit
        try VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])
        try Task.checkCancellation()
        guard let observation = request.results?.first, request.results?.count == 1,
              observation.elementType == .float, observation.elementCount == 768,
              observation.data.count == 768 * MemoryLayout<Float>.size else { throw CullingScoringError.invalidPhotoCalibration }
        let vector: [Double] = observation.data.withUnsafeBytes { raw in
            (0..<768).map { Double(raw.loadUnaligned(fromByteOffset: $0 * MemoryLayout<Float>.size, as: Float.self)) }
        }
        return try predict(vector: vector)
    }
}

extension CullingAutoAnalyzer {
    nonisolated static func applyingLearnedAesthetic(_ suggestion: CullingSuggestion,
        learned: CullingLearnedAesthetic?) throws -> CullingSuggestion {
        guard var report = suggestion.analysis, report.scoringVersion == CullingScoring.photoVersion,
              let dimensions = report.dimensionScores,
              try CullingScoring.validatedScore(for: report) == report.score else {
            throw CullingScoringError.invalidPhotoCalibration
        }
        var result = suggestion
        guard let learned, let calibration = report.photoCalibration else {
            report.issues.append(CullingIssue(code: "learned_aesthetics_unavailable", title: "整体审美预测未取得",
                detail: "本次保留原分项平均分；整体评分模型没有生成有效结果。", severity: "warning", confidence: 1))
            report.reviewRecommended = true
            result.analysis = report
            return result
        }
        report.learnedAesthetic = learned
        report.scoringVersion = CullingScoring.learnedVersion
        report.score = try CullingLearnedScoring.score(dimensions: dimensions, visionScore: calibration.visionScore, learned: learned)
        result.analysis = report
        if result.grade != -1 { result.grade = try CullingScoring.grade(for: report.score) }
        result.method += " · 整体审美校准"
        return result
    }
}
