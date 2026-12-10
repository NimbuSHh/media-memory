import CryptoKit
import Foundation

/// Capture time is an interval, not a Date interpreted in the machine's current zone.
/// A seconds-only EXIF value covers [lowerBound, lowerBound + 1).
public struct CullingCaptureTime: Codable, Equatable, Sendable {
    public var rawLocalTime: String
    public var rawOffset: String?
    public var subsecondDigits: String?
    public var lowerBound: TimeInterval
    public var precision: TimeInterval
    public var clockDomain: String

    public init(rawLocalTime: String = "", rawOffset: String? = nil, subsecondDigits: String? = nil,
                lowerBound: TimeInterval, precision: TimeInterval = 1,
                clockDomain: String = "local-wall") {
        self.rawLocalTime = rawLocalTime; self.rawOffset = rawOffset
        self.subsecondDigits = subsecondDigits; self.lowerBound = lowerBound
        self.precision = precision; self.clockDomain = clockDomain
    }

    public var isReliable: Bool {
        lowerBound.isFinite && precision.isFinite && precision >= 0 && precision <= 1
            && ["local-wall", "absolute"].contains(clockDomain)
    }
    public var upperBound: TimeInterval { lowerBound + precision }

    public static func parse(localTime: String?, subsecond: String? = nil,
                             offset: String? = nil) -> CullingCaptureTime? {
        guard let text = localTime, text.count == 19 else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        formatter.isLenient = false
        guard let date = formatter.date(from: text), formatter.string(from: date) == text else { return nil }
        var seconds = date.timeIntervalSince1970
        var domain = "local-wall"
        var actualOffset: String?
        if let raw = offset {
            guard raw.count == 6, raw.first == "+" || raw.first == "-" else { return nil }
            let parts = raw.dropFirst().split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, parts.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isASCIIDigit) }),
                  let hours = Int(parts[0]), let minutes = Int(parts[1]),
                  hours <= 14, minutes < 60, hours < 14 || minutes == 0 else { return nil }
            let sign = raw.first == "-" ? -1 : 1
            seconds -= Double(sign * (hours * 3_600 + minutes * 60))
            domain = "absolute"; actualOffset = raw
        }
        var digits: String?
        var precision = 1.0
        if let raw = subsecond, !raw.isEmpty {
            // Preserve the available decimal precision. More than six digits cannot
            // reliably survive Date/Double arithmetic at modern epoch magnitudes.
            guard raw.allSatisfy(\.isASCIIDigit), raw.count <= 12 else { return nil }
            let used = String(raw.prefix(6))
            guard let fraction = Double("0." + used) else { return nil }
            seconds += fraction; precision = pow(10, -Double(used.count)); digits = raw
        }
        return CullingCaptureTime(rawLocalTime: text, rawOffset: actualOffset, subsecondDigits: digits,
                                  lowerBound: seconds, precision: precision, clockDomain: domain)
    }

    public func interval(to next: CullingCaptureTime) -> (lower: Double, upper: Double)? {
        guard isReliable, next.isReliable, clockDomain == next.clockDomain,
              next.upperBound >= lowerBound else { return nil }
        return (max(0, next.lowerBound - upperBound), max(0, next.upperBound - lowerBound))
    }
}

private extension Character {
    var isASCIIDigit: Bool { unicodeScalars.count == 1 && ("0"..."9").contains(self) }
}

public enum CullingGroupingFeatureState: String, Codable, Sendable {
    case ready, metadataOnly, failed
}

public struct CullingGroupingFeature: Codable, Equatable, Sendable {
    public static let currentVersion = "grouping-feature-v2"
    public static let legacyVersion = "grouping-feature-v1"
    public static let currentRenderingVersion = "grouping-overview-1600-v1"
    public var assetID: String
    public var sourceFingerprint: String
    public var featureVersion: String
    public var renderingVersion: String
    public var captureTime: CullingCaptureTime?
    public var cameraSerial: String?
    public var displayWidth: Int
    public var displayHeight: Int
    public var perceptualHash: UInt64?
    public var normalizedLuminanceVariance: Double?
    public var state: CullingGroupingFeatureState
    public var errorMessage: String?
    public var sceneDescriptor: CullingSceneDescriptor?
    public var sceneFailure: String?

