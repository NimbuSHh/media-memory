import Foundation
@testable import MediaMemoryCore
import XCTest

/// Reads frozen journals only. No image, live database or model access.
final class CullingEfficiencyReplayTests: XCTestCase {
    struct Fixture: Decodable { var round: String; var run: CullingComparisonRun }
    struct Result: Encodable {
        var round: String
        var runID: String
        var members: Int
        var originalRequests: Int
        var replayRequests: Int
        var candidatesUnchanged: Bool
        var originalStatus: String
        var replayStatus: String
        var reusedResponseIDs: [String]
        var omittedResponseIDs: [String]
    }

    func testFrozenRealJournalsKeepRecommendationsWithoutRepeatingFinishedSearches() throws {
        guard let path = ProcessInfo.processInfo.environment["MEDIA_MEMORY_EFFICIENCY_REPLAY"] else {
            throw XCTSkip("Explicit frozen real-photo journals required")
        }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let fixtures = try JSONDecoder().decode([Fixture].self,
            from: Data(contentsOf: root.appendingPathComponent("replay-runs.json")))
        XCTAssertFalse(fixtures.isEmpty)
        var results: [Result] = []
        for fixture in fixtures {
            let original = fixture.run
            var replay = try CullingComparisonRun(scopeID: original.scopeID, scopeRevision: original.scopeRevision,
                memberIDs: original.memberIDs, sourceFingerprints: original.sourceFingerprints,
                constraintRevision: original.constraintRevision, verifyAlternatives: original.verifyAlternatives)
            replay.budget = max(64, original.usedRequests + 1)
            var nextIndex = 0
            var reusedIDs: [String] = []
            var failureReached = false
            for _ in 0..<100 {
                guard let plan = replay.nextPlan() else { break }
                guard let index = original.records.indices.dropFirst(nextIndex).first(where: {
                    matches(plan, original.records[$0].request)
                }) else {
                    // Failed model output was not accepted into the journal.
                    // Verify that replay stops at that exact same request.
                    guard original.status == .failed else {
                        XCTFail("Replay requested unrecorded evidence: \(fixture.round) \(original.id), \(plan.mode), \(plan.memberIDs)")
                        break
                    }
                    var failed = original
                    failed.resume(additionalBudget: 64)
                    let failedPlan = try XCTUnwrap(failed.nextPlan())
                    XCTAssertEqual(plan.memberIDs, failedPlan.memberIDs)
                    XCTAssertEqual(plan.mode, failedPlan.mode)
                    XCTAssertEqual(plan.anchorID, failedPlan.anchorID)
                    failureReached = true
                    replay.fail(original.reason ?? "Recorded failure")
                    break
                }
                let record = original.records[index]
                var request = record.request
                request.id = UUID().uuidString
                request.pairedRequestID = plan.pairedRequestID
                try replay.dispatch(request)
                try replay.accept(record.response, requestID: request.id, generation: replay.generation)
                reusedIDs.append(record.request.id)
                nextIndex = index + 1
            }
            let unchanged = Set(replay.primaryCandidates) == Set(original.primaryCandidates)
            XCTAssertTrue(unchanged, "Recommendation changed: \(fixture.round), \(original.id)")
            XCTAssertTrue(Set(replay.distinctMomentIDs).isSubset(of: Set(original.distinctMomentIDs)))
            XCTAssertFalse(replay.searchComplete && !original.searchComplete,
                "Omitting work must not upgrade an uncertain real result to confirmed")
            if replay.awaitsUserChoice {
                let records = replay.records, candidates = replay.primaryCandidates, used = replay.usedRequests
                replay.resume(additionalBudget: 64)
                XCTAssertNil(replay.nextPlan())
                XCTAssertEqual(replay.records, records)
                XCTAssertEqual(replay.primaryCandidates, candidates)
                XCTAssertEqual(replay.usedRequests, used)
            }
            let retained = Set(reusedIDs)
            results.append(.init(round: fixture.round, runID: original.id, members: original.memberIDs.count,
                originalRequests: original.usedRequests, replayRequests: replay.usedRequests + (failureReached ? 1 : 0),
                candidatesUnchanged: unchanged, originalStatus: original.status.rawValue,
                replayStatus: replay.status.rawValue, reusedResponseIDs: reusedIDs,
                omittedResponseIDs: original.records.map(\.request.id).filter { !retained.contains($0) }))
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(results).write(to: root.appendingPathComponent("replay-results.json"))
    }

    private func matches(_ plan: CullingComparisonPlan, _ request: CullingComparisonRequest) -> Bool {
        plan.memberIDs == request.memberIDs && plan.mode == request.mode && plan.anchorID == request.anchorID
            && (plan.pairedRequestID != nil) == (request.pairedRequestID != nil)
            && plan.detailTargets.isEmpty && !plan.nativeOverviewOnly
    }
}
