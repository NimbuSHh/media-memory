import Foundation
@testable import MediaMemoryCore
import XCTest

final class CullingSelectionTests: XCTestCase {
    func testAutomaticReservationOrderIdempotencyAndLiveProjection() async throws {
        let directory = try Directory(), store = try CullingStore(url: directory.database)
        let batch = try await store.createBatch(name: "batch", assets: [asset("a"), asset("b")])
        let control = try await enable(store, batch.id)
        let budget = CullingComparisonRun.requestBudget(memberCount: 2)
        let slots = control.requestLimit / budget
        var scopes = (0..<(slots + 2)).map { index in
            CullingGroupingScope(id: "group-\(index)", memberIDs: ["a", "b"], sourceFingerprints: ["a": "v1", "b": "v1"],
                                 revision: "original", kind: .group)
        }
        let inserted = try await store.enqueueAutomaticComparisons(batchID: batch.id, scopes: scopes + scopes,
                                                                   expectedConstraintRevision: 0)
        XCTAssertEqual(inserted.map(\.scopeID), scopes.map(\.id))
        XCTAssertTrue(inserted.prefix(slots).allSatisfy { $0.reason == nil && $0.status == .queued })
        XCTAssertTrue(inserted.suffix(2).allSatisfy { $0.reason == "waitingBudgetReservation" })
        let repeated = try await store.enqueueAutomaticComparisons(batchID: batch.id, scopes: scopes, expectedConstraintRevision: 0)
        XCTAssertTrue(repeated.isEmpty)
        scopes[0].revision = "replacement"
        let replacement = try await store.enqueueAutomaticComparisons(batchID: batch.id, scopes: scopes, expectedConstraintRevision: 0)
        XCTAssertEqual(replacement.count, 1)
        XCTAssertNil(replacement.first?.reason)
        let projection = try await store.loadSelectionSnapshot(batchID: batch.id)
        let history = try await store.loadComparisonRuns(batchID: batch.id)
        let activated = try await store.activateWaitingComparisonRuns(batchID: batch.id, includingStale: false)
        XCTAssertEqual(projection.runs, history.filter { $0.status != .stale })
        XCTAssertEqual(activated, projection.runs)
        XCTAssertEqual(history.count, inserted.count + 1)
        XCTAssertEqual(history.first(where: { $0.id == inserted[0].id })?.status, .stale)
        XCTAssertEqual(projection.selection.control.usedRequests, 0)
        XCTAssertEqual(projection.batch.items, batch.items)
    }

    func testBulkRegistrationRollsBackSupersessionOnSourceChange() async throws {
        let directory = try Directory(), store = try CullingStore(url: directory.database)
        let batch = try await store.createBatch(name: "batch", assets: [asset("a"), asset("b")])
        _ = try await enable(store, batch.id)
        let prior = try await start(store, batch.id)
        let valid = CullingGroupingScope(id: prior.scopeID, memberIDs: ["a", "b"], sourceFingerprints: prior.sourceFingerprints,
                                         revision: "updated", kind: .group)
        var invalid = valid
        invalid.id = "next"
        invalid.sourceFingerprints["a"] = "other"
        do {
            _ = try await store.enqueueAutomaticComparisons(batchID: batch.id, scopes: [valid, invalid], expectedConstraintRevision: 0)
            XCTFail("Changed sources must abort registration")
        } catch CullingStoreError.sourceChanged("a") { }
        let history = try await store.loadComparisonRuns(batchID: batch.id)
        XCTAssertEqual(history, [prior])
    }

    func testImportAndSynchronizationRetainVersionsAndOfflineMembers() async throws {
        let directory = try Directory(), store = try CullingStore(url: directory.database)
        let first = asset("a"), second = asset("b")
        let batch = try await store.createBatch(name: "batch", assets: [first])
        try await store.appendImportedAssets(batchID: batch.id, assets: [second, first, second])
        try await store.synchronizeAssets([first, second])
        try await store.synchronizeAssets([first, second])
        let epoch = try await store.analysisWriteContext(assetID: second.id)
        try await store.synchronizeAssets([second])
        let offline = try await store.loadSelectionSnapshot(batchID: batch.id)
        XCTAssertEqual(offline.batch.items.map(\.id), ["a", "b"])
        XCTAssertEqual(offline.batch.items.map(\.isAvailable), [false, true])
        XCTAssertEqual(offline.batch.items.first?.asset, CullingAssetSnapshot(first))
        try await store.synchronizeAssets([first, second])
        let restored = try await store.loadSelectionSnapshot(batchID: batch.id)
        let current = try await store.analysisWriteContext(assetID: second.id)
        XCTAssertEqual(epoch, current)
        XCTAssertTrue(restored.batch.items.allSatisfy(\.isAvailable))
    }

    func testReplacementRequiresRetainedDirectKeeperAndRejectsCycles() {
        let items = [item("a"), item("b"), item("c")]
        let chain = CullingSelectionPolicy.evaluate(items: items,
            edges: [edge("a", "b"), edge("b", "c")], preferredIDs: ["a"], automaticAlternativesEnabled: true)
        XCTAssertEqual(chain.selectedIDs, ["a", "c"])
        XCTAssertEqual(chain.replacementByID, ["b": "a"])
        let cycle = CullingSelectionPolicy.evaluate(items: items,
            edges: [edge("a", "b"), edge("b", "c"), edge("c", "a")], automaticAlternativesEnabled: true)
        XCTAssertEqual(cycle.selectedIDs, ["a", "b", "c"])
        XCTAssertTrue(cycle.replacementByID.isEmpty)
        XCTAssertEqual(cycle.comparisonConflictIDs, ["a", "b", "c"])
    }

