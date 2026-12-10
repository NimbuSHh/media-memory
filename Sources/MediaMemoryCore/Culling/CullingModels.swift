import CryptoKit
import Foundation

/// Display-only snapshot. It deliberately contains no security-scoped bookmark.
/// Reading a source still requires a current media-library or explicitly opened culling source authorization.
public struct CullingAssetSnapshot: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var rootID: String
    public var relativePath: String
    public var standardizedPath: String
    public var fileSize: Int64
    public var modificationDate: Date
    public var durationMS: Int64
    public var videoTrackCount: Int
    public var audioTrackCount: Int
    public var isPlayable: Bool
    public var fingerprint: String
    public var status: MediaAssetStatus
    public var errorMessage: String?
    public var firstSeenAt: Date
    public var lastSeenAt: Date
    public var mediaKind: MediaKind
    public var pixelWidth: Int
    public var pixelHeight: Int

    public init(_ asset: MediaAssetRecord) {
        id = asset.id; rootID = asset.rootID; relativePath = asset.relativePath
        standardizedPath = asset.standardizedPath; fileSize = asset.fileSize
        modificationDate = asset.modificationDate; durationMS = asset.durationMS
        videoTrackCount = asset.videoTrackCount; audioTrackCount = asset.audioTrackCount
        isPlayable = asset.isPlayable; fingerprint = asset.fingerprint; status = asset.status
        errorMessage = asset.errorMessage; firstSeenAt = asset.firstSeenAt; lastSeenAt = asset.lastSeenAt
        mediaKind = asset.mediaKind; pixelWidth = asset.pixelWidth; pixelHeight = asset.pixelHeight
    }

    public var filename: String { (standardizedPath as NSString).lastPathComponent }
    public var hasTimeline: Bool { mediaKind == .video }
    public var mediaAsset: MediaAssetRecord {
        MediaAssetRecord(
            id: id, rootID: rootID, relativePath: relativePath, standardizedPath: standardizedPath,
            fileSize: fileSize, modificationDate: modificationDate, durationMS: durationMS,
            videoTrackCount: videoTrackCount, audioTrackCount: audioTrackCount, isPlayable: isPlayable,
            fingerprint: fingerprint, status: status, errorMessage: errorMessage,
            firstSeenAt: firstSeenAt, lastSeenAt: lastSeenAt, mediaKind: mediaKind,
            pixelWidth: pixelWidth, pixelHeight: pixelHeight
        )
    }
}

public enum CullingRangeUse: String, Codable, CaseIterable, Sendable {
    case visual, audio, both
}

public struct CullingRange: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var startMS: Int64
    public var endMS: Int64
    public var use: CullingRangeUse
    public var sourceFingerprint: String

    public init(id: String = UUID().uuidString, startMS: Int64, endMS: Int64,
                use: CullingRangeUse = .both, sourceFingerprint: String) {
        self.id = id; self.startMS = startMS; self.endMS = endMS
        self.use = use; self.sourceFingerprint = sourceFingerprint
    }
}

public struct CullingAnnotation: Codable, Equatable, Sendable {
    public var grade: Int?
    public var sourceBatchID: String?
    public var sourceFingerprint: String?
    public var revision: Int64
    public var rangeRevision: Int64
    public var ranges: [CullingRange]
    public var updatedAt: Date?
    public var manualGradeOverride: Bool?
    public var manualRangeOverride: Bool?
    public var manualRangeSourceFingerprint: String?

    public init(grade: Int? = nil, sourceBatchID: String? = nil, sourceFingerprint: String? = nil,
                revision: Int64 = 0, rangeRevision: Int64 = 0, ranges: [CullingRange] = [],
                updatedAt: Date? = nil, manualGradeOverride: Bool? = nil,
                manualRangeOverride: Bool? = nil, manualRangeSourceFingerprint: String? = nil) {
        self.grade = grade; self.sourceBatchID = sourceBatchID; self.sourceFingerprint = sourceFingerprint
        self.revision = revision; self.rangeRevision = rangeRevision; self.ranges = ranges; self.updatedAt = updatedAt
        self.manualGradeOverride = manualGradeOverride; self.manualRangeOverride = manualRangeOverride
        self.manualRangeSourceFingerprint = manualRangeSourceFingerprint
    }
}

