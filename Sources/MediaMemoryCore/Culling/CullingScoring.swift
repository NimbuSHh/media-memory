import Foundation

public enum CullingScoringError: Error, Equatable {
    case invalidDimensions
    case invalidScore
    case invalidPhotoCalibration
}

/// Every entry and the mean use the same 0...5 scale. The rounded mean is also
/// the persisted score; there is no second, hidden value used for star ratings.
public struct CullingScoreBreakdown: Equatable, Sendable {
    public let values: [Double]
    public let score: Double
    public var sum: Double { values.reduce(0, +) }
}

public enum CullingScoring {
    public static let version = "equal-mean-5-v1"
    public static let photoVersion = "equal-mean-photo-tle-v1"
    public static let learnedVersion = "learned-photo-aesthetics-v1"

    public static func isFivePointVersion(_ value: String?) -> Bool {
        isMeanVersion(value) || value == learnedVersion
    }

    public static func isMeanVersion(_ value: String?) -> Bool {
        value == version || value == photoVersion
    }

    public static func dimensionLabels(for scoringVersion: String) -> [String] {
        (scoringVersion == photoVersion || scoringVersion == learnedVersion) ? ["技术质量", "光线色彩", "表现力"]
            : ["技术质量", "构图", "光线色彩", "拍摄时机", "表现力"]
    }

    public static func score(for dimensions: [Double], overallScore: Double? = nil, scoringVersion: String = version) throws -> Double {
        try breakdown(for: dimensions, overallScore: overallScore, scoringVersion: scoringVersion).score
    }

    public static func breakdown(for dimensions: [Double], overallScore: Double? = nil, scoringVersion: String = version) throws -> CullingScoreBreakdown {
        guard isMeanVersion(scoringVersion) else { throw CullingScoringError.invalidScore }
        try validateDimensions(dimensions, count: scoringVersion == photoVersion ? 3 : 5)
        if let overallScore {
            guard overallScore.isFinite, (0...5).contains(overallScore),
                  abs(overallScore * 10 - (overallScore * 10).rounded()) < 1e-9 else {
                throw CullingScoringError.invalidScore
            }
        }
        let values = dimensions + (overallScore.map { [$0] } ?? [])
        let units = values.reduce(0) { $0 + Int(($1 * 10).rounded()) }
        let mean = (Double(units * 10) / Double(values.count)).rounded() / 100
        return CullingScoreBreakdown(values: values, score: mean)
    }

    /// Normalize the existing image signal once, when producing a visible subscore.
    /// Only this one-decimal subscore participates in the mean, never the raw signal.
    public static func overallScore(from calibration: CullingPhotoCalibration?) throws -> Double? {
        guard let calibration else { return nil }
        try validateCalibration(calibration)
        return (max(0, min(5, 1 + 4 * calibration.visionScore)) * 10).rounded() / 10
    }

    /// Stars are the displayed mean rounded to the nearest integer. A zero or
    /// low mean remains one star; deletion always requires separate evidence.
    public static func grade(for score: Double) throws -> Int {
        guard score.isFinite, (0...5).contains(score) else { throw CullingScoringError.invalidScore }
        return max(1, Int(score.rounded()))
    }

    public static func validatedScore(for report: CullingAutoReport) throws -> Double {
        guard let dimensions = report.dimensionScores else { throw CullingScoringError.invalidDimensions }
        if report.scoringVersion != learnedVersion, report.learnedAesthetic != nil {
            throw CullingScoringError.invalidPhotoCalibration
        }
        switch report.scoringVersion {
        case learnedVersion:
            try validateDimensions(dimensions, count: 3)
            guard let calibration = report.photoCalibration,
                  try overallScore(from: calibration) == report.overallScore,
                  let learned = report.learnedAesthetic else { throw CullingScoringError.invalidPhotoCalibration }
            return try CullingLearnedScoring.score(dimensions: dimensions, visionScore: calibration.visionScore, learned: learned)
        case version, photoVersion:
            guard try overallScore(from: report.photoCalibration) == report.overallScore else {
                throw CullingScoringError.invalidPhotoCalibration
            }
            return try score(for: dimensions, overallScore: report.overallScore, scoringVersion: report.scoringVersion!)
        case nil:
            guard report.overallScore == nil else { throw CullingScoringError.invalidScore }
            return Double(try legacyScore(for: dimensions, photoCalibration: report.photoCalibration))
        default: throw CullingScoringError.invalidScore
        }
    }

    public static func grade(for report: CullingAutoReport) throws -> Int {
        if isFivePointVersion(report.scoringVersion) { return try grade(for: report.score) }
        guard report.scoringVersion == nil else { throw CullingScoringError.invalidScore }
        return try legacyGrade(for: report.score)
    }

    /// Read-time projection preserves the stored report and model provenance.
    /// Repeated loads yield the same revision, exports and scores. Manual data
    /// is separate and never touched here.
    public static func updatingLegacy(_ suggestion: CullingSuggestion) -> CullingSuggestion {
        guard var report = suggestion.analysis, report.scoringVersion == nil,
              let dimensions = report.dimensionScores,
              let old = try? validatedScore(for: report), old == report.score,
              suggestion.grade == -1 || suggestion.grade == (try? legacyGrade(for: old)) else { return suggestion }
        do {
            let overall = try overallScore(from: report.photoCalibration)
            let mean = try score(for: dimensions, overallScore: overall)
            var result = suggestion
            report.overallScore = overall
            report.scoringVersion = version
            report.score = mean
            result.analysis = report
            result.grade = suggestion.grade == -1 ? -1 : try grade(for: mean)
            result.revision = version + ":" + suggestion.effectiveRevision
            return result
        } catch { return suggestion }
    }

    // Historical validation only. New reports never use this weighted scale.
    static func legacyScore(for dimensions: [Double], photoCalibration: CullingPhotoCalibration? = nil) throws -> Int {
        try validateDimensions(dimensions)
        let weighted = zip(dimensions, [20.0, 25, 20, 20, 15]).reduce(0.0) { $0 + $1.0 * $1.1 }
        let base = Int((weighted / 5).rounded())
        guard let calibration = photoCalibration else { return base }
        try validateCalibration(calibration)
        let appearance = max(0, min(100, 20 + 80 * calibration.visionScore))
        return Int(((Double(base) + appearance) / 2).rounded(.down))
    }

    static func legacyGrade(for score: Double) throws -> Int {
        guard score.isFinite, (0...100).contains(score), score == score.rounded() else { throw CullingScoringError.invalidScore }
        switch score {
        case ..<40: return 1
        case ..<60: return 2
        case ..<70: return 3
        case ..<85: return 4
        default: return 5
        }
    }

    private static func validateDimensions(_ dimensions: [Double], count: Int = 5) throws {
        guard dimensions.count == count, dimensions.allSatisfy({
            $0.isFinite && (0...5).contains($0) && $0 * 2 == ($0 * 2).rounded()
        }) else { throw CullingScoringError.invalidDimensions }
    }

    private static func validateCalibration(_ calibration: CullingPhotoCalibration) throws {
        guard calibration.version == "photo-aesthetic-blend-v1", calibration.visionScore.isFinite,
              (-1...1).contains(calibration.visionScore) else { throw CullingScoringError.invalidPhotoCalibration }
    }
}