    func testManualPriorityLowScoreAndFixedPartitions() {
        var items = [item("a"), item("b"), item("c", grade: 2)]
        items[1].annotation = CullingAnnotation(grade: 5, sourceFingerprint: "v1")
        let records = ["a": CullingSelectionRecord(assetID: "a", sourceFingerprint: "v1", override: .exclude)]
        let result = CullingSelectionPolicy.evaluate(items: items, records: records,
            edges: [edge("a", "b"), edge("b", "c")], preferredIDs: ["c"], automaticAlternativesEnabled: true)
        XCTAssertEqual(result.selectedIDs, ["b"])
        XCTAssertEqual(result.origins["b"], .manualRating)
        let partitioned = CullingSelectionPolicy.evaluate(items: [item("a"), item("b")],
            edges: [edge("a", "b")], automaticAlternativesEnabled: true, fixedPartitionByID: ["a": "left", "b": "right"])
        XCTAssertEqual(partitioned.selectedIDs, ["a", "b"])
        let disabled = CullingSelectionPolicy.evaluate(items: [item("a"), item("b")], edges: [edge("a", "b")])
        XCTAssertEqual(disabled.selectedIDs, ["a", "b"])
    }

    func testSelectionTransactionIdempotencyUndoAndCrossBatchIsolation() async throws {
        let directory = try Directory(), store = try CullingStore(url: directory.database)
        let a = try await store.createBatch(name: "a", assets: [asset("a"), asset("b")])
        let b = try await store.createBatch(name: "b", assets: [asset("a")])
        let targets = a.items.map { selectionTarget($0.id) }
        let receipt = try await store.applySelection(batchID: a.id, targets: targets, override: .include, operationID: "choose")
        let replay = try await store.applySelection(batchID: a.id, targets: targets, override: .include, operationID: "choose")
        XCTAssertEqual(receipt, replay)
        let other = try await store.loadSelectionState(batchID: b.id)
        XCTAssertTrue(other.records.isEmpty)
        try await store.saveSuggestion(assetID: "a", suggestion: CullingSuggestion(sourceFingerprint: "v1", grade: 5, reason: "later", method: "test"))
        let inverse = try await store.undoSelection(receipt, operationID: "undo")
        XCTAssertEqual(inverse.patches.map(\.after.manualRevision), [2, 2])
        let afterUndo = try await store.loadSelectionState(batchID: a.id)
        XCTAssertEqual(afterUndo.evaluation.selectedIDs, ["a"])
        _ = try await store.undoSelection(inverse, operationID: "redo")
        let afterRedo = try await store.loadSelectionState(batchID: a.id)
        XCTAssertEqual(afterRedo.evaluation.selectedIDs, ["a", "b"])
        XCTAssertEqual(afterRedo.records["a"]?.manualRevision, 3)
        do {
            _ = try await store.applySelection(batchID: a.id, targets: [selectionTarget("a", revision: 3), selectionTarget("b", revision: 0)], override: .exclude)
            XCTFail("One stale target must roll back the entire operation")
        } catch CullingSelectionError.staleSelection("b") { }
        let unchanged = try await store.loadSelectionState(batchID: a.id)
        XCTAssertEqual(unchanged.records, afterRedo.records)
    }

    func testOfflineExclusionAndSourceChangesPreserveHistoricalManualChoice() async throws {
        let directory = try Directory(), store = try CullingStore(url: directory.database)
        let batch = try await store.createBatch(name: "batch", assets: [asset("a"), asset("b")])
        _ = try await store.applySelection(batchID: batch.id, targets: [selectionTarget("a")], override: .include)
        try await store.synchronizeAssets([])
        let offline = try await store.loadSelectionState(batchID: batch.id)
        XCTAssertEqual(offline.evaluation.selectedIDs, ["a"])
        _ = try await store.applySelection(batchID: batch.id, targets: [selectionTarget("b")], override: .exclude)
        do {
            _ = try await store.applySelection(batchID: batch.id, targets: [selectionTarget("b", revision: 1)], override: .include)
            XCTFail("An offline source cannot be newly included")
        } catch CullingStoreError.sourceUnavailable("b") { }
        try await store.synchronizeAssets([asset("a", fingerprint: "v2"), asset("b")])
        let changed = try await store.loadSelectionState(batchID: batch.id)
        XCTAssertTrue(changed.evaluation.selectedIDs.isEmpty)
        XCTAssertEqual(changed.evaluation.staleManualIDs, ["a"])
        XCTAssertEqual(changed.records["a"]?.sourceFingerprint, "v1")
        XCTAssertEqual(changed.records["a"]?.override, .include)
    }

    func testDispatchIsChargedOnceAndResponseCannotBeCommittedTwice() async throws {
        let directory = try Directory(), store = try CullingStore(url: directory.database)
        let batch = try await store.createBatch(name: "batch", assets: [asset("a"), asset("b")])
        _ = try await enable(store, batch.id)
        let run = try await start(store, batch.id)
        let sent = try await store.recordComparisonDispatch(runID: run.id, generation: run.generation, requestID: "request-1", payload: Data([1]))
        let repeated = try await store.recordComparisonDispatch(runID: run.id, generation: run.generation, requestID: "request-1", payload: Data([1]))
        XCTAssertEqual(sent.usedRequests, 1); XCTAssertEqual(repeated.usedRequests, 1)
        let committed = try await store.saveComparisonProgress(runID: run.id, generation: run.generation,
            payload: Data([2]), lastRequestID: "request-1", status: .partial, activeSeconds: 4)
        let replay = try await store.saveComparisonProgress(runID: run.id, generation: run.generation,
            payload: Data([2]), lastRequestID: "request-1", status: .partial, activeSeconds: 4)
        XCTAssertEqual(committed, replay)
        do {
            _ = try await store.saveComparisonProgress(runID: run.id, generation: run.generation,
                payload: Data([3]), lastRequestID: "request-1", status: .completed, activeSeconds: 6)
            XCTFail("The same response cannot become different evidence")
        } catch CullingSelectionError.invalidEvidence { }
        let state = try await store.loadSelectionState(batchID: batch.id)
        XCTAssertEqual(state.control.usedRequests, 1); XCTAssertEqual(state.control.activeSeconds, 4)
    }