public struct CullingReview: Codable, Equatable, Sendable {
    public var sourceFingerprint: String?
    public var annotationRevision: Int64?
    public var deferred: Bool
    public var revision: Int64
    public var suggestionRevision: String?

    public init(sourceFingerprint: String? = nil, annotationRevision: Int64? = nil,
                deferred: Bool = false, revision: Int64 = 0, suggestionRevision: String? = nil) {
        self.sourceFingerprint = sourceFingerprint; self.annotationRevision = annotationRevision
        self.deferred = deferred; self.revision = revision
        self.suggestionRevision = suggestionRevision
    }
}

public struct CullingIssue: Codable, Equatable, Sendable {
    public var code: String
    public var title: String
    public var detail: String
    public var severity: String
    public var confidence: Double
    public var timeMS: Int64?
    /// Normalized [x, y, width, height] within the image.
    public var region: [Double]?

    public init(code: String, title: String, detail: String, severity: String, confidence: Double,
                timeMS: Int64? = nil, region: [Double]? = nil) {
        self.code = code; self.title = title; self.detail = detail; self.severity = severity
        self.confidence = confidence; self.timeMS = timeMS; self.region = region
    }
}

/// Reproducible evidence for the photo-only calibration. This never implies
/// source quality, personal importance, or permission to delete a file.
public struct CullingPhotoCalibration: Codable, Equatable, Sendable {
    public var version: String
    public var visionScore: Double

    public init(visionScore: Double, version: String = "photo-aesthetic-blend-v1") {
        self.version = version
        self.visionScore = visionScore
    }
}

/// A model prediction of overall human aesthetics, not a recorded human vote.
public struct CullingLearnedAesthetic: Codable, Equatable, Sendable {
    public var modelVersion: String
    public var predictedMean: Double
    public init(modelVersion: String, predictedMean: Double) {
        self.modelVersion = modelVersion; self.predictedMean = predictedMean
    }
}

public struct CullingAutoReport: Codable, Equatable, Sendable {
    public var score: Double
    public var confidence: Double
    public var issues: [CullingIssue]
    public var strengths: [String]
    public var ranges: [CullingRange]
    public var reviewRecommended: Bool
    public var coverage: String
    public var engineVersion: String
    public var perceptualHash: UInt64?
    public var luminanceVariance: Double?
    /// Photo T/L/E: technical, light/color, expression; older/video: technical, composition, light, moment, expression.
    /// Each 0...5 in half steps. Mean versions add them; learned versions retain them as explanations and calibrated inputs.
    public var dimensionScores: [Double]?
    public var assessmentMode: String?
    public var photoCalibration: CullingPhotoCalibration?
    /// Visible additional subscore, 0...5 with one decimal. Nil means unavailable.
    public var overallScore: Double?
    /// Nil identifies historical 0...100 weighted reports.
    public var scoringVersion: String?
    public var learnedAesthetic: CullingLearnedAesthetic?
    public var comparableScore: Double? {
        CullingScoring.isFivePointVersion(scoringVersion) && score.isFinite && (0...5).contains(score) ? score : nil
    }

    public init(score: Double, confidence: Double, issues: [CullingIssue], strengths: [String],
                ranges: [CullingRange], reviewRecommended: Bool, coverage: String, engineVersion: String,
                perceptualHash: UInt64? = nil, luminanceVariance: Double? = nil,
                dimensionScores: [Double]? = nil, assessmentMode: String? = nil,
                photoCalibration: CullingPhotoCalibration? = nil,
                overallScore: Double? = nil, scoringVersion: String? = nil, learnedAesthetic: CullingLearnedAesthetic? = nil) {
        self.score = score; self.confidence = confidence; self.issues = issues; self.strengths = strengths
        self.ranges = ranges; self.reviewRecommended = reviewRecommended; self.coverage = coverage
        self.engineVersion = engineVersion; self.perceptualHash = perceptualHash
        self.luminanceVariance = luminanceVariance
        self.dimensionScores = dimensionScores; self.assessmentMode = assessmentMode
        self.photoCalibration = photoCalibration
        self.overallScore = overallScore; self.scoringVersion = scoringVersion
        self.learnedAesthetic = learnedAesthetic
    }
}

