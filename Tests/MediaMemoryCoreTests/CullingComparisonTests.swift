import CoreGraphics
import Foundation
import ImageIO
@testable import MediaMemoryCore
import UniformTypeIdentifiers
import XCTest

final class CullingComparisonTests: XCTestCase, @unchecked Sendable {
    func testFinishedDisagreementDoesNotSpendAnotherBudgetOnIdenticalEvidence() throws {
        var run = try makeRun(2)
        try step(&run) { self.ranked($0, winner: "0") }
        try step(&run) { self.ranked($0, winner: "1") }
        XCTAssertTrue(run.awaitsUserChoice)
        XCTAssertFalse(run.canContinueAnalysis)
        let before = try JSONEncoder().encode(run)
        run.resume(additionalBudget: 64)
        XCTAssertNil(run.nextPlan())
        let unchanged = try JSONDecoder().decode(CullingComparisonRun.self, from: before)
        XCTAssertEqual(run.records, unchanged.records)
        XCTAssertEqual(run.primaryCandidates, unchanged.primaryCandidates)
        XCTAssertEqual(run.unresolvedIDs, unchanged.unresolvedIDs)
        XCTAssertEqual(run.usedRequests, unchanged.usedRequests)
        XCTAssertEqual(run.budget, unchanged.budget)
        XCTAssertEqual(run.generation, unchanged.generation)
    }

    func testScanReusesOnlyWholeBlocksAlreadyConfirmedByIndependentCurrentVotes() throws {
        var evidence = try makeRun(2)
        try step(&evidence) { self.ranked($0, winner: "0") }
        try step(&evidence) { self.ranked($0, winner: "0") }
        var run = try makeRun(7)
        run.records = evidence.records; run.renderingRevisions = evidence.renderingRevisions
        run.contextRevision = evidence.contextRevision
        run.stage = .scan; run.referenceID = "0"; run.scanReferenceID = "0"
        run.referenceConfirmed = true; run.primaryCandidates = ["0"]
        run.blocks = [["1"], ["2", "3", "4", "5", "6"]]; run.blockIndex = 0
        let original = run
        let plan = try XCTUnwrap(run.nextPlan())
        XCTAssertEqual(Set(plan.memberIDs), Set(["0", "2", "3", "4", "5", "6"]))
        XCTAssertEqual(run.blockIndex, 1)
        XCTAssertEqual(run.usedRequests, 0)
        XCTAssertEqual(run.records, evidence.records, "Evidence reuse must not fabricate another observation")

        var singleVote = original; singleVote.records.removeLast()
        XCTAssertEqual(Set(try XCTUnwrap(singleVote.nextPlan()).memberIDs), Set(["0", "1"]))
        var changedPixels = original; changedPixels.renderingRevisions["1"] = "new-render"
        XCTAssertEqual(Set(try XCTUnwrap(changedPixels.nextPlan()).memberIDs), Set(["0", "1"]))
        var conflict = original
        conflict.records[1].response.relations[0].preferredID = "1"
        XCTAssertEqual(Set(try XCTUnwrap(conflict.nextPlan()).memberIDs), Set(["0", "1"]))
        var unresolved = original
        unresolved.records[1].response.assessments[0].status = .unresolved
        XCTAssertEqual(Set(try XCTUnwrap(unresolved.nextPlan()).memberIDs), Set(["0", "1"]))
        var technical = original
        technical.records[0].response.relations[0].criterion = .technical
        technical.records[1].response.relations[0].criterion = .technical
        XCTAssertEqual(Set(try XCTUnwrap(technical.nextPlan()).memberIDs), Set(["0", "1"]))
    }

    func testSingleJSONFenceIsAcceptedWithoutRelaxingEvidenceValidation() throws {
        var run = try makeRun(2)
        let request = try makeRequest(run: &run)
        let response = ranked(request, winner: "0")
        let body = String(decoding: try encodedAliases(response, request: request), as: UTF8.self)
        for opener in ["```json", "```JSON", "```"] {
            XCTAssertEqual(try CullingComparisonProtocol.parse(Data("\n\(opener)\n\(body)\n```\n".utf8), request: request), response)
        }
        for text in ["Explanation\n```json\n\(body)\n```", "```json\n\(body)",
                     "```json\n\(body)\n\(body)\n```", "```json\n{\"schemaVersion\":1}\n```"] {
            XCTAssertThrowsError(try CullingComparisonProtocol.parse(Data(text.utf8), request: request))
        }
        var invalid = response
        invalid.relations[0].evidenceRefs[0].imageIndex = 9
        let invalidBody = String(decoding: try encodedAliases(invalid, request: request), as: UTF8.self)
        XCTAssertThrowsError(try CullingComparisonProtocol.parse(Data("```json\n\(invalidBody)\n```".utf8), request: request))
    }

    func testProtocolAllowsOverlappingPrimaryAndIndependentSetsAndMapsAliases() throws {
        var run = try makeRun(2)
        let request = try makeRequest(run: &run)
        var response = ranked(request, winner: "0")
        response.distinctMomentIDs = ["0"]
        let aliases = try encodedAliases(response, request: request)
        XCTAssertEqual(try CullingComparisonProtocol.parse(aliases, request: request), response)
    }

    func testWholeResponseRejectsMissingDuplicateUnknownAndInvalidEvidence() throws {
        var run = try makeRun(2)
        let request = try makeRequest(run: &run)
        let response = ranked(request, winner: "0")
        var invalid: [CullingComparisonResponse] = []
        var value = response; value.inputIDs = ["0"]; invalid.append(value)
        value = response; value.assessments[1].id = "0"; invalid.append(value)
        value = response; value.primaryCandidates = ["not-an-input"]; invalid.append(value)
        value = response; value.schemaVersion = 2; invalid.append(value)
        value = response; value.relations[0].evidenceRefs[0].imageIndex = 40; invalid.append(value)
        value = response; value.relations[0].evidenceRefs[0].region = [0.8, 0, 0.8, 1]; invalid.append(value)
        value = response; value.relations[0].preferredID = nil; invalid.append(value)
        value = response; value.relations[0].verdict = .undetermined; value.relations[0].preferredID = nil; invalid.append(value)
        value = response; value.assessments[0].status = .unresolved; invalid.append(value)
        for invalidResponse in invalid {
            XCTAssertThrowsError(try CullingComparisonProtocol.validate(invalidResponse, request: request))
        }
        XCTAssertThrowsError(try CullingComparisonProtocol.parse(Data("{\"schemaVersion\":1".utf8), request: request))
        XCTAssertThrowsError(try CullingComparisonProtocol.parse(Data(repeating: 32, count: 65_537), request: request))
    }

