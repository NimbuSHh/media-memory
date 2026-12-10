import Foundation
@testable import MediaMemoryCore
import XCTest

final class CullingScoringTests: XCTestCase {
    func testReportedExamplesAreNowExactlyTheVisibleMeans() throws {
        let firstOverall = try CullingScoring.overallScore(from: .init(visionScore: 0.89208984375))
        let secondOverall = try CullingScoring.overallScore(from: .init(visionScore: 0.81103515625))
        XCTAssertEqual(firstOverall, 4.6); XCTAssertEqual(secondOverall, 4.2)
        let first = try CullingScoring.breakdown(for: [4, 4, 4, 4, 4], overallScore: firstOverall)
        let second = try CullingScoring.breakdown(for: [4, 4, 4.5, 4, 4.5], overallScore: secondOverall)
        XCTAssertEqual(first.values, [4, 4, 4, 4, 4, 4.6])
        XCTAssertEqual(first.score, 4.10); XCTAssertEqual(second.score, 4.20)
        XCTAssertEqual(try CullingScoring.grade(for: first.score), 4)
        XCTAssertEqual(try CullingScoring.grade(for: second.score), 4)
    }

    func testMissingAndZeroAreDifferentAndThereAreNoHiddenWeights() throws {
        let missing = try CullingScoring.breakdown(for: [4, 4, 4, 4, 4])
        let zero = try CullingScoring.breakdown(for: [4, 4, 4, 4, 4], overallScore: 0)
        XCTAssertEqual(missing.values.count, 5); XCTAssertEqual(missing.score, 4)
        XCTAssertEqual(zero.values.count, 6); XCTAssertEqual(zero.score, 3.33)
        XCTAssertNil(try CullingScoring.overallScore(from: nil))
        for i in 0..<5 {
            var dimensions = [2.0, 2, 2, 2, 2]; dimensions[i] = 5
            XCTAssertEqual(try CullingScoring.score(for: dimensions), 2.6)
            XCTAssertEqual(try CullingScoring.score(for: dimensions, overallScore: 2), 2.5)
        }
        XCTAssertEqual(try CullingScoring.score(for: [2, 2, 2, 2, 2], overallScore: 5), 2.5)
    }

    func testOnlyMeanRoundingControlsBothDisplayedScoreAndStars() throws {
        XCTAssertEqual(try CullingScoring.score(for: [3.5, 3.5, 3.5, 3.5, 3.5], overallScore: 3.4), 3.48)
        XCTAssertEqual(try CullingScoring.grade(for: 3.48), 3)
        XCTAssertEqual(try CullingScoring.score(for: [3.5, 3.5, 3.5, 3.5, 3.5]), 3.5)
        XCTAssertEqual(try CullingScoring.grade(for: 3.5), 4)
        for (score, grade) in [(0.0,1),(1.49,1),(1.5,2),(2.49,2),(2.5,3),(3.49,3),(3.5,4),(4.49,4),(4.5,5),(5,5)] {
            XCTAssertEqual(try CullingScoring.grade(for: score), grade)
        }
        for score in [-0.01, 5.01, .nan, .infinity] { XCTAssertThrowsError(try CullingScoring.grade(for: score)) }
    }

    func testIncreasingAnyVisibleInputCannotLowerMean() throws {
        for overall in [0.0, 2.5, 5] {
            let initial = try CullingScoring.score(for: [3, 3, 3, 3, 3], overallScore: overall)
            for index in 0..<5 {
                var d = [3.0, 3, 3, 3, 3]; d[index] = 4
                XCTAssertGreaterThan(try CullingScoring.score(for: d, overallScore: overall), initial)
            }
        }
        let values = try [0.0, 2.5, 5].map { try CullingScoring.score(for: [3, 3, 3, 3, 3], overallScore: $0) }
        XCTAssertEqual(values, values.sorted())
    }