public struct CullingSuggestion: Codable, Equatable, Sendable {
    public var sourceFingerprint: String
    public var grade: Int?
    public var reason: String
    public var method: String
    public var createdAt: Date
    public var analysis: CullingAutoReport?
    public var revision: String?

    public init(sourceFingerprint: String, grade: Int?, reason: String, method: String,
                createdAt: Date = Date(), analysis: CullingAutoReport? = nil,
                revision: String? = UUID().uuidString) {
        self.sourceFingerprint = sourceFingerprint; self.grade = grade
        self.reason = reason; self.method = method; self.createdAt = createdAt
        self.analysis = analysis; self.revision = revision
    }

    /// Old payloads have no revision. Their content supplies a stable token until replaced.
    public var effectiveRevision: String {
        if let revision, !revision.isEmpty { return revision }
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(self) else { return "invalid-legacy-suggestion" }
        return "legacy-" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

public struct CullingRangeDraft: Codable, Equatable, Sendable {
    public var assetID: String
    public var sourceFingerprint: String
    public var start: String
    public var end: String
    public var use: CullingRangeUse

    public init(assetID: String, sourceFingerprint: String, start: String, end: String, use: CullingRangeUse) {
        self.assetID = assetID; self.sourceFingerprint = sourceFingerprint
        self.start = start; self.end = end; self.use = use
    }
}

public struct CullingAnalysisFailure: Codable, Equatable, Sendable {
    public var sourceFingerprint: String
    public var stage: String
    public var message: String
    public var suggestionRevision: String?

    public init(sourceFingerprint: String, stage: String, message: String, suggestionRevision: String? = nil) {
        self.sourceFingerprint = sourceFingerprint; self.stage = stage; self.message = message
        self.suggestionRevision = suggestionRevision
    }
}

public struct CullingViewState: Codable, Equatable, Sendable {
    public var filter: String = "all"
    public var sort: String = "name"
    public var ascending: Bool = true
    public var selectedAssetID: String?
    public var selectedAssetIDs: [String] = []
    public var scrollAnchorID: String?
    public var playbackMS: Int64 = 0
    public var rangeDraft: CullingRangeDraft?
    public var presentationMode: String?
    public var comparisonAssetID: String?
    /// Navigation only; authoritative scope, budget and evidence live in comparison tables.
    public var manualComparisonAssetIDs: [String]?
    /// A member identity keeps group navigation attached when scores reorder its members.
    public var similarityAnchorID: String?
    /// A user-requested rerun is scoped to these assets, including after restart.
    public var automaticRunIDs: [String]?
    public var automaticFailures: [String: CullingAnalysisFailure]?
    public var search: String = ""
    public var grades: [Int] = []
    public var mediaKind: MediaKind?
    public var activeAssetID: String? {
        get { selectedAssetID }
        set { selectedAssetID = newValue }
    }
    public var starFilter: Int? {
        get { grades.first }
        set { grades = newValue.map { [$0] } ?? [] }
    }
    public var mediaFilter: String {
        get { mediaKind?.rawValue ?? "all" }
        set { mediaKind = MediaKind(rawValue: newValue) }
    }
    public var query: String {
        get { search }
        set { search = newValue }
    }
    public var videoPositionMS: Int64 {
        get { playbackMS }
        set { playbackMS = newValue }
    }
    public var autoAdvance: Bool = false
    private var persistedAutomaticAnalysisPaused: Bool?
    public var automaticAnalysisPaused: Bool {
        get { persistedAutomaticAnalysisPaused ?? false }
        set { persistedAutomaticAnalysisPaused = newValue }
    }
    private var persistedAutomaticReanalysisIDs: [String]?
    public var automaticReanalysisIDs: [String] {
        get { persistedAutomaticReanalysisIDs ?? [] }
        set { persistedAutomaticReanalysisIDs = newValue }
    }
    private var persistedAutomaticDetailIDs: [String]?
    public var automaticDetailIDs: [String] {
        get { persistedAutomaticDetailIDs ?? [] }
        set { persistedAutomaticDetailIDs = newValue }
    }
    /// Increasing controller sequence prevents an older deferred view save replacing a newer one.
    public var revision: Int64 = 0

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case filter, sort, ascending, selectedAssetID, selectedAssetIDs, scrollAnchorID, playbackMS
        case rangeDraft, presentationMode, comparisonAssetID, similarityAnchorID, search, grades, mediaKind, autoAdvance, revision
        case persistedAutomaticAnalysisPaused = "automaticAnalysisPaused"
        case persistedAutomaticReanalysisIDs = "automaticReanalysisIDs"
        case persistedAutomaticDetailIDs = "automaticDetailIDs"
        case automaticRunIDs, automaticFailures, manualComparisonAssetIDs
    }
}

public enum CullingResultFreshness: Equatable, Sendable {
    case missing
    case legacy
    case reanalysisPending
    case current
}

public struct CullingItem: Equatable, Sendable, Identifiable {
    public var id: String { asset.id }
    public var asset: CullingAssetSnapshot
    public var annotation: CullingAnnotation
    public var review: CullingReview
    public var suggestion: CullingSuggestion?
    public var isAvailable: Bool