    func testSmallGroupUsesIndependentDerangedRequestsAndDirectReplacementEdges() throws {
        var run = try makeRun(6)
        try step(&run) { ranked($0, winner: "0") }
        XCTAssertTrue(run.replacementEdges.isEmpty)
        try step(&run) { ranked($0, winner: "0") }
        XCTAssertEqual(run.status, .completed)
        XCTAssertTrue(run.searchComplete)
        XCTAssertEqual(run.primaryCandidates, ["0"])
        XCTAssertEqual(run.replacementEdges.count, 5)
        let first = run.records[0].request, second = run.records[1].request
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(first.evidenceRevision, second.evidenceRevision)
        XCTAssertNotEqual(first.requestKey, second.requestKey)
        XCTAssertTrue(zip(first.memberIDs, second.memberIDs).allSatisfy { $0 != $1 })
    }

    func testMissingUnknownOrContradictorySecondVoteCannotExcludeOrComplete() throws {
        for mode in 0..<3 {
            var run = try makeRun(2)
            try step(&run) { ranked($0, winner: "0") }
            try step(&run) { request in
                var response = ranked(request, winner: "0")
                if mode == 0 { response.relations = [] }
                if mode == 1 {
                    response.relations[0].verdict = .undetermined
                    response.relations[0].preferredID = nil
                    response.relations[0].substitutable = .unknown
                }
                if mode == 2 { response.relations[0].preferredID = "1" }
                return response
            }
            XCTAssertEqual(run.status, .partial)
            XCTAssertFalse(run.searchComplete)
            XCTAssertTrue(run.replacementEdges.isEmpty)
            XCTAssertTrue(run.unresolvedIDs.contains("1"))
        }
    }

    func testIdenticalOrderOrChangedRenderingCannotBeTwoVotes() throws {
        for changedRendering in [false, true] {
            var run = try makeRun(2)
            try step(&run) { ranked($0, winner: "0") }
            let first = run.records[0].request
            var next = try makeRequest(run: &run)
            if changedRendering {
                next = CullingComparisonRequest(memberIDs: next.memberIDs, aliases: next.aliases, mode: next.mode,
                    images: next.images.map { .init(assetID: $0.assetID, renderingRevision: "new", pixelDigest: "new-\($0.assetID)") },
                    contextRevision: next.contextRevision, pairedRequestID: first.id)
            } else {
                next = CullingComparisonRequest(memberIDs: first.memberIDs, aliases: first.aliases, mode: first.mode,
                    images: first.images, contextRevision: first.contextRevision, pairedRequestID: first.id)
            }
            try run.dispatch(next)
            try run.accept(ranked(next, winner: "0"), requestID: next.id, generation: run.generation)
            XCTAssertFalse(run.searchComplete)
            XCTAssertTrue(run.replacementEdges.isEmpty)
        }
    }

    func testZeroCandidatesNeverCreatesADefaultWinner() throws {
        var run = try makeRun(2)
        for _ in 0..<2 {
            try step(&run) { .init(inputIDs: $0.memberIDs, assessments: $0.memberIDs.map { .init(id: $0) }, primaryCandidates: []) }
        }
        XCTAssertEqual(run.status, .partial)
        XCTAssertTrue(run.primaryCandidates.isEmpty)
        XCTAssertFalse(run.searchComplete)
        XCTAssertTrue(run.replacementEdges.isEmpty)
    }

    func testThirtyPhotoScanResurrectsBestExcludedByEveryNomination() throws {
        var run = try makeRun(30)
        try runRanked(&run, best: "29", omitBestDuringNomination: true)
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(run.primaryCandidates, ["29"])
        XCTAssertEqual(run.scanRound, 2)
        XCTAssertTrue(run.unresolvedIDs.isEmpty)
        XCTAssertLessThanOrEqual(run.usedRequests, 32)
        XCTAssertFalse(run.records.filter { $0.request.mode == .nominate }.contains { $0.response.primaryCandidates.contains("29") })
        let finalScan = run.records.filter { $0.request.mode == .challenge && $0.request.anchorID == "29" }
        XCTAssertEqual(Set(finalScan.flatMap { $0.request.memberIDs }), Set(run.memberIDs))
        XCTAssertTrue(run.replacementEdges.allSatisfy { $0.keeperID == "29" || $0.alternativeID != "29" })
    }

    func testLastScanAtExactBudgetSettlesCompletedBeforePersisting() throws {
        var run = try makeRun(30, requestLimit: 23)
        for _ in 0..<23 {
            let request = try makeRequest(run: &run)
            var response = ranked(request, winner: request.memberIDs.contains("29") ? "29" : request.memberIDs.min(by: numericLess)!)
            if request.mode == .nominate { response.primaryCandidates = Array(request.memberIDs.filter { $0 != "29" }.prefix(2)) }
            try run.dispatch(request)
            try run.accept(response, requestID: request.id, generation: run.generation)
        }
        // No extra advance()/nextPlan() call is permitted before this assertion.
        XCTAssertEqual(run.usedRequests, run.budget)
        XCTAssertEqual(run.status, .completed)
        XCTAssertTrue(run.searchComplete)
        XCTAssertTrue(run.unresolvedIDs.isEmpty)
    }

    func testInitialDisagreementStillScansAndResurrectsOmittedBest() throws {
        var run = try makeRun(30)
        var initialVotes = 0
        for _ in 0..<80 {
            guard let request = try nextRequest(&run) else { break }
            var response = ranked(request, winner: request.memberIDs.contains("29") ? "29" : request.memberIDs.min(by: numericLess)!)
            if request.mode == .nominate { response.primaryCandidates = Array(request.memberIDs.filter { $0 != "29" }.prefix(2)) }
            if run.stage == .decide && initialVotes < 2 {
                response.primaryCandidates = [request.memberIDs[0]]
                initialVotes += 1
            }
            try run.dispatch(request)
            try run.accept(response, requestID: request.id, generation: run.generation)
        }
        XCTAssertEqual(run.primaryCandidates, ["29"])
        XCTAssertTrue(run.records.contains { $0.request.mode == .challenge })
        XCTAssertEqual(run.status, .completed)
    }

    func testChangedReferenceCannotReuseOldCoverageWhenBudgetEnds() throws {
        var run = try makeRun(30)
        for _ in 0..<80 {
            guard let request = try nextRequest(&run) else { break }
            var response = ranked(request, winner: request.memberIDs.contains("29") ? "29" : request.memberIDs.min(by: numericLess)!)
            if request.mode == .nominate { response.primaryCandidates = Array(request.memberIDs.filter { $0 != "29" }.prefix(2)) }
            try run.dispatch(request)
            try run.accept(response, requestID: request.id, generation: run.generation)
            if run.referenceID == "29" && run.stage == .challenge { run.budget = run.usedRequests; break }
        }
        XCTAssertNil(run.nextPlan())
        XCTAssertEqual(run.status, .partial)
        XCTAssertEqual(run.reason, "budgetExhausted")
        XCTAssertFalse(run.searchComplete)
        XCTAssertGreaterThan(run.unresolvedIDs.count, 0)
    }