    func testCancellationAndReanalysisRejectLateResponses() async throws {
        let directory = try Directory(), store = try CullingStore(url: directory.database)
        let batch = try await store.createBatch(name: "batch", assets: [asset("a"), asset("b")])
        _ = try await enable(store, batch.id)
        let run = try await start(store, batch.id)
        _ = try await store.recordComparisonDispatch(runID: run.id, generation: run.generation, requestID: "r", payload: Data())
        _ = try await store.pauseComparisonRun(runID: run.id, cancelled: true)
        do {
            _ = try await store.saveComparisonProgress(runID: run.id, generation: run.generation,
                payload: Data(), lastRequestID: "r", status: .completed)
            XCTFail("Cancelled generation accepted a response")
        } catch CullingSelectionError.staleRun { }
        let context = try await store.analysisWriteContext(assetID: "a")
        let fresh = try await start(store, batch.id, scope: "another")
        try await store.invalidateSelectionSources(["a"])
        let changed = try await store.analysisWriteContext(assetID: "a")
        XCTAssertEqual(changed.analysisEpoch, context.analysisEpoch + 1)
        do {
            _ = try await store.recordComparisonDispatch(runID: fresh.id, generation: fresh.generation, requestID: "late", payload: Data())
            XCTFail("Invalidated input accepted a dispatch")
        } catch CullingSelectionError.staleRun { }
    }

    func testLatePauseDoesNotReopenCompletedOrStaleComparison() async throws {
        for terminal in [CullingStoredComparisonStatus.completed, .stale] {
            let directory = try Directory(), store = try CullingStore(url: directory.database)
            let batch = try await store.createBatch(name: "batch", assets: [asset("a"), asset("b")])
            _ = try await enable(store, batch.id)
            let run = try await start(store, batch.id)
            _ = try await store.recordComparisonDispatch(runID: run.id, generation: run.generation,
                requestID: "finished", payload: Data([1]))
            let committed = try await store.saveComparisonProgress(runID: run.id, generation: run.generation,
                payload: Data([2]), lastRequestID: "finished", status: terminal, preferredIDs: ["a"], activeSeconds: 3)
            // The UI can still hold its pre-completion queued/running snapshot.
            for cancelled in [false, true] {
                let paused = try await store.pauseComparisonRun(runID: run.id, cancelled: cancelled)
                XCTAssertEqual(paused, committed)
                do {
                    _ = try await store.resumeComparisonRun(runID: run.id)
                    XCTFail("A late pause must not make a terminal comparison resumable")
                } catch CullingSelectionError.staleRun { }
            }
            let control = try await store.loadSelectionState(batchID: batch.id).control
            XCTAssertEqual(control.usedRequests, 1)
            XCTAssertEqual(control.activeSeconds, 3)
        }
    }

    func testAutomaticReportCASRejectsBothResetEpochAndLaterReport() async throws {
        let directory = try Directory(), store = try CullingStore(url: directory.database)
        let batch = try await store.createBatch(name: "batch", assets: [asset("a")])
        let initial = try await store.analysisWriteContext(assetID: "a")
        let report = CullingSuggestion(sourceFingerprint: "v1", grade: 4, reason: "current", method: "test",
            analysis: CullingAutoReport(score: 80, confidence: 0.8, issues: [], strengths: [], ranges: [],
                reviewRecommended: false, coverage: "all", engineVersion: "test"))
        try await store.saveAutomaticSuggestion(assetID: "a", suggestion: report, verifiedSourceFingerprint: "v1", writeContext: initial)
        do {
            try await store.saveAutomaticSuggestion(assetID: "a", suggestion: report, verifiedSourceFingerprint: "v1", writeContext: initial)
            XCTFail("Later stored report must invalidate an earlier write context")
        } catch CullingSelectionError.staleRun { }
        let current = try await store.analysisWriteContext(assetID: "a")
        let targets = batch.items.map { CullingMutationTarget(assetID: $0.id, sourceFingerprint: "v1", expectedAnnotationRevision: 0) }
        _ = try await store.resetAutomaticAnalysis(batchID: batch.id, targets: targets)
        do {
            try await store.saveAutomaticSuggestion(assetID: "a", suggestion: report, verifiedSourceFingerprint: "v1", writeContext: current)
            XCTFail("A reset must reject pre-reset technical writes even with identical source bytes")
        } catch CullingSelectionError.staleRun { }
        let reset = try await store.loadBatch(id: batch.id)
        XCTAssertNil(reset?.items[0].suggestion)
    }

    func testRestartKeepsBudgetAndMarksUnknownDispatchInterrupted() async throws {
        let directory = try Directory()
        var store: CullingStore? = try CullingStore(url: directory.database)
        let batch = try await store!.createBatch(name: "batch", assets: [asset("a"), asset("b")])
        _ = try await enable(store!, batch.id)
        let run = try await start(store!, batch.id)
        _ = try await store!.recordComparisonDispatch(runID: run.id, generation: run.generation, requestID: "in-flight", payload: Data())
        store = nil
        let reopened = try CullingStore(url: directory.database)
        let runs = try await reopened.loadComparisonRuns(batchID: batch.id)
        XCTAssertEqual(runs[0].status, .partial); XCTAssertEqual(runs[0].reason, "interrupted")
        XCTAssertEqual(runs[0].usedRequests, 1); XCTAssertGreaterThan(runs[0].generation, run.generation)
        let state = try await reopened.loadSelectionState(batchID: batch.id)
        XCTAssertEqual(state.control.usedRequests, 1)
        let resumed = try await reopened.resumeComparisonRun(runID: run.id)
        XCTAssertEqual(resumed.usedRequests, 1); XCTAssertEqual(resumed.requestLimit, 6)
        do {
            _ = try await reopened.recordComparisonDispatch(runID: resumed.id, generation: resumed.generation,
                requestID: "in-flight", payload: Data())
            XCTFail("Unknown dispatch cannot be resent under the same request ID")
        } catch CullingSelectionError.staleRun { }
    }