    public var isAnnotationCurrent: Bool {
        annotation.sourceFingerprint == asset.fingerprint
    }
    /// A nil legacy flag means an existing non-nil manual grade remains authoritative.
    public var hasManualGrade: Bool {
        isAnnotationCurrent && (annotation.manualGradeOverride ?? (annotation.grade != nil))
    }
    public var currentGrade: Int? {
        if hasManualGrade { return annotation.grade }
        if automaticGradeConflict { return nil }
        return isSuggestionCurrent ? suggestion?.grade : nil
    }
    public var effectiveGrade: Int? { currentGrade }
    public var isAutomaticGrade: Bool { !hasManualGrade && isSuggestionCurrent && currentGrade != nil }
    public var automaticGradeConflict: Bool {
        !hasManualGrade && isSuggestionCurrent && suggestion?.grade == -1 && hasManualRanges
            && annotation.ranges.contains { $0.sourceFingerprint == asset.fingerprint }
    }
    public var currentAutoReport: CullingAutoReport? { isSuggestionCurrent ? suggestion?.analysis : nil }
    /// Report freshness is separate from the effective (possibly manual) grade.
    /// Keeping a previous result while it is queued must not count as new work.
    public func resultFreshness(engineVersion: String, reanalysisRequested: Bool = false) -> CullingResultFreshness {
        guard let report = currentAutoReport else { return .missing }
        if ["culling-auto-v5", "culling-auto-v6", "culling-auto-v7"].contains(engineVersion), report.comparableScore == nil { return .legacy }
        if engineVersion == "culling-auto-v6",
           report.scoringVersion != (asset.mediaKind == .image ? CullingScoring.photoVersion : CullingScoring.version) { return .legacy }
        let compatibleV4 = engineVersion == "culling-auto-v5" && report.engineVersion == "culling-auto-v4"
            && report.scoringVersion == CullingScoring.version
        let compatibleJoint = engineVersion == "culling-auto-v7" && report.engineVersion == "culling-joint-v1"
            && [CullingScoring.photoVersion, CullingScoring.learnedVersion].contains(report.scoringVersion ?? "")
        guard report.engineVersion == engineVersion || compatibleV4 || compatibleJoint else { return .legacy }
        return reanalysisRequested ? .reanalysisPending : .current
    }
    public var currentSuggestionRevision: String? { isSuggestionCurrent ? suggestion?.effectiveRevision : nil }
    public var hasManualRanges: Bool {
        let fingerprint = annotation.manualRangeSourceFingerprint ?? annotation.sourceFingerprint
        let legacyOverride = annotation.rangeRevision > 0 || !annotation.ranges.isEmpty
        return fingerprint == asset.fingerprint && (annotation.manualRangeOverride ?? legacyOverride)
    }
    public var currentRanges: [CullingRange] {
        if hasManualRanges { return annotation.ranges.filter { $0.sourceFingerprint == asset.fingerprint } }
        return currentAutoReport?.ranges.filter { $0.sourceFingerprint == asset.fingerprint } ?? []
    }
    /// Availability is intentionally excluded: an unplugged volume cannot undo prior review.
    public var isReviewed: Bool {
        !review.deferred && currentGrade != nil
            && review.sourceFingerprint == asset.fingerprint
            && review.annotationRevision == annotation.revision
            && (hasManualGrade || (isAutomaticGrade && review.suggestionRevision == currentSuggestionRevision))
    }
    public var needsReview: Bool { !isReviewed }
    public var isSuggestionCurrent: Bool { suggestion?.sourceFingerprint == asset.fingerprint }
}

public struct CullingBatch: Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var purpose: String
    public var createdAt: Date
    public var updatedAt: Date
    public var view: CullingViewState
    public var items: [CullingItem]
    public var completedAt: Date?
    public var isComplete: Bool
    public var reviewedCount: Int { items.filter(\.isReviewed).count }
    public var deferredCount: Int { items.filter { $0.review.deferred }.count }
}

