import Foundation
@testable import MediaMemoryCore
import XCTest

final class TLEContractTests: XCTestCase {
    func testOnlyDeclaredVisibleDimensionsEnterMean() throws {
        let path = "/synthetic/test.jpg"
        let asset = MediaAssetRecord(id: "test", rootID: "synthetic", relativePath: "test.jpg", standardizedPath: path,
            fileSize: 4, modificationDate: Date(timeIntervalSince1970: 1), durationMS: 0,
            videoTrackCount: 0, audioTrackCount: 0, isPlayable: true, fingerprint: "source", status: .ready,
            errorMessage: nil, firstSeenAt: Date(timeIntervalSince1970: 1), lastSeenAt: Date(timeIntervalSince1970: 1),
            mediaKind: .image, pixelWidth: 800, pixelHeight: 600)
        let evidence = CullingAutoAnalyzer.BatchEvidence(input: .init(asset: asset, url: URL(fileURLWithPath: path)),
            jpeg: Data([1]), hash: nil, variance: nil, coverage: "synthetic", aestheticScore: 0.75)
        let text = #"{"items":[{"i":0,"p":"主体自然","n":"","r":[7,8,9,4,6],"q":false}]}"#
        let result = try CullingAutoAnalyzer.parsePhotoBatch(text, evidence: [evidence], modelID: "synthetic")
        let report = try XCTUnwrap(result[0].suggestion?.analysis)
        XCTAssertEqual(report.dimensionScores, [3.5,4.5,3])
        XCTAssertEqual(report.overallScore, 4)
        XCTAssertEqual(report.score, 3.75)
        XCTAssertEqual(report.scoringVersion, CullingScoring.photoVersion)
        XCTAssertEqual(try CullingScoring.validatedScore(for: report), 3.75)
        let changed = text.replacingOccurrences(of: "[7,8,9,4,6]", with: "[7,0,9,10,6]")
        XCTAssertEqual(try CullingAutoAnalyzer.parsePhotoBatch(changed, evidence: [evidence], modelID: "synthetic")[0].suggestion?.analysis?.score, 3.75)
        for invalid in ["[7,8,9,6]", "[7,8,11,4,6]", "[true,8,9,4,6]"] {
            XCTAssertNotNil(try CullingAutoAnalyzer.parsePhotoBatch(text.replacingOccurrences(of: "[7,8,9,4,6]", with: invalid), evidence: [evidence], modelID: "synthetic")[0].failure)
        }
    }
    func testMeanHasStableRoundingAndHistoricalMeaning() throws {
        XCTAssertEqual(try CullingScoring.score(for: [3.5,4.5,3], overallScore: 3.1, scoringVersion: CullingScoring.photoVersion), 3.53)
        XCTAssertEqual(try CullingScoring.score(for: [3.5,4.5,3], scoringVersion: CullingScoring.photoVersion), 3.67)
        XCTAssertEqual(try CullingScoring.score(for: [4,4,4.5,4,4.5], overallScore: 4.2), 4.2)
        XCTAssertThrowsError(try CullingScoring.score(for: [3.5,4.5,3]))
        XCTAssertThrowsError(try CullingScoring.score(for: [4,4,4,4,4], scoringVersion: CullingScoring.photoVersion))
    }
}