    func testThirtySevenPhotoChallengeQueueNeverFallsBackToNominationFunnel() throws {
        var run = try makeRun(37)
        var startedScan = false
        var directlyChallenged = Set<String>()
        for _ in 0..<80 {
            guard let request = try nextRequest(&run) else { break }
            if run.stage == .scan { startedScan = true }
            if startedScan { XCTAssertNotEqual(request.mode, .nominate) }
            let winner = run.stage == .decide
                ? request.memberIDs.min(by: numericLess)!
                : request.memberIDs.max(by: numericLess)!
            var response = ranked(request, winner: winner)
            if request.mode == .nominate { response.primaryCandidates = Array(request.memberIDs.prefix(2)) }
            if request.mode == .challenge {
                response.relations = response.relations.map { value in
                    var value = value
                    value.preferredID = [value.a, value.b].max(by: numericLess)
                    return value
                }
            }
            if run.stage == .challenge && request.pairedRequestID != nil {
                directlyChallenged.formUnion(request.memberIDs.filter { $0 != request.anchorID })
            }
            try run.dispatch(request)
            try run.accept(response, requestID: request.id, generation: run.generation)
        }
        XCTAssertEqual(run.primaryCandidates, ["36"])
        XCTAssertTrue(directlyChallenged.contains("36"))
        XCTAssertGreaterThan(directlyChallenged.count, 25)
        XCTAssertLessThanOrEqual(run.usedRequests, CullingComparisonRun.requestBudget(memberCount: 37))
        XCTAssertTrue(run.status == .completed || run.status == .partial)
        if run.status == .partial { XCTAssertFalse(run.searchComplete); XCTAssertFalse(run.unresolvedIDs.isEmpty) }
        XCTAssertEqual(run.scanRound, 2)
    }

    func testUnresolvedAndUnreadableMembersRemainVisible() throws {
        var run = try makeRun(3)
        for _ in 0..<2 {
            try step(&run) { request in
                var response = ranked(request, winner: "0")
                response.assessments = request.memberIDs.map { .init(id: $0, status: $0 == "2" ? .unresolved : .observed) }
                response.relations.removeAll { $0.a == "2" || $0.b == "2" }
                return response
            }
        }
        XCTAssertEqual(run.status, .partial)
        XCTAssertTrue(run.unresolvedIDs.contains("2"))
        var unreadable = try makeRun(2)
        unreadable.noteUnavailable(["1"])
        XCTAssertNil(unreadable.nextPlan())
        XCTAssertEqual(unreadable.reason, "unverifiable")
        XCTAssertEqual(unreadable.usedRequests, 0)
        XCTAssertTrue(unreadable.unresolvedIDs.contains("1"))
    }

    func testSymmetricDetailUsesPerPhotoRegionsAndDoesNotChangeGlobalScores() throws {
        var run = try makeRun(2)
        let regions = ["0": [0.1, 0.2, 0.2, 0.3], "1": [0.6, 0.1, 0.3, 0.3]]
        for _ in 0..<2 {
            try step(&run) { request in
                var response = ranked(request, winner: "0")
                response.relations[0].criterion = .technical
                response.relations[0].needsDetail = request.memberIDs.map { .init(id: $0, subject: "同一位人物", region: regions[$0]!) }
                return response
            }
        }
        XCTAssertEqual(run.stage, .detail)
        XCTAssertTrue(run.replacementEdges.isEmpty)
        for _ in 0..<2 {
            let request = try makeRequest(run: &run)
            XCTAssertEqual(request.images.filter(\.sourcePixelDetail).count, 2)
            XCTAssertEqual(Set(request.images.filter(\.sourcePixelDetail).map(\.assetID)), Set(["0", "1"]))
            for image in request.images where image.sourcePixelDetail { XCTAssertEqual(image.region, regions[image.assetID]) }
            var response = ranked(request, winner: "1")
            response.relations[0].criterion = .technical
            response.relations[0].evidenceRefs = request.images.enumerated().filter { $0.element.sourcePixelDetail }.map {
                .init(id: $0.element.assetID, imageIndex: $0.offset, region: $0.element.region)
            }
            try run.dispatch(request)
            try run.accept(response, requestID: request.id, generation: run.generation)
        }
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(run.primaryCandidates, ["1"])
        XCTAssertEqual(run.usedRequests, 4)
        XCTAssertEqual(run.replacementEdges.first?.keeperID, "1")
    }

    func testNativeRAWRelocalizationDiscardsOldROIBeforeDetailRequest() throws {
        var run = try makeRun(2)
        for _ in 0..<2 {
            try step(&run) { request in
                var response = ranked(request, winner: "0")
                response.relations[0].needsDetail = request.memberIDs.map { .init(id: $0, subject: "人物", region: [0.1, 0.1, 0.2, 0.2]) }
                return response
            }
        }
        run.relocalizeNative(["0"], revisions: ["0": "native"])
        let plan = try XCTUnwrap(run.nextPlan())
        XCTAssertEqual(run.stage, .relocalize)
        XCTAssertTrue(plan.nativeOverviewOnly)
        XCTAssertTrue(plan.detailTargets.isEmpty)
        XCTAssertTrue(run.replacementEdges.isEmpty)
        XCTAssertTrue(run.nativeRenderingIDs.contains("0"))
    }

    func testUnmatchedPeopleCannotBecomeSymmetricDetailEvidence() throws {
        var run = try makeRun(2)
        for _ in 0..<2 {
            try step(&run) { request in
                var response = ranked(request, winner: "0")
                response.relations[0].criterion = .technical
                response.relations[0].needsDetail = request.memberIDs.map {
                    .init(id: $0, subject: $0 == "0" ? "人物甲" : "人物乙", region: [0.1, 0.1, 0.2, 0.2])
                }
                return response
            }
        }
        XCTAssertEqual(run.status, .partial)
        XCTAssertFalse(run.searchComplete)
        XCTAssertEqual(run.usedRequests, 2)
        XCTAssertTrue(run.replacementEdges.isEmpty)
        XCTAssertEqual(Set(run.unresolvedIDs), Set(["0", "1"]))
    }