    func testFixedPartitionsHaveAtomicUndoAndStaleConstraintProtection() async throws {
        let directory = try Directory(), store = try CullingStore(url: directory.database)
        let batch = try await store.createBatch(name: "batch", assets: [asset("a"), asset("b")])
        let split = try await store.saveFixedPartitions(batchID: batch.id,
            partitions: [CullingFixedPartition(id: "left", members: ["a": "v1"]), CullingFixedPartition(id: "right", members: ["b": "v1"])],
            expectedRevision: 0, operationID: "split")
        let inverse = try await store.undoGrouping(split, operationID: "join")
        XCTAssertTrue(inverse.after.isEmpty)
        let redo = try await store.undoGrouping(inverse, operationID: "split-again")
        XCTAssertEqual(redo.after, split.after)
        XCTAssertEqual(redo.revision, 3)
        do {
            _ = try await store.undoGrouping(split)
            XCTFail("An old receipt cannot undo later edits")
        } catch CullingSelectionError.staleConstraints { }
    }

    func testBudgetReservationsWaitWithoutRefillingAndUnknownEvidenceRollsBack() async throws {
        let directory = try Directory(), store = try CullingStore(url: directory.database)
        let batch = try await store.createBatch(name: "batch", assets: [asset("a"), asset("b")])
        _ = try await enable(store, batch.id)
        let first = try await store.startComparisonRun(batchID: batch.id, scopeID: "first", sourceFingerprints: ["a": "v1", "b": "v1"],
            inputRevision: "input", payload: Data(), requestLimit: 64, foreground: false, expectedConstraintRevision: 0)
        let waiting = try await store.startComparisonRun(batchID: batch.id, scopeID: "waiting", sourceFingerprints: ["a": "v1", "b": "v1"],
            inputRevision: "input", payload: Data(), requestLimit: 64, foreground: false, expectedConstraintRevision: 0)
        XCTAssertEqual(waiting.status, .queued); XCTAssertEqual(waiting.reason, "waitingBudgetReservation")
        do {
            _ = try await store.recordComparisonDispatch(runID: waiting.id, generation: waiting.generation, requestID: "too-soon", payload: Data())
            XCTFail("A waiting run cannot consume another run's reservation")
        } catch CullingSelectionError.budgetReserved { }
        _ = try await store.pauseComparisonRun(runID: first.id)
        let activated = try await store.activateWaitingComparisonRuns(batchID: batch.id)
        XCTAssertNil(activated.first { $0.id == waiting.id }?.reason)
        let unused = try await store.loadSelectionState(batchID: batch.id).control.usedRequests
        XCTAssertEqual(unused, 0)
        let dispatched = try await store.recordComparisonDispatch(runID: waiting.id, generation: waiting.generation,
            requestID: "real", payload: Data())
        XCTAssertNil(dispatched.reason)
        do {
            _ = try await store.saveComparisonProgress(runID: waiting.id, generation: waiting.generation, payload: Data(),
                lastRequestID: "real", status: .completed, edges: [edge("a", "b")])
            XCTFail("Unissued requests cannot become valid replacement evidence")
        } catch CullingSelectionError.invalidEvidence { }
        let run = try await store.loadComparisonRuns(batchID: batch.id).first { $0.id == waiting.id }
        XCTAssertEqual(run?.pendingRequestID, "real")
        let state = try await store.loadSelectionState(batchID: batch.id)
        XCTAssertEqual(state.control.usedRequests, 1)
        _ = try await store.saveComparisonProgress(runID: waiting.id, generation: waiting.generation, payload: Data(),
            lastRequestID: "real", status: .partial)
    }

    func testExplicitGroupBudgetWorksWithAutomaticDisabledWithoutRefillingBatch() async throws {
        let directory = try Directory(), store = try CullingStore(url: directory.database)
        let batch = try await store.createBatch(name: "batch", assets: [asset("a"), asset("b")])
        var disabled = try await store.loadSelectionState(batchID: batch.id).control
        disabled.automaticSuggestionsEnabled = false
        _ = try await store.saveComparisonControl(batchID: batch.id, control: disabled, expectedRevision: disabled.revision)
        let run = try await store.startComparisonRun(batchID: batch.id, scopeID: "group", sourceFingerprints: ["a": "v1", "b": "v1"],
            inputRevision: "input", payload: Data(), requestLimit: 6, foreground: false,
            explicitBudget: true, expectedConstraintRevision: 0)
        XCTAssertFalse(run.foreground); XCTAssertFalse(run.usesBatchBudget)
        _ = try await store.recordComparisonDispatch(runID: run.id, generation: run.generation, requestID: "explicit", payload: Data())
        _ = try await store.saveComparisonProgress(runID: run.id, generation: run.generation, payload: Data(),
            lastRequestID: "explicit", status: .partial, activeSeconds: 5)
        let resumed = try await store.resumeComparisonRun(runID: run.id, additionalRequests: 6)
        XCTAssertEqual(resumed.requestLimit, 7); XCTAssertEqual(resumed.usedRequests, 1)
        let control = try await store.loadSelectionState(batchID: batch.id).control
        XCTAssertEqual(control.usedRequests, 0); XCTAssertEqual(control.activeSeconds, 0)
        XCTAssertFalse(control.automaticSuggestionsEnabled)
    }

