import Foundation
@testable import MediaMemoryCore
import XCTest

final class CullingDimensionParsingTests: XCTestCase {
    func testNativePhotoCalibrationUsesRecordedEvidenceAndDoesNotAffectVideo() throws {
        let text = try reply(dimensions: [7, 7, 7, 7, 7])
        for kind in [MediaKind.image, .video] {
            var supplied = evidence(kind: kind)
            supplied.aestheticScore = 1
            let value = try CullingAutoAnalyzer.parse(text, asset: asset(kind: kind), evidence: supplied,
                                                      modelID: "synthetic", requireDimensions: true)
            XCTAssertEqual(value.analysis?.score, kind == .image ? 3.88 : 3.5)
            XCTAssertEqual(value.grade, 4)
            XCTAssertEqual(value.analysis?.photoCalibration?.visionScore, kind == .image ? 1 : nil)
        }
        var low = evidence(); low.aestheticScore = -1
        let value = try CullingAutoAnalyzer.parse(text, asset: asset(), evidence: low, modelID: "synthetic", requireDimensions: true)
        XCTAssertEqual(value.grade, 3, "A low aesthetic signal cannot create a deletion candidate")
    }

    func testDimensionsOverrideConflictingLegacyScoresAndGradesForPhotosAndVideo() throws {
        for kind in [MediaKind.image, .video] {
            let strong = try parse(reply(dimensions: [6, 8, 8, 10, 8], grade: 1, score: 5), kind: kind)
            XCTAssertEqual(strong.grade, 4)
            XCTAssertEqual(strong.analysis?.score, kind == .image ? 3.67 : 4)
            XCTAssertEqual(strong.analysis?.dimensionScores, kind == .image ? [3, 4, 4] : [3, 4, 4, 5, 4])
            let ordinary = try parse(reply(dimensions: [6, 6, 6, 6, 6], grade: 5, score: 99), kind: kind)
            XCTAssertEqual(ordinary.grade, 3)
            XCTAssertEqual(ordinary.analysis?.score, 3)
        }
    }

    func testRequiredDimensionsRejectMissingValuesWhileLegacyParsingRemainsCompatible() throws {
        let legacy = try reply(dimensions: nil, grade: 4, score: 63)
        XCTAssertThrowsError(try parse(legacy))
        let restored = try CullingAutoAnalyzer.parse(legacy, asset: asset(), evidence: evidence(),
                                                     modelID: "synthetic-model", requireDimensions: false)
        XCTAssertEqual(restored.grade, 4)
        XCTAssertEqual(restored.analysis?.score, 63)
        XCTAssertNil(restored.analysis?.dimensionScores)
        XCTAssertNil(restored.analysis?.assessmentMode)
    }

    func testInvalidDimensionsIncludingBooleanNumbersAreRejected() throws {
        let invalid: [Any] = [NSNull(), [], [6, 6, 6, 6], [6, 6, 6, 6, 6, 6],
            [-1, 6, 6, 6, 6], [11, 6, 6, 6, 6], [5.5, 6, 6, 6, 6],
            [true, 6, 6, 6, 6], ["6", 6, 6, 6, 6]]
        for dimensions in invalid {
            XCTAssertThrowsError(try parse(reply(dimensions: dimensions)))
        }
    }

    func testDimensionObjectUsesExactNamedKeysAndRejectsMissingExtraOrBooleanValues() throws {
        let dimensions: [String: Any] = ["E": 5, "T": 2, "L": 7, "C": 6, "M": 6]
        let result = try parse(reply(dimensions: dimensions))
        XCTAssertEqual(result.analysis?.dimensionScores, [1, 3.5, 2.5])
        XCTAssertEqual(result.analysis?.score, 2.33)
        XCTAssertEqual(result.grade, 2)
        let array = try parse(reply(dimensions: [2, 6, 7, 6, 5]))
        XCTAssertEqual(result.analysis, array.analysis)

        var missing = dimensions; missing.removeValue(forKey: "E")
        var extra = dimensions; extra["Q"] = 8
        var boolean = dimensions; boolean["T"] = true
        for invalid in [missing, extra, boolean] {
            XCTAssertThrowsError(try parse(reply(dimensions: invalid)))
        }
    }