    func testInvalidInputsCannotProduceMeans() {
        for dimensions: [Double] in [[], [3,3,3,3], [3,3,3,3,3,3], [.nan,3,3,3,3], [.infinity,3,3,3,3], [-0.5,3,3,3,3], [5.5,3,3,3,3], [3.25,3,3,3,3]] {
            XCTAssertThrowsError(try CullingScoring.score(for: dimensions))
        }
        for overall in [-0.1, 5.1, .nan, .infinity, 3.1415] {
            XCTAssertThrowsError(try CullingScoring.score(for: [3,3,3,3,3], overallScore: overall))
        }
        for raw in [-1.01, 1.01, .nan, .infinity] {
            XCTAssertThrowsError(try CullingScoring.overallScore(from: .init(visionScore: raw)))
        }
        XCTAssertThrowsError(try CullingScoring.overallScore(from: .init(visionScore: 0, version: "unknown")))
    }

    func testLegacyProjectionPreservesOriginalEvidenceAndIsIdempotent() throws {
        let original = legacy()
        let upgraded = CullingScoring.updatingLegacy(original)
        XCTAssertEqual(original.analysis?.score, 85); XCTAssertEqual(original.grade, 5)
        XCTAssertEqual(upgraded.analysis?.score, 4.1); XCTAssertEqual(upgraded.grade, 4)
        XCTAssertEqual(upgraded.analysis?.scoringVersion, CullingScoring.version)
        XCTAssertEqual(upgraded.analysis?.engineVersion, "culling-auto-v4")
        XCTAssertEqual(upgraded.analysis?.photoCalibration, original.analysis?.photoCalibration)
        XCTAssertNotEqual(upgraded.effectiveRevision, original.effectiveRevision)
        XCTAssertEqual(CullingScoring.updatingLegacy(upgraded), upgraded)
        XCTAssertEqual(CullingScoring.updatingLegacy(original), upgraded)
        var noSignal = original
        noSignal.analysis?.photoCalibration = nil; noSignal.analysis?.score = 80; noSignal.grade = 4
        XCTAssertEqual(CullingScoring.updatingLegacy(noSignal).analysis?.score, 4)
        XCTAssertNil(CullingScoring.updatingLegacy(noSignal).analysis?.overallScore)
        var rejected = original; rejected.grade = -1
        XCTAssertEqual(CullingScoring.updatingLegacy(rejected).grade, -1)
        var invalid = original; invalid.analysis?.score = 84
        XCTAssertEqual(CullingScoring.updatingLegacy(invalid), invalid)
    }

    func testVersionedReportRoundTripAndTamperValidation() throws {
        let report = try XCTUnwrap(CullingScoring.updatingLegacy(legacy()).analysis)
        XCTAssertEqual(try CullingScoring.validatedScore(for: report), report.score)
        let restored = try JSONDecoder().decode(CullingAutoReport.self, from: JSONEncoder().encode(report))
        XCTAssertEqual(restored, report)
        var invalid = report; invalid.overallScore = 4.7
        XCTAssertThrowsError(try CullingScoring.validatedScore(for: invalid))
        invalid = report; invalid.scoringVersion = "unknown"
        XCTAssertThrowsError(try CullingScoring.validatedScore(for: invalid))
        let old = try JSONDecoder().decode(CullingAutoReport.self, from: JSONEncoder().encode(legacy().analysis!))
        XCTAssertNil(old.scoringVersion); XCTAssertNil(old.overallScore); XCTAssertEqual(old.score, 85)
    }

    private func legacy() -> CullingSuggestion {
        CullingSuggestion(sourceFingerprint: "v1", grade: 5, reason: "主体自然", method: "local",
            analysis: CullingAutoReport(score: 85, confidence: 0.9, issues: [], strengths: [], ranges: [],
                reviewRecommended: false, coverage: "overview", engineVersion: "culling-auto-v4",
                dimensionScores: [4,4,4,4,4], assessmentMode: "overview",
                photoCalibration: .init(visionScore: 0.89208984375)), revision: "old-result")
    }
}