    func testJointScoreCommitIsAtomicIdempotentAndPreservesHumanDecisions() async throws {
        let directory = try Directory(), store = try CullingStore(url: directory.database)
        let batch = try await store.createBatch(name: "joint", assets: [asset("a"), asset("b")])
        _ = try await enable(store, batch.id)
        _ = try await store.applyGrade(batchID: batch.id, targets: [.init(assetID: "a", sourceFingerprint: "v1",
            expectedAnnotationRevision: 0)], grade: 5)
        _ = try await store.applySelection(batchID: batch.id, targets: [selectionTarget("b")], override: .exclude)
        let beforeBatch = try await store.loadBatch(id: batch.id)
        let beforeSelection = try await store.loadSelectionState(batchID: batch.id)
        let updates = try await jointUpdates(store)
        let run = try await start(store, batch.id)
        _ = try await store.recordComparisonDispatch(runID: run.id, generation: run.generation,
            requestID: "joint", payload: Data([1]))

        // Invalid comparison data is checked after score writes; the transaction
        // must roll those writes back together with the request completion.
        do {
            _ = try await store.saveComparisonProgress(runID: run.id, generation: run.generation,
                payload: Data([2]), lastRequestID: "joint", status: .partial,
                preferredIDs: ["outside"], suggestions: updates)
            XCTFail("Invalid comparison evidence must roll back both scores")
        } catch CullingSelectionError.invalidEvidence { }
        let rolledBack = try await store.loadBatch(id: batch.id)
        XCTAssertTrue(rolledBack?.items.allSatisfy { $0.suggestion == nil } == true)
        let pending = try await store.loadComparisonRuns(batchID: batch.id)
        XCTAssertEqual(pending.first { $0.id == run.id }?.pendingRequestID, "joint")

        let committed = try await store.saveComparisonProgress(runID: run.id, generation: run.generation,
            payload: Data([2]), lastRequestID: "joint", status: .partial,
            preferredIDs: ["a"], activeSeconds: 5, suggestions: updates)
        let replay = try await store.saveComparisonProgress(runID: run.id, generation: run.generation,
            payload: Data([2]), lastRequestID: "joint", status: .partial,
            preferredIDs: ["a"], activeSeconds: 5, suggestions: updates)
        XCTAssertEqual(committed, replay)
        let saved = try await store.loadBatch(id: batch.id)
        XCTAssertEqual(saved?.items.map { $0.suggestion?.revision }, updates.map { $0.suggestion.revision })
        XCTAssertEqual(saved?.items.map(\.annotation), beforeBatch?.items.map(\.annotation))
        XCTAssertEqual(saved?.items.first { $0.id == "a" }?.currentGrade, 5)
        let selection = try await store.loadSelectionState(batchID: batch.id)
        XCTAssertEqual(selection.records, beforeSelection.records)
        XCTAssertEqual(selection.control.usedRequests, 1)
        XCTAssertEqual(selection.control.activeSeconds, 5)
        let reopened = try CullingStore(url: directory.database)
        let restored = try await reopened.loadBatch(id: batch.id)
        XCTAssertEqual(restored?.items.map { $0.suggestion?.revision }, updates.map { $0.suggestion.revision })
        let restoredState = try await reopened.loadSelectionState(batchID: batch.id)
        XCTAssertEqual(restoredState.control.usedRequests, 1)
    }

    func testJointScoreCommitRejectsLateGenerationAndSourceEpochForAllScores() async throws {
        for invalidateSource in [false, true] {
            let directory = try Directory(), store = try CullingStore(url: directory.database)
            let batch = try await store.createBatch(name: "joint", assets: [asset("a"), asset("b")])
            _ = try await enable(store, batch.id)
            let updates = try await jointUpdates(store)
            let run = try await start(store, batch.id)
            _ = try await store.recordComparisonDispatch(runID: run.id, generation: run.generation,
                requestID: "late", payload: Data())
            if invalidateSource { try await store.invalidateSelectionSources(["b"]) }
            else { _ = try await store.pauseComparisonRun(runID: run.id, cancelled: true) }
            do {
                _ = try await store.saveComparisonProgress(runID: run.id, generation: run.generation,
                    payload: Data(), lastRequestID: "late", status: .partial, suggestions: updates)
                XCTFail("A cancelled generation or changed source epoch must reject the entire joint result")
            } catch CullingSelectionError.staleRun { }
            let saved = try await store.loadBatch(id: batch.id)
            XCTAssertTrue(saved?.items.allSatisfy { $0.suggestion == nil } == true)
            let state = try await store.loadSelectionState(batchID: batch.id)
            XCTAssertEqual(state.control.usedRequests, 1, "An already-dispatched request remains charged")
        }
    }

    func testJointComparisonCommitsWhileKeepingANewerIndependentScore() async throws {
        let directory = try Directory(), store = try CullingStore(url: directory.database)
        let batch = try await store.createBatch(name: "joint", assets: [asset("a"), asset("b")])
        _ = try await enable(store, batch.id)
        let updates = try await jointUpdates(store)
        let run = try await start(store, batch.id)
        _ = try await store.recordComparisonDispatch(runID: run.id, generation: run.generation,
            requestID: "joint", payload: Data())
        var newer = updates[0].suggestion
        newer.revision = UUID().uuidString; newer.reason = "newer independent assessment"
        try await store.saveAutomaticSuggestion(assetID: "a", suggestion: newer,
            verifiedSourceFingerprint: "v1", writeContext: updates[0].writeContext)
        let committed = try await store.saveComparisonProgress(runID: run.id, generation: run.generation,
            payload: Data([2]), lastRequestID: "joint", status: .partial,
            preferredIDs: ["b"], suggestions: updates)
        XCTAssertNil(committed.pendingRequestID)
        XCTAssertEqual(committed.preferredIDs, ["b"])
        let saved = try await store.loadBatch(id: batch.id)
        XCTAssertEqual(saved?.items.first { $0.id == "a" }?.suggestion?.revision, newer.revision)
        XCTAssertEqual(saved?.items.first { $0.id == "b" }?.suggestion?.revision, updates[1].suggestion.revision)
    }

    private func jointUpdates(_ store: CullingStore) async throws -> [CullingComparisonSuggestionCommit] {
        var updates: [CullingComparisonSuggestionCommit] = []
        for id in ["a", "b"] {
            let suggestion = CullingSuggestion(sourceFingerprint: "v1", grade: 2, reason: "joint observation", method: "synthetic joint",
                analysis: CullingAutoReport(score: 2, confidence: 0.7, issues: [], strengths: [], ranges: [],
                    reviewRecommended: false, coverage: "synthetic overview", engineVersion: CullingAutoAnalyzer.jointEngineVersion,
                    dimensionScores: [2, 2, 2], assessmentMode: "overview", scoringVersion: CullingScoring.photoVersion))
            updates.append(.init(assetID: id, suggestion: suggestion, writeContext: try await store.analysisWriteContext(assetID: id)))
        }
        return updates
    }

