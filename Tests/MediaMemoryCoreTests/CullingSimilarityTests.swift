import Foundation
@testable import MediaMemoryCore
import XCTest

final class CullingSimilarityTests: XCTestCase {
    func testGroupsFollowNaturalFileOrderAndMembersFollowScoreRegardlessOfInputOrIDs() {
        let values = [item("z", name: "shot2", hash: 0, score: 3),
                      item("y", name: "shot3", hash: 0, score: 4),
                      item("b", name: "shot10", hash: UInt64.max, score: 4.75),
                      item("a", name: "shot11", hash: UInt64.max, score: 4.75)]
        let expected = [["y", "z"], ["b", "a"]]
        XCTAssertEqual(CullingSimilarity.groups(in: values), expected)
        XCTAssertEqual(CullingSimilarity.groups(in: Array(values.reversed())), expected)
        XCTAssertEqual(CullingSimilarity.groups(in: [values[2], values[0], values[3], values[1]]), expected)
    }

    func testRescoringAndManualRatingsDoNotRenumberGroupsOrLoseTheMemberAnchor() {
        var values = [item("z", name: "shot2", hash: 0, score: 3),
                      item("y", name: "shot3", hash: 0, score: 4),
                      item("b", name: "shot10", hash: UInt64.max, score: 4.75),
                      item("a", name: "shot11", hash: UInt64.max, score: 4.75)]
        let before = CullingSimilarity.groups(in: values)
        values[0].suggestion?.analysis?.score = 5
        values[3].annotation = CullingAnnotation(grade: 5, sourceFingerprint: "v1")
        let after = CullingSimilarity.groups(in: values)
        XCTAssertEqual(after, [["z", "y"], ["b", "a"]])
        XCTAssertEqual(before.map(Set.init), after.map(Set.init))
        XCTAssertEqual(after.firstIndex { $0.contains("y") }, 0)
    }

    func testWeakSimilarityChainDoesNotMergeDistinctScenes() {
        let values = [item("a", name: "01", hash: 0), item("b", name: "02", hash: 63),
                      item("c", name: "03", hash: 4095), item("d", name: "04", hash: 4095)]
        XCTAssertEqual(CullingSimilarity.groups(in: values), [["a", "b"], ["c", "d"]])
    }

    func testUnavailableOriginalRetainsEvidenceButStaleFlatAndDifferentAspectDoNotGroup() {
        let a = item("a", name: "01", hash: 0)
        var b = item("b", name: "02", hash: 0); b.isAvailable = false
        var stale = item("stale", name: "03", hash: 0); stale.asset.fingerprint = "v2"
        var flat = item("flat", name: "04", hash: 0); flat.suggestion?.analysis?.luminanceVariance = 0
        var portrait = item("portrait", name: "05", hash: 0); portrait.asset.pixelWidth = 1000; portrait.asset.pixelHeight = 1500
        var video = item("video", name: "06", hash: 0); video.asset.mediaKind = .video
        XCTAssertEqual(CullingSimilarity.groups(in: [a, b, stale, flat, portrait, video]), [["a", "b"]])
    }

    func testOldHundredPointReportDoesNotOutrankAValidMean() {
        let current = item("current", name: "02", hash: 0, score: 4)
        var legacy = item("legacy", name: "01", hash: 0, score: 100)
        legacy.suggestion?.analysis?.scoringVersion = nil
        XCTAssertEqual(CullingSimilarity.groups(in: [legacy, current]), [["current", "legacy"]])
    }

    func testGroupAnchorViewIsBackwardCompatibleAndRoundTrips() throws {
        var view = CullingViewState()
        view.filter = "groups"; view.presentationMode = "compare"
        view.similarityAnchorID = "a"; view.selectedAssetID = "b"; view.comparisonAssetID = "a"
        let encoded = try JSONEncoder().encode(view)
        XCTAssertEqual(try JSONDecoder().decode(CullingViewState.self, from: encoded), view)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "similarityAnchorID")
        let decoded = try JSONDecoder().decode(CullingViewState.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(decoded.similarityAnchorID)
        XCTAssertEqual(decoded.comparisonAssetID, "a")
    }

    private func item(_ id: String, name: String, hash: UInt64, score: Double = 3) -> CullingItem {
        let asset = MediaAssetRecord(id: id, rootID: "root", relativePath: "\(name).jpg", standardizedPath: "/shoot/\(name).jpg",
            fileSize: 100, modificationDate: Date(timeIntervalSince1970: 1), durationMS: 0,
            videoTrackCount: 0, audioTrackCount: 0, isPlayable: true, fingerprint: "v1",
            status: .ready, errorMessage: nil, firstSeenAt: Date(timeIntervalSince1970: 1), lastSeenAt: Date(timeIntervalSince1970: 1),
            mediaKind: .image, pixelWidth: 1500, pixelHeight: 1000)
        let report = CullingAutoReport(score: score, confidence: 0.9, issues: [], strengths: [], ranges: [],
            reviewRecommended: false, coverage: "fixture", engineVersion: "test", perceptualHash: hash, luminanceVariance: 20, scoringVersion: CullingScoring.version)
        return CullingItem(asset: CullingAssetSnapshot(asset), annotation: CullingAnnotation(), review: CullingReview(),
            suggestion: CullingSuggestion(sourceFingerprint: "v1", grade: 3, reason: "fixture", method: "test", analysis: report), isAvailable: true)
    }
}
