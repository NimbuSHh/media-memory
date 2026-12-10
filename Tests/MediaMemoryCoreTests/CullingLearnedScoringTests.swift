import CryptoKit
import Foundation
@testable import MediaMemoryCore
import XCTest

final class CullingLearnedScoringTests: XCTestCase {
    func testNewReportKeepsExplanationsAndVersionedMeaning() throws {
        let base = try baseline()
        let prediction = CullingLearnedAesthetic(modelVersion: CullingLearnedScoring.modelVersion, predictedMean: 0.8)
        let next = try CullingAutoAnalyzer.applyingLearnedAesthetic(base, learned: prediction)
        XCTAssertEqual(next.analysis?.dimensionScores, base.analysis?.dimensionScores)
        XCTAssertEqual(next.analysis?.strengths, base.analysis?.strengths)
        XCTAssertEqual(next.analysis?.photoCalibration, base.analysis?.photoCalibration)
        XCTAssertEqual(next.analysis?.overallScore, base.analysis?.overallScore)
        XCTAssertEqual(next.reason, base.reason)
        XCTAssertEqual(next.analysis?.scoringVersion, CullingScoring.learnedVersion)
        XCTAssertFalse(CullingScoring.isMeanVersion(next.analysis?.scoringVersion))
        XCTAssertTrue(CullingScoring.isFivePointVersion(next.analysis?.scoringVersion))
        XCTAssertNotEqual(next.analysis?.score, base.analysis?.score)
        let report = try XCTUnwrap(next.analysis)
        XCTAssertEqual(try CullingScoring.validatedScore(for: report), report.score)
        XCTAssertEqual(next.grade, try CullingScoring.grade(for: report.score))
        let roundTrip = try JSONDecoder().decode(CullingSuggestion.self, from: JSONEncoder().encode(next))
        XCTAssertEqual(roundTrip, next)
        XCTAssertEqual(CullingScoring.updatingLegacy(next), next)
        XCTAssertNil(base.analysis?.learnedAesthetic)
        XCTAssertEqual(base.analysis?.scoringVersion, CullingScoring.photoVersion)
    }
    func testUnavailableSignalUsesExplicitOldRuleInsteadOfInventedPrediction() throws {
        let base = try baseline(), next = try CullingAutoAnalyzer.applyingLearnedAesthetic(base, learned: nil)
        XCTAssertEqual(next.analysis?.score, base.analysis?.score)
        XCTAssertEqual(next.analysis?.scoringVersion, CullingScoring.photoVersion)
        XCTAssertNil(next.analysis?.learnedAesthetic)
        XCTAssertEqual(next.grade, base.grade)
        XCTAssertTrue(next.analysis?.issues.contains { $0.code == "learned_aesthetics_unavailable" } == true)
        XCTAssertTrue(next.analysis?.reviewRecommended == true)
    }
    func testVersionAndInputTamperingCannotProduceValidLearnedScore() throws {
        let base = try baseline()
        for value in [-0.1,1.1,Double.nan,Double.infinity] {
            XCTAssertThrowsError(try CullingAutoAnalyzer.applyingLearnedAesthetic(base,
                learned: .init(modelVersion: CullingLearnedScoring.modelVersion, predictedMean: value)))
        }
        XCTAssertThrowsError(try CullingAutoAnalyzer.applyingLearnedAesthetic(base, learned: .init(modelVersion: "unknown", predictedMean: 0.8)))
        let valid = try CullingAutoAnalyzer.applyingLearnedAesthetic(base,
            learned: .init(modelVersion: CullingLearnedScoring.modelVersion, predictedMean: 0.8))
        var report = valid.analysis!; report.learnedAesthetic = nil
        XCTAssertThrowsError(try CullingScoring.validatedScore(for: report))
        report = valid.analysis!; report.scoringVersion = CullingScoring.photoVersion
        XCTAssertThrowsError(try CullingScoring.validatedScore(for: report))
        report = valid.analysis!; report.photoCalibration = nil
        XCTAssertThrowsError(try CullingScoring.validatedScore(for: report))
        for vector in [[], [1.0], Array(repeating: 0, count: 768), Array(repeating: Double.nan, count: 768)] {
            XCTAssertThrowsError(try CullingLearnedScoring.predict(vector: vector))
        }
    }
    func testHigherLearnedQualityCannotLowerTotalOrOverrideDeletionEvidence() throws {
        let base = try baseline()
        let values = try [0.0,0.25,0.5,0.75,1].map {
            try CullingAutoAnalyzer.applyingLearnedAesthetic(base, learned: .init(modelVersion: CullingLearnedScoring.modelVersion, predictedMean: $0)).analysis!.score
        }
        XCTAssertEqual(values, values.sorted()); XCTAssertGreaterThan(values.last!, values.first!)
        var deletion = base; deletion.grade = -1
        let result = try CullingAutoAnalyzer.applyingLearnedAesthetic(deletion, learned: .init(modelVersion: CullingLearnedScoring.modelVersion, predictedMean: 1))
        XCTAssertEqual(result.grade, -1)
    }
    func testExplicitIndependentNumericalAndImageParity() throws {
        guard let path = ProcessInfo.processInfo.environment["MEDIA_MEMORY_LEARNED_PARITY"] else { throw XCTSkip("Explicit development parity fixtures required") }
        struct Fixtures: Decodable {
            var rows: [Row]
            struct Row: Decodable {
                let id: String; let path: String; let sha256: String; let vector: [Double]
                let dimensions: [Double]; let visionScore: Double; let predictedMean: Double; let score: Double; let verifyImage: Bool
            }
        }
        let fixtures = try JSONDecoder().decode(Fixtures.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        XCTAssertEqual(fixtures.rows.count,440)
        XCTAssertEqual(fixtures.rows.filter(\.verifyImage).count,8)
        for r in fixtures.rows {
            let predicted = try CullingLearnedScoring.predict(vector: r.vector)
            XCTAssertEqual(predicted.predictedMean,r.predictedMean,accuracy: 1e-10,r.id)
            XCTAssertEqual(try CullingLearnedScoring.score(dimensions:r.dimensions,visionScore:r.visionScore,learned:predicted),r.score,r.id)
            if r.verifyImage {
                let url=URL(fileURLWithPath:r.path)
                let hash=SHA256.hash(data:try Data(contentsOf:url)).map { String(format:"%02x",$0) }.joined()
                XCTAssertEqual(hash,r.sha256)
                let actual=try CullingLearnedScoring.predict(url:url)
                XCTAssertEqual(actual.predictedMean,r.predictedMean,accuracy:1e-7,r.id)
            }
        }
    }
    func testExplicitRAWImageProducesLearnedPrediction() throws {
        guard let path = ProcessInfo.processInfo.environment["MEDIA_MEMORY_LEARNED_RAW_FIXTURE"] else {
            throw XCTSkip("Explicit local RAW fixture required")
        }
        let url = URL(fileURLWithPath: path)
        XCTAssertEqual(url.pathExtension.lowercased(), "arw", "Use a Sony ARW that requires its file-type hint")
        let prediction = try CullingLearnedScoring.predict(url: url)
        XCTAssertEqual(prediction.modelVersion, CullingLearnedScoring.modelVersion)
        XCTAssertTrue(prediction.predictedMean.isFinite)
        XCTAssertTrue((0...1).contains(prediction.predictedMean))
    }
    private func baseline() throws -> CullingSuggestion {
        let d=[3.5,4.0,3.0], calibration=CullingPhotoCalibration(visionScore:0.5)
        let overall=try CullingScoring.overallScore(from:calibration)
        let score=try CullingScoring.score(for:d,overallScore:overall,scoringVersion:CullingScoring.photoVersion)
        return CullingSuggestion(sourceFingerprint:"fixture",grade:try CullingScoring.grade(for:score),reason:"自然场景",method:"test",
            analysis:CullingAutoReport(score:score,confidence:0.7,issues:[],strengths:["自然"],ranges:[],reviewRecommended:false,
                coverage:"overview",engineVersion:CullingAutoAnalyzer.engineVersion,dimensionScores:d,assessmentMode:"overview",
                photoCalibration:calibration,overallScore:overall,scoringVersion:CullingScoring.photoVersion))
    }
}