    func testGroupingRevisionInvalidatesOnlyAffectedAutomaticScope() async throws {
        let directory = try Directory(), store = try CullingStore(url: directory.database)
        let batch = try await store.createBatch(name: "batch", assets: [asset("a"), asset("b"), asset("c"), asset("d")])
        _ = try await enable(store, batch.id)
        var grouping = CullingGroupingSnapshot(groups: [
            CullingPhotoGroup(id: "first", memberIDs: ["a", "b"], sourceFingerprints: ["a": "v1", "b": "v1"], signature: "old"),
            CullingPhotoGroup(id: "second", memberIDs: ["c", "d"], sourceFingerprints: ["c": "v1", "d": "v1"], signature: "stable")],
            orderedAssetIDs: ["a", "b", "c", "d"])
        try await store.saveGroupingSnapshot(batchID: batch.id, snapshot: grouping, expectedConstraintRevision: 0)
        let first = try await store.startComparisonRun(batchID: batch.id, scopeID: "first",
            sourceFingerprints: ["a": "v1", "b": "v1"], inputRevision: "old", payload: Data(),
            requestLimit: 6, foreground: false, expectedConstraintRevision: 0)
        let second = try await store.startComparisonRun(batchID: batch.id, scopeID: "second",
            sourceFingerprints: ["c": "v1", "d": "v1"], inputRevision: "stable", payload: Data(),
            requestLimit: 6, foreground: false, expectedConstraintRevision: 0)
        grouping.groups[0].signature = "new-pixel-evidence"
        try await store.saveGroupingSnapshot(batchID: batch.id, snapshot: grouping, expectedConstraintRevision: 0)
        let runs = try await store.loadComparisonRuns(batchID: batch.id)
        XCTAssertEqual(runs.first { $0.id == first.id }?.status, .stale)
        XCTAssertEqual(runs.first { $0.id == second.id }?.status, .queued)
    }

    func testWaitingRunBecomesPartialWhenActualRemainingAllowanceNoLongerFits() async throws {
        let directory = try Directory(), store = try CullingStore(url: directory.database)
        let batch = try await store.createBatch(name: "batch", assets: [asset("a"), asset("b")])
        _ = try await enable(store, batch.id)
        let first = try await store.startComparisonRun(batchID: batch.id, scopeID: "first", sourceFingerprints: ["a": "v1", "b": "v1"],
            inputRevision: "input", payload: Data(), requestLimit: 64, foreground: false, expectedConstraintRevision: 0)
        let waiting = try await store.startComparisonRun(batchID: batch.id, scopeID: "waiting", sourceFingerprints: ["a": "v1", "b": "v1"],
            inputRevision: "input", payload: Data(), requestLimit: 64, foreground: false, expectedConstraintRevision: 0)
        for index in 0..<57 {
            let requestID = "paid-\(index)"
            _ = try await store.recordComparisonDispatch(runID: first.id, generation: first.generation, requestID: requestID, payload: Data())
            _ = try await store.saveComparisonProgress(runID: first.id, generation: first.generation, payload: Data(),
                lastRequestID: requestID, status: index == 56 ? .completed : .running)
        }
        let activated = try await store.activateWaitingComparisonRuns(batchID: batch.id)
        XCTAssertEqual(activated.first { $0.id == waiting.id }?.status, .partial)
        XCTAssertEqual(activated.first { $0.id == waiting.id }?.reason, "budgetExhausted")
        let control = try await store.loadSelectionState(batchID: batch.id).control
        XCTAssertEqual(control.usedRequests, 57)
    }

    func testOverlappingScopeConflictVetoesReplacementButSilenceDoesNotSupplyAgreement() async throws {
        let directory = try Directory(), store = try CullingStore(url: directory.database)
        let batch = try await store.createBatch(name: "batch", assets: [asset("a"), asset("b"), asset("c")])
        _ = try await enable(store, batch.id)
        for id in ["a", "b"] {
            try await store.saveSuggestion(assetID: id, suggestion: CullingSuggestion(sourceFingerprint: "v1", grade: 4, reason: "baseline", method: "test"))
        }
        _ = try await seedComparison(store, batch.id, scope: "base", ids: ["a", "b"],
            relation: .init(a: "a", b: "b", verdict: .preferred, preferredID: "a", substitutable: .yes, reason: "same moment"), makeEdge: true)
        _ = try await seedComparison(store, batch.id, scope: "unrelated", ids: ["a", "b", "c"],
            relation: .init(a: "a", b: "c", verdict: .preferred, preferredID: "a", substitutable: .unknown, reason: "another pair"))
        let base = try await store.loadSelectionState(batchID: batch.id)
        XCTAssertEqual(base.evaluation.selectedIDs, ["a"])
        XCTAssertEqual(base.evaluation.replacementByID, ["b": "a"])
        _ = try await seedComparison(store, batch.id, scope: "different", ids: ["a", "b", "c"],
            relation: .init(a: "a", b: "b", verdict: .different_value, substitutable: .no, reason: "different moments"))
        let different = try await store.loadSelectionState(batchID: batch.id)
        XCTAssertEqual(different.evaluation.selectedIDs, ["a", "b"])
        XCTAssertTrue(different.evaluation.replacementByID.isEmpty)
        XCTAssertEqual(different.evaluation.comparisonConflictIDs, ["a", "b"])
        XCTAssertTrue(different.evaluation.conflictIDs.isEmpty, "Comparison disagreement is separate from manual reject conflicts")
        try await store.invalidateComparisonRuns(batchID: batch.id, sources: nil, status: .stale, reason: "test", scopeID: "different")
        _ = try await seedComparison(store, batch.id, scope: "independent", ids: ["a", "b", "c"],
            relation: .init(a: "a", b: "c", verdict: .preferred, preferredID: "a", reason: "another pair"), distinct: ["b"])
        let independent = try await store.loadSelectionState(batchID: batch.id)
        XCTAssertEqual(independent.evaluation.selectedIDs, ["a", "b"])
        try await store.invalidateComparisonRuns(batchID: batch.id, sources: nil, status: .stale, reason: "test", scopeID: "independent")
        _ = try await seedComparison(store, batch.id, scope: "opposite", ids: ["a", "b", "c"],
            relation: .init(a: "a", b: "b", verdict: .preferred, preferredID: "b", substitutable: .yes, reason: "opposing observation"))
        let opposite = try await store.loadSelectionState(batchID: batch.id)
        XCTAssertEqual(opposite.evaluation.selectedIDs, ["a", "b"])
        XCTAssertTrue(opposite.evaluation.replacementByID.isEmpty)
    }

