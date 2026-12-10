import Foundation
@testable import MediaMemoryCore
import XCTest

/// Isolates the scoring formula from model variability using saved suggestions.
/// No model, image processing, configuration changes or production store access.
final class CullingFormulaReplayTests: XCTestCase {
    func testExplicitFormulaReplay() throws {
        guard let path = ProcessInfo.processInfo.environment["MEDIA_MEMORY_CULLING_FORMULA_REPLAY"] else {
            throw XCTSkip("Explicit formula replay manifest required")
        }
        struct Manifest: Decodable {
            let scoringSourceSHA256: String
            let runs: [Run]
            struct Run: Decodable { let source: String; let destination: String }
        }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        for run in manifest.runs {
            let source = try Data(contentsOf: URL(fileURLWithPath: run.source))
            var output = try XCTUnwrap(JSONSerialization.jsonObject(with: source) as? [String: Any])
            XCTAssertNotNil(output["finishedAt"])
            var rows = try XCTUnwrap(output["rows"] as? [[String: Any]])
            for index in rows.indices {
                XCTAssertNil(rows[index]["failure"])
                for stage in ["overview", "final"] {
                    let object = try XCTUnwrap(rows[index][stage])
                    let original = try JSONDecoder().decode(CullingSuggestion.self,
                        from: JSONSerialization.data(withJSONObject: object))
                    let updated = CullingScoring.updatingLegacy(original)
                    let report = try XCTUnwrap(updated.analysis)
                    XCTAssertEqual(report.scoringVersion, CullingScoring.version)
                    XCTAssertEqual(report.dimensionScores, original.analysis?.dimensionScores)
                    XCTAssertEqual(report.photoCalibration, original.analysis?.photoCalibration)
                    XCTAssertEqual(report.score, try CullingScoring.validatedScore(for: report))
                    if stage == "final" {
                        XCTAssertFalse(report.issues.contains { $0.code == "detail_review_pending" })
                    }
                    rows[index][stage] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(updated))
                }
                rows[index].removeValue(forKey: "detailSeconds")
            }
            output["rows"] = rows
            output["sourceCodeSHA256"] = output["codeSHA256"]
            output["codeSHA256"] = manifest.scoringSourceSHA256
            output["scoringVersion"] = CullingScoring.version
            output["evaluationMode"] = "fixed-input-production-formula-replay"
            output["sourcePredictions"] = run.source
            output.removeValue(forKey: "overviewSeconds")
            output.removeValue(forKey: "startedAt")
            output.removeValue(forKey: "finishedAt")
            output["finishedAt"] = Date().timeIntervalSinceReferenceDate
            let destination = URL(fileURLWithPath: run.destination)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys])
                .write(to: destination, options: .withoutOverwriting)
            print("Formula replay: \(rows.count) images -> \(run.destination)")
        }
    }
}
