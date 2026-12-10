import CoreGraphics
import Foundation
@preconcurrency import Vision

/// Local scene evidence, never an identity or substitutability judgement.
public struct CullingSceneDescriptor: Codable, Equatable, Sendable {
    public static let currentVersion = "vision-featureprint-r2-scale-fill-normalized-v1"
    public static let dimension = 768
    public var version: String
    public var values: [Float]

    public init?(values: [Float], version: String = currentVersion) {
        guard version == Self.currentVersion, values.count == Self.dimension,
              values.allSatisfy(\.isFinite) else { return nil }
        let norm = sqrt(values.reduce(0.0) { $0 + Double($1) * Double($1) })
        guard norm.isFinite, norm > 0.000_001 else { return nil }
        self.version = version
        self.values = values.map { Float(Double($0) / norm) }
    }

    /// Decoding bypasses the normalizing initializer, so persisted data is checked too.
    public var isValid: Bool {
        guard version == Self.currentVersion, values.count == Self.dimension,
              values.allSatisfy(\.isFinite) else { return false }
        let normSquared = values.reduce(0.0) { $0 + Double($1) * Double($1) }
        return (0.99...1.01).contains(normSquared)
    }

    public func distance(to other: Self) -> Double? {
        guard isValid, other.isValid else { return nil }
        return Self.distance(values, other.values)
    }

    static func distance(_ a: [Float], _ b: [Float]) -> Double {
        precondition(a.count == b.count)
        var total = 0.0
        for i in a.indices { let delta = Double(a[i]) - Double(b[i]); total += delta * delta }
        return sqrt(total)
    }

    static func extract(from image: CGImage) throws -> Self {
        try Task.checkCancellation()
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = VNGenerateImageFeaturePrintRequestRevision2
        request.imageCropAndScaleOption = .scaleFill
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        try Task.checkCancellation()
        guard let observation = request.results?.first, observation.elementType == .float,
              observation.elementCount == dimension,
              observation.data.count == dimension * MemoryLayout<Float>.size else {
            throw CullingSceneError.invalidDescriptor
        }
        // Data does not promise Float alignment.
        let values = observation.data.withUnsafeBytes { bytes in
            (0..<dimension).map { bytes.loadUnaligned(fromByteOffset: $0 * MemoryLayout<Float>.size, as: Float.self) }
        }
        guard let descriptor = Self(values: values) else { throw CullingSceneError.invalidDescriptor }
        return descriptor
    }
}

enum CullingSceneError: Error { case invalidDescriptor }