    private func seedComparison(_ store: CullingStore, _ batchID: String, scope: String, ids: [String],
                                relation: CullingComparisonRelation, distinct: [String] = [], makeEdge: Bool = false) async throws -> CullingStoredComparisonRun {
        let fingerprints = Dictionary(uniqueKeysWithValues: ids.map { ($0, "v1") })
        var stored = try await store.startComparisonRun(batchID: batchID, scopeID: scope, sourceFingerprints: fingerprints,
            inputRevision: "input", payload: Data(), requestLimit: 6, foreground: false, explicitBudget: true, expectedConstraintRevision: 0)
        var run = try CullingComparisonRun(id: stored.id, scopeID: scope, scopeRevision: "input", memberIDs: ids, sourceFingerprints: fingerprints)
        let aliases = Dictionary(uniqueKeysWithValues: ids.map { ($0, $0) })
        let pictures = ids.map { CullingComparisonImageStamp(assetID: $0, renderingRevision: "render", pixelDigest: $0) }
        let first = CullingComparisonRequest(memberIDs: ids, aliases: aliases, mode: .decide, images: pictures, contextRevision: "ctx")
        let second = CullingComparisonRequest(memberIDs: ids.reversed(), aliases: aliases, mode: .decide,
            images: pictures.reversed(), contextRevision: "ctx", pairedRequestID: first.id)
        func response(for request: CullingComparisonRequest) -> CullingComparisonResponse {
            var evidenced = relation
            evidenced.evidenceRefs = [relation.a, relation.b].compactMap { id in
                request.images.firstIndex { $0.assetID == id }.map { .init(id: id, imageIndex: $0, region: [0, 0, 1, 1]) }
            }
            return CullingComparisonResponse(inputIDs: ids, assessments: ids.map { .init(id: $0) },
                primaryCandidates: [relation.preferredID ?? ids[0]], distinctMomentIDs: distinct, relations: [evidenced])
        }
        let firstResponse = response(for: first), secondResponse = response(for: second)
        try CullingComparisonProtocol.validate(firstResponse, request: first)
        try CullingComparisonProtocol.validate(secondResponse, request: second)
        run.records = [.init(request: first, response: firstResponse), .init(request: second, response: secondResponse)]
        run.contextRevision = "ctx"; run.renderingRevisions = Dictionary(uniqueKeysWithValues: ids.map { ($0, "render") })
        run.distinctMomentIDs = distinct; run.primaryCandidates = firstResponse.primaryCandidates; run.unresolvedIDs = []
        run.status = .completed; run.searchComplete = true
        if makeEdge {
            run.replacementEdges = [.init(keeperID: "a", alternativeID: "b", sourceFingerprints: ["a": "v1", "b": "v1"],
                evidenceRevision: second.evidenceRevision, requestIDs: [first.id, second.id], reason: "two direct judgments")]
        }
        stored.payload = try JSONEncoder().encode(run); stored.status = .completed
        stored.edges = run.replacementEdges; stored.preferredIDs = run.primaryCandidates
        try await store.putComparisonRun(stored)
        return stored
    }