    func testSerializedInterruptionKeepsChargeAndRejectsLateResponse() throws {
        var run = try makeRun(2)
        let request = try makeRequest(run: &run)
        try run.dispatch(request)
        let oldGeneration = run.generation
        run = try JSONDecoder().decode(CullingComparisonRun.self, from: JSONEncoder().encode(run))
        run.markInterrupted()
        XCTAssertEqual(run.status, .partial)
        XCTAssertEqual(run.usedRequests, 1)
        XCTAssertThrowsError(try run.accept(ranked(request, winner: "0"), requestID: request.id, generation: oldGeneration))
        run.resume(generation: 20)
        let retry = try makeRequest(run: &run)
        XCTAssertNotEqual(retry.id, request.id)
        XCTAssertEqual(run.generation, 20)
        XCTAssertEqual(run.budget, 6)
        try run.dispatch(retry)
        XCTAssertEqual(run.usedRequests, 2)
        XCTAssertThrowsError(try run.accept(ranked(request, winner: "0"), requestID: request.id, generation: oldGeneration))
    }

    func testBudgetExhaustionIsTerminalAndOnlyExplicitContinuationAddsBudget() throws {
        var run = try makeRun(2, requestLimit: 1)
        try step(&run) { ranked($0, winner: "0") }
        XCTAssertNil(run.nextPlan())
        XCTAssertEqual(run.status, .partial)
        XCTAssertEqual(run.reason, "budgetExhausted")
        XCTAssertFalse(run.searchComplete)
        run.resume()
        XCTAssertNil(run.nextPlan())
        XCTAssertEqual(run.usedRequests, 1)
        run.resume(additionalBudget: 1)
        try step(&run) { ranked($0, winner: "0") }
        XCTAssertEqual(run.status, .completed)
        XCTAssertEqual(run.usedRequests, 2)
        XCTAssertNil(run.nextPlan())
    }

    func testComparisonRequestHasBoundedImagesAndNoScoresOrPaths() throws {
        var run = try makeRun(2)
        let request = try makeRequest(run: &run)
        let endpoint = try CullingAutoAnalyzer.resolveEndpoint(modelEndpoint("ok"), apiKey: "")
        let pictures = request.images.map { CullingComparisonService.Picture(jpeg: Data([1, 2, 3]), stamp: $0) }
        let transport = try CullingComparisonService.makeRequest(request, pictures: pictures, purpose: "家庭照片", endpoint: endpoint, apiKey: "unused-secret")
        let data = try XCTUnwrap(transport.httpBody), body = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(body.contains("unused-secret"))
        XCTAssertFalse(body.contains("predictedMean"))
        XCTAssertFalse(body.contains("standardizedPath"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(root["max_tokens"] as? Int, 2048)
        XCTAssertThrowsError(try CullingComparisonService.makeRequest(request, pictures: pictures + pictures + pictures + pictures,
            purpose: "", endpoint: endpoint, apiKey: ""))
    }

    func testNewPairsRequestOneRelationAndResumeLegacyBallotsWithOriginalPrompt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let inputs = try syntheticInputs(directory: directory)
        for legacy in [false, true] {
            let endpoint = modelEndpoint(legacy ? "legacy-pair" : "new-pair")
            let service = CullingComparisonService(endpoint: endpoint, apiKey: "", session: session())
            var run = try CullingComparisonRun(scopeRevision: "test", memberIDs: inputs.map { $0.asset.id },
                sourceFingerprints: Dictionary(uniqueKeysWithValues: inputs.map { ($0.asset.id, $0.asset.fingerprint) }))
            let old = CullingComparisonDigest.of([CullingComparisonRun.version, "test", run.scopeRevision,
                CullingComparisonDigest.of(run.sourceFingerprints), try XCTUnwrap(endpoint.endpointURL).absoluteString,
                endpoint.modelID, "fixture", CullingComparisonService.systemPrompt, CullingComparisonService.responseInstructions,
                CullingComparisonService.anchorInstruction, CullingAutoAnalyzer.jointAssessmentInstructions,
                "temperature=0;joint-tokens-v1"])
            if legacy { run.contextRevision = old }
            run = try await service.advance(run: run, inputs: inputs, purpose: "fixture", willDispatch: { _ in })
            XCTAssertEqual(run.contextRevision == old, legacy)
            let saved = try JSONDecoder().decode(CullingComparisonRun.self, from: JSONEncoder().encode(run))
            let resumed = try await service.advance(run: saved, inputs: inputs, purpose: "fixture", willDispatch: { _ in })
            XCTAssertEqual(resumed.status, .completed)
            XCTAssertEqual(resumed.records.count, 2)
            XCTAssertEqual(resumed.contextRevision, run.contextRevision)
            let changed = try await service.advance(run: saved, inputs: inputs, purpose: "changed", willDispatch: { _ in XCTFail() })
            XCTAssertEqual(changed.status, .stale)
        }
    }

    func testZeroCallReuseStillChecksSourcesAndConfigurationBeforeCompleting() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let inputs = try syntheticInputs(directory: directory)
        var run = try CullingComparisonRun(scopeRevision: "test", memberIDs: inputs.map { $0.asset.id },
            sourceFingerprints: Dictionary(uniqueKeysWithValues: inputs.map { ($0.asset.id, $0.asset.fingerprint) }))
        let service = CullingComparisonService(endpoint: modelEndpoint("valid"), apiKey: "", session: session())
        for _ in 0..<2 { run = try await service.advance(run: run, inputs: inputs, purpose: "fixture", willDispatch: { _ in }) }
        XCTAssertEqual(run.status, .completed)
        run.status = .queued; run.stage = .scan; run.blocks = [["1"]]; run.blockIndex = 0; run.scanReferenceID = "0"
        let reused = try await service.advance(run: run, inputs: inputs, purpose: "fixture",
            willDispatch: { _ in XCTFail("Current confirmed evidence must not call the model again") })
        XCTAssertEqual(reused.status, .completed)
        XCTAssertEqual(reused.usedRequests, 2)
        XCTAssertEqual(reused.records, run.records)
        let missing = try await service.advance(run: run, inputs: [inputs[0]], purpose: "fixture",
            willDispatch: { _ in XCTFail("An unavailable reused source must not dispatch") })
        XCTAssertEqual(missing.status, .partial)
        XCTAssertFalse(missing.searchComplete)
        XCTAssertEqual(missing.unavailableIDs, ["1"])
        let changedContext = try await service.advance(run: run, inputs: inputs, purpose: "different purpose",
            willDispatch: { _ in XCTFail("Changed context must not reuse an old result") })
        XCTAssertEqual(changedContext.status, .stale)
        var bytes = try Data(contentsOf: inputs[1].url); bytes.append(0)
        try bytes.write(to: inputs[1].url)
        let changedSource = try await service.advance(run: run, inputs: inputs, purpose: "fixture",
            willDispatch: { _ in XCTFail("Changed source must not reuse an old result") })
        XCTAssertEqual(changedSource.status, .stale)
        XCTAssertFalse(changedSource.searchComplete)
    }