    func testAssessmentModeDescribesTheActualEvidence() throws {
        let text = try reply(dimensions: [7, 7, 7, 7, 7])
        let native = try parse(text)
        XCTAssertEqual(native.analysis?.assessmentMode, "native")
        XCTAssertEqual(native.analysis?.dimensionScores, [3.5, 3.5, 3.5])
        XCTAssertEqual(native.analysis?.score, 3.5)
        XCTAssertEqual(native.grade, 4)
        let overview = try parse(text, native: false)
        XCTAssertEqual(overview.analysis?.assessmentMode, "overview")
        XCTAssertEqual(overview.analysis?.reviewRecommended, true)
        let video = try parse(text, kind: .video)
        XCTAssertEqual(video.analysis?.assessmentMode, "video")
        XCTAssertEqual(video.analysis?.reviewRecommended, true)
    }

    func testLowDimensionsNeverGenerateXAndExplicitXStillNeedsSevereNativeEvidence() throws {
        let low = try parse(reply(dimensions: [0, 0, 0, 0, 0], grade: 5, score: 100))
        XCTAssertEqual(low.grade, 1)
        XCTAssertEqual(low.analysis?.score, 0)
        let rejected = try reply(dimensions: [2, 2, 2, 2, 2], grade: -1, score: 0, issues: [severeIssue()])
        let valid = try parse(rejected)
        XCTAssertEqual(valid.grade, -1)
        XCTAssertEqual(valid.analysis?.score, 1)
        XCTAssertEqual(valid.analysis?.assessmentMode, "native")
        XCTAssertThrowsError(try parse(rejected, native: false))
        XCTAssertThrowsError(try parse(reply(dimensions: [2, 2, 2, 2, 2], grade: -1)))
        XCTAssertThrowsError(try parse(reply(dimensions: [2, 2, 2, 2, 2], grade: -1, issues: [severeIssue(confidence: 0.84)])))
        XCTAssertThrowsError(try parse(reply(dimensions: [2, 2, 2, 2, 2], grade: -1,
                                             issues: [severeIssue(time: 0)]), kind: .video))
    }

    private func parse(_ text: String, kind: MediaKind = .image, native: Bool = true) throws -> CullingSuggestion {
        try CullingAutoAnalyzer.parse(text, asset: asset(kind: kind), evidence: evidence(kind: kind, native: native),
                                     modelID: "synthetic-model", requireDimensions: true)
    }

    private func reply(dimensions: Any?, grade: Int = 3, score: Int = 60,
                       issues: [[String: Any]] = []) throws -> String {
        var object: [String: Any] = ["grade": grade, "score": score, "confidence": 0.96,
            "reason": "侧光分离人物与背景，动作瞬间清楚。", "issues": issues,
            "strengths": ["侧光塑形明确", "人物动作有节奏"], "ranges": [], "reviewRecommended": false]
        if let dimensions { object["r"] = dimensions }
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func severeIssue(confidence: Double = 0.96, time: Int64? = nil) -> [String: Any] {
        ["code": "severe_subject_focus", "title": "主体严重失焦", "detail": "主体面部和服装边缘均失去可辨细节。",
         "severity": "severe", "confidence": confidence, "timeMS": time.map { $0 as Any } ?? NSNull(), "region": NSNull()]
    }

    private func asset(kind: MediaKind = .image) -> MediaAssetRecord {
        MediaAssetRecord(id: "synthetic", rootID: "root", relativePath: "synthetic.jpg", standardizedPath: "/synthetic.jpg",
            fileSize: 4, modificationDate: Date(timeIntervalSince1970: 1), durationMS: kind == .video ? 1_000 : 0,
            videoTrackCount: kind == .video ? 1 : 0, audioTrackCount: kind == .video ? 1 : 0,
            isPlayable: true, fingerprint: "synthetic-source", status: .ready, errorMessage: nil,
            firstSeenAt: Date(timeIntervalSince1970: 1), lastSeenAt: Date(timeIntervalSince1970: 1), mediaKind: kind)
    }

    private func evidence(kind: MediaKind = .image, native: Bool = true) -> CullingAutoAnalyzer.Evidence {
        let metrics = CullingImageMetrics(measuredWidth: 512, measuredHeight: 384, meanLuminance: 0.5,
            shadowFraction: 0.1, highlightFraction: 0.1, laplacianVariance: 102, edgeDensity: 0.2)
        let times: [Int64?] = kind == .video ? [0, 600] : [nil]
        let images = times.map { CullingAutoAnalyzer.EvidenceImage(jpeg: Data([0xff, 0xd8, 0xff, 0xd9]),
            label: "合成证据", timeMS: $0, region: nil, sourcePixelDetail: native && kind == .image, metrics: metrics) }
        return CullingAutoAnalyzer.Evidence(images: images, facts: "合成测试", coverage: "合成测试",
            nativeDetails: native && kind == .image, perceptualHash: nil, luminanceVariance: nil)
    }
}