    func testV1MigrationBackupContainsCommittedWALRecords() async throws {
        let directory = try Directory()
        let old = try SQLiteConnection(url: directory.database)
        try old.execute("""
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE culling_asset(id TEXT PRIMARY KEY NOT NULL,payload BLOB NOT NULL,available INTEGER NOT NULL);
            CREATE TABLE culling_annotation(id TEXT PRIMARY KEY NOT NULL,payload BLOB NOT NULL);
            CREATE TABLE culling_suggestion(id TEXT PRIMARY KEY NOT NULL,payload BLOB NOT NULL);
            CREATE TABLE culling_batch(id TEXT PRIMARY KEY NOT NULL,payload BLOB NOT NULL);
            CREATE TABLE culling_review(batch_id TEXT NOT NULL,asset_id TEXT NOT NULL,payload BLOB NOT NULL,PRIMARY KEY(batch_id,asset_id));
            PRAGMA user_version=1;
            INSERT INTO culling_annotation(id,payload) VALUES ('wal-human',X'7B7D');
            """)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.database.path + "-wal"))
        let migrated = try CullingStore(url: directory.database)
        let migrationBackupURL = await migrated.migrationBackupURL
        let backupURL = try XCTUnwrap(migrationBackupURL)
        let backup = try SQLiteConnection(url: backupURL, readOnly: true)
        let version = try backup.prepare("PRAGMA user_version")
        XCTAssertTrue(try version.step()); XCTAssertEqual(version.integer(at: 0), 1)
        let human = try backup.prepare("SELECT id FROM culling_annotation WHERE id='wal-human'")
        XCTAssertTrue(try human.step()); XCTAssertEqual(human.text(at: 0), "wal-human")
        let newVersion = try old.prepare("PRAGMA user_version")
        XCTAssertTrue(try newVersion.step()); XCTAssertEqual(newVersion.integer(at: 0), 2)
    }

    func testReadOnlyFailureLeavesManualSelectionsAndRevisionUnchanged() async throws {
        let directory = try Directory(), store = try CullingStore(url: directory.database)
        let batch = try await store.createBatch(name: "batch", assets: [asset("a"), asset("b")])
        _ = try await store.applySelection(batchID: batch.id, targets: [selectionTarget("a")], override: .include)
        let before = try await store.loadSelectionState(batchID: batch.id)
        try await store.selectionFaultSQL("PRAGMA query_only=ON")
        do {
            _ = try await store.applySelection(batchID: batch.id,
                targets: [selectionTarget("a", revision: 1), selectionTarget("b")], override: .exclude)
            XCTFail("Read-only storage must not report success")
        } catch let error as SQLiteFailure { XCTAssertTrue(error.message.contains("readonly")) }
        try await store.selectionFaultSQL("PRAGMA query_only=OFF")
        let after = try await store.loadSelectionState(batchID: batch.id)
        XCTAssertEqual(after.records, before.records)
        XCTAssertEqual(after.control.revision, before.control.revision)
        XCTAssertEqual(after.evaluation.selectedIDs, ["a"])
    }

    func testSQLiteFullDuringDecisionEventRollsBackWholeSelectionTransaction() async throws {
        let directory = try Directory(), store = try CullingStore(url: directory.database)
        let batch = try await store.createBatch(name: "batch", assets: [asset("a"), asset("b")])
        _ = try await store.applySelection(batchID: batch.id, targets: [selectionTarget("a")], override: .include)
        let before = try await store.loadSelectionState(batchID: batch.id)
        try await store.selectionFaultSQL("""
            CREATE TABLE selection_fault_pressure(payload BLOB);
            CREATE TRIGGER selection_fault_full BEFORE INSERT ON culling_decision_event BEGIN
                INSERT INTO selection_fault_pressure VALUES (zeroblob(1048576));
            END;
            """)
        try await store.limitSelectionFaultDatabasePages()
        do {
            _ = try await store.applySelection(batchID: batch.id,
                targets: [selectionTarget("a", revision: 1), selectionTarget("b")], override: .exclude,
                operationID: "disk-full-operation")
            XCTFail("A full database must roll back the entire selection operation")
        } catch let error as SQLiteFailure { XCTAssertTrue(error.message.contains("full")) }
        try await store.selectionFaultSQL("DROP TRIGGER selection_fault_full; PRAGMA max_page_count=1073741823;")
        let after = try await store.loadSelectionState(batchID: batch.id)
        XCTAssertEqual(after.records, before.records)
        XCTAssertEqual(after.control.revision, before.control.revision)
        _ = try await store.applySelection(batchID: batch.id,
            targets: [selectionTarget("a", revision: 1), selectionTarget("b")], override: .exclude,
            operationID: "disk-full-operation")
        let recovered = try await store.loadSelectionState(batchID: batch.id)
        XCTAssertTrue(recovered.evaluation.selectedIDs.isEmpty)
        XCTAssertEqual(recovered.records["a"]?.manualRevision, 2)
        XCTAssertEqual(recovered.records["b"]?.manualRevision, 1)
    }

    private func enable(_ store: CullingStore, _ batchID: String) async throws -> CullingComparisonControl {
        var control = try await store.loadSelectionState(batchID: batchID).control
        control.automaticSuggestionsEnabled = true; control.automaticAlternativesEnabled = true
        return try await store.saveComparisonControl(batchID: batchID, control: control, expectedRevision: control.revision)
    }
    private func start(_ store: CullingStore, _ batchID: String, scope: String = "scope") async throws -> CullingStoredComparisonRun {
        try await store.startComparisonRun(batchID: batchID, scopeID: scope, sourceFingerprints: ["a": "v1", "b": "v1"],
            inputRevision: "input", payload: Data(), requestLimit: 6, foreground: false, expectedConstraintRevision: 0)
    }
    private func selectionTarget(_ id: String, revision: Int64 = 0) -> CullingSelectionTarget {
        CullingSelectionTarget(assetID: id, sourceFingerprint: "v1", expectedManualRevision: revision, verifiedSourceFingerprint: "v1")
    }
    private func item(_ id: String, grade: Int = 4) -> CullingItem {
        CullingItem(asset: CullingAssetSnapshot(asset(id)), annotation: CullingAnnotation(), review: CullingReview(),
            suggestion: CullingSuggestion(sourceFingerprint: "v1", grade: grade, reason: "test", method: "test"), isAvailable: true)
    }
    private func edge(_ a: String, _ b: String) -> CullingReplacementEdge {
        CullingReplacementEdge(keeperID: a, alternativeID: b, sourceFingerprints: [a: "v1", b: "v1"],
            evidenceRevision: "pixels", requestIDs: ["one", "two"], reason: "equivalent")
    }
    private func asset(_ id: String, fingerprint: String = "v1") -> MediaAssetRecord {
        MediaAssetRecord(id: id, rootID: "root", relativePath: id + ".jpg", standardizedPath: "/" + id + ".jpg", fileSize: 100,
            modificationDate: Date(timeIntervalSince1970: 1), durationMS: 0, videoTrackCount: 0, audioTrackCount: 0,
            isPlayable: true, fingerprint: fingerprint, status: .ready, errorMessage: nil,
            firstSeenAt: Date(timeIntervalSince1970: 1), lastSeenAt: Date(timeIntervalSince1970: 1), mediaKind: .image)
    }
    private final class Directory {
        let url = FileManager.default.temporaryDirectory.appending(path: "CullingSelectionTests-" + UUID().uuidString)
        var database: URL { url.appending(path: "culling.sqlite") }
        init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: url) }
    }
}

private extension CullingStore {
    func selectionFaultSQL(_ sql: String) throws { try connection.execute(sql) }
    func limitSelectionFaultDatabasePages() throws {
        let statement = try connection.prepare("PRAGMA page_count")
        guard try statement.step() else { throw SQLiteFailure(operation: "fault setup", message: "no page count") }
        try connection.execute("PRAGMA max_page_count=\(statement.integer(at: 0))")
    }
}