    func testServicePersistsDispatchBeforeInvalidJSONAndDoesNotRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let inputs = try syntheticInputs(directory: directory)
        let run = try CullingComparisonRun(scopeRevision: "test", memberIDs: inputs.map { $0.asset.id },
            sourceFingerprints: Dictionary(uniqueKeysWithValues: inputs.map { ($0.asset.id, $0.asset.fingerprint) }))
        let service = CullingComparisonService(endpoint: modelEndpoint("invalid"), apiKey: "", session: session())
        let observer = ComparisonDispatchCapture()
        let result = try await service.advance(run: run, inputs: inputs, purpose: "test", willDispatch: { await observer.record($0) })
        let dispatched = await observer.runs
        XCTAssertEqual(dispatched.count, 1)
        XCTAssertEqual(dispatched[0].usedRequests, 1)
        XCTAssertNotNil(dispatched[0].pendingRequest)
        XCTAssertEqual(result.usedRequests, 1)
        XCTAssertEqual(result.status, .failed)
        XCTAssertTrue(result.records.isEmpty)
        XCTAssertEqual(result.lastRequestID, dispatched[0].pendingRequest?.id)
        let repeated = try await service.advance(run: result, inputs: inputs, purpose: "test", willDispatch: { _ in XCTFail("Terminal run dispatched again") })
        XCTAssertEqual(repeated.usedRequests, 1)
    }

    func testMissingAuthorizationIsUnverifiableAndExplicitContinuationCanRecover() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let inputs = try syntheticInputs(directory: directory)
        let run = try CullingComparisonRun(scopeRevision: "test", memberIDs: inputs.map { $0.asset.id },
            sourceFingerprints: Dictionary(uniqueKeysWithValues: inputs.map { ($0.asset.id, $0.asset.fingerprint) }))
        let service = CullingComparisonService(endpoint: modelEndpoint("valid"), apiKey: "", session: session())
        var unavailable = try await service.advance(run: run, inputs: [inputs[0]], purpose: "fixture", willDispatch: { _ in XCTFail("Missing source must not dispatch") })
        XCTAssertEqual(unavailable.status, .partial)
        XCTAssertEqual(unavailable.reason, "unverifiable")
        XCTAssertEqual(unavailable.usedRequests, 0)
        XCTAssertEqual(unavailable.unavailableIDs, [inputs[1].asset.id])
        unavailable.resume()
        let first = try await service.advance(run: unavailable, inputs: inputs, purpose: "fixture", willDispatch: { _ in })
        let second = try await service.advance(run: first, inputs: inputs, purpose: "fixture", willDispatch: { _ in })
        XCTAssertEqual(second.status, .completed)
        XCTAssertEqual(second.usedRequests, 2)
    }

    func testSyntheticTransportCompletesBothVotesAndRejectsConfigurationDrift() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let inputs = try syntheticInputs(directory: directory)
        let run = try CullingComparisonRun(scopeRevision: "test", memberIDs: inputs.map { $0.asset.id },
            sourceFingerprints: Dictionary(uniqueKeysWithValues: inputs.map { ($0.asset.id, $0.asset.fingerprint) }))
        let service = CullingComparisonService(endpoint: modelEndpoint("valid"), apiKey: "", session: session())
        let first = try await service.advance(run: run, inputs: inputs, purpose: "家庭", willDispatch: { _ in })
        XCTAssertEqual(first.usedRequests, 1)
        XCTAssertEqual(first.records.count, 1)
        let changed = try await service.advance(run: first, inputs: inputs, purpose: "建筑", willDispatch: { _ in XCTFail("Stale configuration dispatched") })
        XCTAssertEqual(changed.status, .stale)
        XCTAssertEqual(changed.usedRequests, 1)
        let second = try await service.advance(run: first, inputs: inputs, purpose: "家庭", willDispatch: { _ in })
        XCTAssertEqual(second.status, .completed)
        XCTAssertEqual(second.usedRequests, 2)
        XCTAssertEqual(second.replacementEdges.count, 1)
        XCTAssertEqual(second.primaryCandidates, ["0"])
    }

    func testServiceSharesExistingGateAndCancellationDoesNotBlockNextRequest() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let inputs = try syntheticInputs(directory: directory)
        let run = try CullingComparisonRun(scopeRevision: "test", memberIDs: inputs.map { $0.asset.id },
            sourceFingerprints: Dictionary(uniqueKeysWithValues: inputs.map { ($0.asset.id, $0.asset.fingerprint) }))
        let service = CullingComparisonService(endpoint: modelEndpoint("invalid"), apiKey: "", session: session())
        let observer = ComparisonDispatchCapture()
        try await CullingAutoAnalyzer.gate.acquire()
        let task = Task { try await service.advance(run: run, inputs: inputs, purpose: "", willDispatch: { await observer.record($0) }) }
        try await Task.sleep(for: .milliseconds(30))
        let beforeRelease = await observer.runs
        XCTAssertTrue(beforeRelease.isEmpty)
        task.cancel()
        await CullingAutoAnalyzer.gate.release()
        do { _ = try await task.value; XCTFail("Cancelled dispatch must not run") }
        catch is CancellationError { }
        let next = try await service.advance(run: run, inputs: inputs, purpose: "", willDispatch: { await observer.record($0) })
        XCTAssertEqual(next.status, .failed)
        let dispatched = await observer.runs
        XCTAssertEqual(dispatched.count, 1)
    }

    func testPartitionEditKeepsOnlyVerifiedFinishedGroupsAndNeverRechargesVotes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let inputs = try syntheticInputs(directory: directory)
        let store = try CullingStore(url: directory.appendingPathComponent("culling.sqlite"))
        let (batchID, initial) = try await storedRun(store: store, inputs: inputs)
        var firstRun = initial
        firstRun.verifyAlternatives = true
        let service = CullingComparisonService(endpoint: modelEndpoint("valid"), apiKey: "", session: session())
        let first = try await advanceAndCommit(firstRun, store: store, service: service, inputs: inputs)
        let second = try await advanceAndCommit(first, store: store, service: service, inputs: inputs)
        let before = try await store.loadSelectionSnapshot(batchID: batchID)
        let old = try XCTUnwrap(before.runs.first)
        let snapshot = CullingGroupingSnapshot(groups: [
            .init(id: second.scopeID, memberIDs: second.memberIDs, sourceFingerprints: second.sourceFingerprints,
                  signature: second.scopeRevision)
        ], orderedAssetIDs: second.memberIDs)
        let scope = try XCTUnwrap(CullingGrouping.comparisonScopes(in: snapshot).first)
        let changedPurpose = try await service.verifyUnchangedGroup(old, scope: scope, purpose: "other", inputs: inputs)
        XCTAssertNil(changedPurpose)
        var reordered = scope
        reordered.memberIDs.reverse()
        let wrongOrder = try await service.verifyUnchangedGroup(old, scope: reordered, purpose: "synthetic", inputs: inputs.reversed())
        XCTAssertNil(wrongOrder)
        let edit = try await store.saveFixedPartitions(batchID: batchID, partitions: [], expectedRevision: 0)
        let pending = try await store.loadSelectionSnapshot(batchID: batchID)
        XCTAssertTrue(pending.runs.isEmpty)
        XCTAssertTrue(pending.selection.evaluation.replacementByID.isEmpty)
        let result = try await service.verifyUnchangedGroup(old, scope: scope, purpose: "synthetic", inputs: inputs)
        let proof = try XCTUnwrap(result)
        try await store.saveGroupingSnapshot(batchID: batchID, snapshot: snapshot,
            expectedConstraintRevision: edit.revision, verifiedGroups: [proof])
        let after = try await store.loadSelectionSnapshot(batchID: batchID)
        let saved = try XCTUnwrap(after.runs.first)
        XCTAssertEqual(saved.id, old.id)
        XCTAssertEqual(saved.generation, old.generation + 1)
        XCTAssertEqual(saved.constraintRevision, edit.revision)
        XCTAssertEqual(saved.edges.map(\.constraintRevision), [edit.revision])
        XCTAssertEqual(after.selection.evaluation.replacementByID, ["1": "0"])
        XCTAssertEqual(after.selection.control.usedRequests, before.selection.control.usedRequests)
        XCTAssertEqual(after.selection.control.activeSeconds, before.selection.control.activeSeconds)
        XCTAssertEqual(try JSONDecoder().decode(CullingComparisonRun.self, from: saved.payload).records, second.records)
        do {
            _ = try await commit(second, store: store, lastRequestID: second.lastRequestID)
            XCTFail("A late callback from the previous partition generation must fail")
        } catch CullingSelectionError.staleRun { }

        let next = try await store.undoGrouping(edit)
        let again = try await service.verifyUnchangedGroup(saved, scope: scope, purpose: "synthetic", inputs: inputs)
        let nextProof = try XCTUnwrap(again)
        _ = try await store.resetAutomaticAnalysis(batchID: batchID, targets: [
            .init(assetID: inputs[0].asset.id, sourceFingerprint: inputs[0].asset.fingerprint, expectedAnnotationRevision: 0)
        ])
        try await store.saveGroupingSnapshot(batchID: batchID, snapshot: snapshot,
            expectedConstraintRevision: next.revision, verifiedGroups: [proof, nextProof])
        let reset = try await store.loadSelectionSnapshot(batchID: batchID)
        XCTAssertTrue(reset.runs.isEmpty, "A user reset wins even if verification already finished")
        var bytes = try Data(contentsOf: inputs[1].url)
        bytes.append(0)
        try bytes.write(to: inputs[1].url)
        let changed = try await service.verifyUnchangedGroup(saved, scope: scope, purpose: "synthetic", inputs: inputs)
        XCTAssertNil(changed)
    }

    func testStoredComparisonCommitsRealServiceVotesBeforeAutomaticReplacement() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let inputs = try syntheticInputs(directory: directory)
        let store = try CullingStore(url: directory.appendingPathComponent("culling.sqlite"))
        let (batchID, initial) = try await storedRun(store: store, inputs: inputs)
        let service = CullingComparisonService(endpoint: modelEndpoint("valid"), apiKey: "", session: session())

        let first = try await advanceAndCommit(initial, store: store, service: service, inputs: inputs)
        XCTAssertEqual(first.status, .running)
        XCTAssertEqual(first.usedRequests, 1)
        let afterFirst = try await store.loadSelectionState(batchID: batchID)
        XCTAssertEqual(Set(afterFirst.evaluation.selectedIDs), Set(["0", "1"]))
        XCTAssertTrue(afterFirst.evaluation.replacementByID.isEmpty)

        let second = try await advanceAndCommit(first, store: store, service: service, inputs: inputs)
        let runs = try await store.loadComparisonRuns(batchID: batchID)
        let saved = try XCTUnwrap(runs.first { $0.id == second.id })
        XCTAssertEqual(saved.status, .completed)
        XCTAssertEqual(saved.usedRequests, 2)
        XCTAssertNil(saved.pendingRequestID)
        XCTAssertEqual(saved.edges.count, 1)
        XCTAssertEqual(saved.edges[0].requestIDs, second.records.map { $0.request.id })
        let afterSecond = try await store.loadSelectionState(batchID: batchID)
        XCTAssertEqual(afterSecond.control.usedRequests, 2)
        XCTAssertEqual(afterSecond.evaluation.selectedIDs, ["0"])
        XCTAssertEqual(afterSecond.evaluation.replacementByID, ["1": "0"])
        XCTAssertTrue(afterSecond.records.isEmpty, "Automatic replacement must not manufacture manual overrides")
        let batch = try await store.loadBatch(id: batchID)
        XCTAssertEqual(batch?.items.map { $0.suggestion?.grade }, [4, 4])

        // Retry the exact committed payload: accounting and evidence remain idempotent.
        let repeated = try await store.saveComparisonProgress(runID: saved.id, generation: saved.generation,
            payload: saved.payload, lastRequestID: second.lastRequestID, status: saved.status,
            reason: saved.reason, edges: saved.edges, preferredIDs: saved.preferredIDs, activeSeconds: saved.activeSeconds)
        XCTAssertEqual(repeated, saved)
        let reopened = try CullingStore(url: directory.appendingPathComponent("culling.sqlite"))
        let restored = try await reopened.loadSelectionState(batchID: batchID)
        XCTAssertEqual(restored.control.usedRequests, 2)
        XCTAssertEqual(restored.evaluation.selectedIDs, ["0"])
        XCTAssertEqual(restored.evaluation.replacementByID, ["1": "0"])
    }

    func testStoredServiceCrashWindowKeepsChargeAndRejectsLateGeneration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let inputs = try syntheticInputs(directory: directory)
        let database = directory.appendingPathComponent("culling.sqlite")
        var store: CullingStore? = try CullingStore(url: database)
        let (batchID, initial) = try await storedRun(store: store!, inputs: inputs)
        let service = CullingComparisonService(endpoint: modelEndpoint("valid"), apiKey: "", session: session())

        // The request was durably charged and returned; its result did not reach SQLite.
        let lostResponse = try await service.advance(run: initial, inputs: inputs, purpose: "synthetic",
            willDispatch: persistDispatch(to: store!))
        XCTAssertEqual(lostResponse.records.count, 1)
        let lostRequestID = try XCTUnwrap(lostResponse.lastRequestID)
        store = nil
        let reopened = try CullingStore(url: database)
        let recoveredRuns = try await reopened.loadComparisonRuns(batchID: batchID)
        let interrupted = try XCTUnwrap(recoveredRuns.first { $0.id == initial.id })
        XCTAssertEqual(interrupted.status, .partial)
        XCTAssertEqual(interrupted.reason, "interrupted")
        XCTAssertEqual(interrupted.usedRequests, 1)
        XCTAssertNil(interrupted.pendingRequestID)
        XCTAssertGreaterThan(interrupted.generation, initial.generation)

        do {
            _ = try await commit(lostResponse, store: reopened, lastRequestID: lostRequestID)
            XCTFail("A response from before restart must fail the stored generation CAS")
        } catch CullingSelectionError.staleRun { }

        var resumed = try JSONDecoder().decode(CullingComparisonRun.self, from: interrupted.payload)
        XCTAssertEqual(resumed.pendingRequest?.id, lostRequestID)
        resumed.markInterrupted()
        resumed.resume(generation: interrupted.generation + 1)
        let resumedRecord = try await reopened.resumeComparisonRun(runID: resumed.id, payload: JSONEncoder().encode(resumed))
        XCTAssertEqual(resumedRecord.generation, resumed.generation)
        XCTAssertEqual(resumed.usedRequests, 1)
        XCTAssertEqual(resumedRecord.usedRequests, 1)
        XCTAssertEqual(resumedRecord.requestLimit, 6)

        let first = try await advanceAndCommit(resumed, store: reopened, service: service, inputs: inputs)
        let second = try await advanceAndCommit(first, store: reopened, service: service, inputs: inputs)
        XCTAssertEqual(second.status, .completed)
        XCTAssertEqual(second.usedRequests, 3)
        XCTAssertEqual(second.records.count, 2)
        XCTAssertFalse(second.records.contains { $0.request.id == lostRequestID })
        XCTAssertFalse(second.replacementEdges.flatMap(\.requestIDs).contains(lostRequestID))
        let finalState = try await reopened.loadSelectionState(batchID: batchID)
        XCTAssertEqual(finalState.control.usedRequests, 3)
        XCTAssertEqual(finalState.evaluation.selectedIDs, ["0"])
        XCTAssertEqual(finalState.evaluation.replacementByID, ["1": "0"])
    }

    private func storedRun(store: CullingStore, inputs: [CullingComparisonInput]) async throws -> (String, CullingComparisonRun) {
        let batch = try await store.createBatch(name: "Synthetic comparison integration", assets: inputs.map(\.asset))
        for input in inputs {
            try await store.saveSuggestion(assetID: input.asset.id,
                suggestion: .init(sourceFingerprint: input.asset.fingerprint, grade: 4, reason: "synthetic baseline", method: "test"))
        }
        var control = try await store.loadSelectionState(batchID: batch.id).control
        control.automaticSuggestionsEnabled = true; control.automaticAlternativesEnabled = true
        control = try await store.saveComparisonControl(batchID: batch.id, control: control, expectedRevision: control.revision)
        let run = try CullingComparisonRun(scopeID: "synthetic-group", scopeRevision: "synthetic-input",
            memberIDs: inputs.map { $0.asset.id },
            sourceFingerprints: Dictionary(uniqueKeysWithValues: inputs.map { ($0.asset.id, $0.asset.fingerprint) }),
            constraintRevision: control.constraintRevision)
        _ = try await store.startComparisonRun(batchID: batch.id, runID: run.id, scopeID: run.scopeID,
            sourceFingerprints: run.sourceFingerprints, inputRevision: run.scopeRevision, payload: JSONEncoder().encode(run),
            requestLimit: run.budget, foreground: false, expectedConstraintRevision: control.constraintRevision)
        return (batch.id, run)
    }

    private func persistDispatch(to store: CullingStore) -> CullingComparisonService.DispatchObserver {
        { dispatched in
            let request = try XCTUnwrap(dispatched.pendingRequest)
            let saved = try await store.recordComparisonDispatch(runID: dispatched.id, generation: dispatched.generation,
                requestID: request.id, payload: JSONEncoder().encode(dispatched))
            XCTAssertEqual(saved.pendingRequestID, request.id)
            XCTAssertEqual(saved.usedRequests, dispatched.usedRequests)
        }
    }

    private func advanceAndCommit(_ run: CullingComparisonRun, store: CullingStore,
                                  service: CullingComparisonService, inputs: [CullingComparisonInput]) async throws -> CullingComparisonRun {
        let advanced = try await service.advance(run: run, inputs: inputs, purpose: "synthetic", willDispatch: persistDispatch(to: store))
        XCTAssertNotNil(advanced.lastRequestID)
        _ = try await commit(advanced, store: store, lastRequestID: advanced.lastRequestID)
        return advanced
    }

    private func commit(_ run: CullingComparisonRun, store: CullingStore,
                        lastRequestID: String?) async throws -> CullingStoredComparisonRun {
        try await store.saveComparisonProgress(runID: run.id, generation: run.generation,
            payload: JSONEncoder().encode(run), lastRequestID: lastRequestID,
            status: try XCTUnwrap(CullingStoredComparisonStatus(rawValue: run.status.rawValue)), reason: run.reason,
            edges: run.replacementEdges, preferredIDs: run.primaryCandidates, activeSeconds: run.activeSeconds)
    }

    private func makeRun(_ count: Int, requestLimit: Int? = nil) throws -> CullingComparisonRun {
        let ids = (0..<count).map(String.init)
        return try .init(scopeRevision: "scope-v1", memberIDs: ids,
            sourceFingerprints: Dictionary(uniqueKeysWithValues: ids.map { ($0, "source-\($0)") }), requestLimit: requestLimit)
    }
    private func nextRequest(_ run: inout CullingComparisonRun) throws -> CullingComparisonRequest? {
        guard let plan = run.nextPlan() else { return nil }
        let images = plan.memberIDs.flatMap { id -> [CullingComparisonImageStamp] in
            let revision = run.renderingRevisions[id] ?? "overview-\(id)"
            return [.init(assetID: id, renderingRevision: revision, pixelDigest: revision)] + plan.detailTargets.filter { $0.id == id }.map {
                .init(assetID: id, renderingRevision: revision, pixelDigest: "detail-\(id)", region: $0.region, sourcePixelDetail: true)
            }
        }
        return .init(memberIDs: plan.memberIDs,
            aliases: Dictionary(uniqueKeysWithValues: run.memberIDs.map { ($0, "p\($0)") }),
            mode: plan.mode, anchorID: plan.anchorID, images: images,
            contextRevision: "test", pairedRequestID: plan.pairedRequestID)
    }
    private func makeRequest(run: inout CullingComparisonRun) throws -> CullingComparisonRequest {
        try XCTUnwrap(nextRequest(&run))
    }
    private func step(_ run: inout CullingComparisonRun, reply: (CullingComparisonRequest) -> CullingComparisonResponse) throws {
        let request = try makeRequest(run: &run)
        try run.dispatch(request)
        try run.accept(reply(request), requestID: request.id, generation: run.generation)
    }
    private func numericLess(_ left: String, _ right: String) -> Bool { Int(left)! < Int(right)! }
    private func ranked(_ request: CullingComparisonRequest, winner: String) -> CullingComparisonResponse {
        let anchor = request.anchorID ?? winner
        let relations = request.memberIDs.filter { $0 != anchor }.map { id in
            let preferred = id == winner ? id : anchor
            return CullingComparisonRelation(a: anchor, b: id, verdict: .preferred, preferredID: preferred,
                substitutable: .yes, criterion: .moment, evidenceRefs: [anchor, id].map { assetID in
                    .init(id: assetID, imageIndex: request.images.firstIndex { $0.assetID == assetID }!, region: [0, 0, 1, 1])
                }, reason: "主体瞬间更完整")
        }
        return .init(inputIDs: request.memberIDs, assessments: request.memberIDs.map { .init(id: $0) },
            primaryCandidates: [winner], relations: relations)
    }
    private func runRanked(_ run: inout CullingComparisonRun, best: String, omitBestDuringNomination: Bool) throws {
        for _ in 0..<80 {
            guard let request = try nextRequest(&run) else { break }
            let winner = request.memberIDs.contains(best) ? best : request.memberIDs.min(by: numericLess)!
            var response = ranked(request, winner: winner)
            if request.mode == .nominate {
                response.primaryCandidates = Array(request.memberIDs.filter { !omitBestDuringNomination || $0 != best }.prefix(2))
            }
            try run.dispatch(request)
            try run.accept(response, requestID: request.id, generation: run.generation)
        }
    }
    private func encodedAliases(_ response: CullingComparisonResponse, request: CullingComparisonRequest) throws -> Data {
        var response = response
        response.inputIDs = response.inputIDs.map { request.aliases[$0]! }
        response.assessments = response.assessments.map { .init(id: request.aliases[$0.id]!, status: $0.status, reasonCode: $0.reasonCode) }
        response.primaryCandidates = response.primaryCandidates.map { request.aliases[$0]! }
        response.distinctMomentIDs = response.distinctMomentIDs.map { request.aliases[$0]! }
        response.relations = response.relations.map { value in
            var value = value
            value.a = request.aliases[value.a]!; value.b = request.aliases[value.b]!
            value.preferredID = value.preferredID.map { request.aliases[$0]! }
            value.evidenceRefs = value.evidenceRefs.map { .init(id: request.aliases[$0.id]!, imageIndex: $0.imageIndex, region: $0.region) }
            return value
        }
        return try JSONEncoder().encode(response)
    }
    private func modelEndpoint(_ path: String) -> ModelEndpoint {
        .init(transport: .openAIChatCompletion, endpointURL: URL(string: "http://127.0.0.1:1/\(path)"),
              modelID: "synthetic-comparison", authentication: .none)
    }
    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ComparisonURLProtocol.self]
        return URLSession(configuration: configuration)
    }
    private func syntheticInputs(directory: URL) throws -> [CullingComparisonInput] {
        try (0..<2).map { index in
            let url = directory.appendingPathComponent("\(index).png")
            let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8,
                bytesPerRow: 256, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(CGColor(red: 0.2, green: CGFloat(index) * 0.4, blue: 0.5, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            let snapshot = try FileFingerprint.snapshot(for: url)
            let asset = MediaAssetRecord(id: String(index), rootID: "synthetic", relativePath: url.lastPathComponent,
                standardizedPath: url.path, fileSize: snapshot.fileSize, modificationDate: snapshot.modificationDate,
                durationMS: 0, videoTrackCount: 0, audioTrackCount: 0, isPlayable: true,
                fingerprint: try FileFingerprint.lightFingerprint(for: url, snapshot: snapshot), status: .ready,
                errorMessage: nil, firstSeenAt: Date(), lastSeenAt: Date(), mediaKind: .image)
            return .init(asset: asset, url: url)
        }
    }
}

private actor ComparisonDispatchCapture {
    var runs: [CullingComparisonRun] = []
    func record(_ run: CullingComparisonRun) { runs.append(run) }
}

private final class ComparisonURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        var content = "{\"broken\":"
        if let path = request.url?.lastPathComponent, ["valid", "legacy-pair", "new-pair"].contains(path),
           let body = Self.body(request),
           let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           let messages = root["messages"] as? [[String: Any]],
           let parts = messages.last?["content"] as? [[String: Any]] {
            if path != "valid" {
                let prompt = parts.first?["text"] as? String
                XCTAssertEqual(prompt?.contains("relations恰好一条"), path == "new-pair")
            }
            let labels = parts.compactMap { $0["text"] as? String }.filter { $0.hasPrefix("证据图") }
            let refs = ["p1", "p2"].compactMap { id -> CullingComparisonEvidenceReference? in
                guard let index = labels.firstIndex(where: { $0.contains("ID=\(id)；") }) else { return nil }
                return .init(id: id, imageIndex: index, region: [0, 0, 1, 1])
            }
            let result = CullingComparisonResponse(inputIDs: ["p1", "p2"],
                assessments: ["p1", "p2"].map { .init(id: $0) }, primaryCandidates: ["p1"],
                relations: [.init(a: "p1", b: "p2", verdict: .preferred, preferredID: "p1",
                    substitutable: .yes, evidenceRefs: refs, reason: "主体更完整")])
            content = String(decoding: try! JSONEncoder().encode(result), as: UTF8.self)
        }
        let payload: [String: Any] = ["choices": [["message": ["content": content], "finish_reason": "stop"]]]
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: payload))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
    private static func body(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open(); defer { stream.close() }
        var result = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { return nil }
            if count == 0 { break }
            result.append(contentsOf: buffer.prefix(count))
        }
        return result
    }
}