    public init(assetID: String, sourceFingerprint: String,
                featureVersion: String = CullingGroupingFeature.currentVersion,
                renderingVersion: String = CullingGroupingFeature.currentRenderingVersion,
                captureTime: CullingCaptureTime? = nil, cameraSerial: String? = nil,
                displayWidth: Int, displayHeight: Int, perceptualHash: UInt64? = nil,
                normalizedLuminanceVariance: Double? = nil,
                state: CullingGroupingFeatureState = .ready, errorMessage: String? = nil,
                sceneDescriptor: CullingSceneDescriptor? = nil, sceneFailure: String? = nil) {
        self.assetID = assetID; self.sourceFingerprint = sourceFingerprint
        self.featureVersion = featureVersion; self.renderingVersion = renderingVersion
        self.captureTime = captureTime; self.cameraSerial = cameraSerial
        self.displayWidth = displayWidth; self.displayHeight = displayHeight
        self.perceptualHash = perceptualHash; self.normalizedLuminanceVariance = normalizedLuminanceVariance
        self.state = state; self.errorMessage = errorMessage
        self.sceneDescriptor = sceneDescriptor; self.sceneFailure = sceneFailure
    }

    public static func failed(asset: CullingAssetSnapshot, message: String) -> CullingGroupingFeature {
        CullingGroupingFeature(assetID: asset.id, sourceFingerprint: asset.fingerprint,
            displayWidth: asset.pixelWidth, displayHeight: asset.pixelHeight, state: .failed,
            errorMessage: String(message.prefix(512)))
    }
}

public struct CullingFixedPartition: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    /// Asset ID -> the source version the user actually partitioned.
    public var members: [String: String]

    public init(id: String = UUID().uuidString, members: [String: String]) {
        self.id = id; self.members = members
    }
}

public struct CullingPhotoGroup: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var memberIDs: [String]
    public var revision: Int64
    public var isFixed: Bool
    public var wideCandidateIDs: [String]
    public var sourceFingerprints: [String: String]
    public var signature: String
    /// Optional for schema-2 compatibility with snapshots written before scene grouping.
    public var sceneFeatureBased: Bool?

    public init(id: String, memberIDs: [String], revision: Int64 = 1, isFixed: Bool = false,
                wideCandidateIDs: [String] = [], sourceFingerprints: [String: String] = [:],
                signature: String = "", sceneFeatureBased: Bool? = nil) {
        self.id = id; self.memberIDs = memberIDs; self.revision = revision; self.isFixed = isFixed
        self.wideCandidateIDs = wideCandidateIDs; self.sourceFingerprints = sourceFingerprints
        self.signature = signature
        self.sceneFeatureBased = sceneFeatureBased
    }
}

public enum CullingGroupingScopeKind: String, Codable, Sendable {
    case group, burst, manual, sceneWindow
}

public struct CullingGroupingScope: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var memberIDs: [String]
    public var sourceFingerprints: [String: String]
    public var revision: String
    public var kind: CullingGroupingScopeKind
    public var constraintRevision: String

    public init(id: String, memberIDs: [String], sourceFingerprints: [String: String],
                revision: String, kind: CullingGroupingScopeKind, constraintRevision: String = "") {
        self.id = id; self.memberIDs = memberIDs; self.sourceFingerprints = sourceFingerprints
        self.revision = revision; self.kind = kind; self.constraintRevision = constraintRevision
    }

    public var isAutomaticallyComparable: Bool { kind == .burst && (7...60).contains(memberIDs.count) }
    public var requiresManualWindow: Bool { memberIDs.count > 60 }
}

public struct CullingGroupingSnapshot: Codable, Equatable, Sendable {
    public var groups: [CullingPhotoGroup]
    public var burstScopes: [CullingGroupingScope]
    public var orderedAssetIDs: [String]
    public var constraintRevision: String
    public var staleFixedMemberIDs: [String]

    public init(groups: [CullingPhotoGroup] = [], burstScopes: [CullingGroupingScope] = [],
                orderedAssetIDs: [String] = [], constraintRevision: String = "",
                staleFixedMemberIDs: [String] = []) {
        self.groups = groups; self.burstScopes = burstScopes
        self.orderedAssetIDs = orderedAssetIDs; self.constraintRevision = constraintRevision
        self.staleFixedMemberIDs = staleFixedMemberIDs
    }
}

public enum CullingGroupingError: Error, LocalizedError, Equatable, Sendable {
    case invalidManualRange, invalidPartition
    public var errorDescription: String? {
        switch self {
        case .invalidManualRange: "请选择 2–60 张不同的照片进行比较。"
        case .invalidPartition: "分组成员已变化，请重新查看完整范围后再拆组。"
        }
    }
}

enum CullingGroupingDigest {
    static func of<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return "invalid-grouping-input" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