public struct CullingMutationTarget: Equatable, Sendable {
    public var assetID: String
    public var sourceFingerprint: String
    public var expectedAnnotationRevision: Int64
    /// Supplied only after actually opening and checking the current source.
    public var verifiedSourceFingerprint: String?
    /// Captures the automatic result the user saw for review and AI-backed range decisions.
    public var expectedSuggestionRevision: String?

    public init(assetID: String, sourceFingerprint: String, expectedAnnotationRevision: Int64,
                verifiedSourceFingerprint: String? = nil, expectedSuggestionRevision: String? = nil) {
        self.assetID = assetID; self.sourceFingerprint = sourceFingerprint
        self.expectedAnnotationRevision = expectedAnnotationRevision
        self.verifiedSourceFingerprint = verifiedSourceFingerprint
        self.expectedSuggestionRevision = expectedSuggestionRevision
    }
}

/// Only the store creates receipts. Use the receipt returned by undo as the input to redo.
public struct CullingMutationReceipt: Sendable {
    public let id: String
    public let batchID: String
    public let assetIDs: [String]
    var patches: [CullingHumanPatch]
}

struct CullingHumanPatch: Sendable {
    var assetID: String
    var sourceFingerprint: String
    var beforeAnnotation: CullingAnnotation
    var afterAnnotation: CullingAnnotation
    var beforeReview: CullingReview
    var afterReview: CullingReview
    var changesAnnotation: Bool
    var suggestionRevision: String?
}

public enum CullingStoreError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedSchemaVersion(Int64)
    case invalidDatabase
    case missingBatch(String)
    case missingAsset(String)
    case notInBatch(String)
    case sourceChanged(String)
    case sourceUnavailable(String)
    case unverifiedSource(String)
    case staleAnnotation(String)
    case staleReview(String)
    case staleSuggestion(String)
    case rangeConflict(String)
    case invalidRange
    case invalidGrade
    case invalidAutomaticSuggestion(String)
    case emptyBatch
    case duplicateTarget
    case incompleteBatch
    case staleView

    public var errorDescription: String? {
        switch self {
        case let .unsupportedSchemaVersion(v): "选片数据库版本 \(v) 不受当前应用支持。"
        case .invalidDatabase: "选片数据库结构无法识别，未修改已有数据。"
        case .missingBatch: "选片批次不存在。"
        case .missingAsset: "找不到选片素材快照。"
        case .notInBatch: "素材不属于此批次。"
        case .sourceChanged: "原片版本已变化，请重新查看后再操作。"
        case .sourceUnavailable: "原片当前不可查看，已保存的结果仍保留。"
        case .unverifiedSource: "请先查看并核对当前原片。"
        case .staleAnnotation: "人工结果已变化，请刷新后重试。"
        case .staleReview: "审阅状态已变化，不能撤销较早的操作。"
        case .staleSuggestion: "自动结果已更新，请核对当前评分与区间后重试。"
        case .rangeConflict: "存在可用区间，请核对这些区间后再标为删除候选。"
        case .invalidRange: "可用区间必须位于当前视频内，且起点早于终点。"
        case .invalidGrade: "评级必须为 1 至 5 星、删除候选或未评级。"
        case let .invalidAutomaticSuggestion(reason): "自动分析结果无效：\(reason)"
        case .emptyBatch: "请选择至少一项素材。"
        case .duplicateTarget: "同一操作包含重复素材。"
        case .incompleteBatch: "仍有未审阅或暂缓素材，进度已保留。"
        case .staleView: "已忽略过期的视图保存。"
        }
    }
}
