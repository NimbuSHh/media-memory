import Foundation
@testable import MediaMemoryApp
@testable import MediaMemoryCore
import XCTest

@MainActor
final class CullingJointWorkflowTests: XCTestCase {
    func testCheckingGroupSelectsItsVisibleMembersWithoutStartingAnalysis() {
        let model = model([item("a"), item("b"), item("c"), item("d")])
        model.groupingSnapshot = .init(groups: [group(["a", "b"], id: "first"), group(["c", "d"], id: "second")],
            orderedAssetIDs: ["a", "b", "c", "d"])
        model.updateGroups()
        model.showSimilarityGroups()
        XCTAssertTrue(model.selectedItems.isEmpty)
        model.toggleGroupSelection(["a", "b"])
        XCTAssertTrue(model.isSimilarityGroupList)
        XCTAssertEqual(Set(model.selectedItems.map(\.id)), ["a", "b"])
        XCTAssertNil(model.comparisonTask)
        XCTAssertEqual(model.mode, "grid")
        model.view.search = "c"
        XCTAssertTrue(model.selectedItems.isEmpty, "A hidden group must not remain a bulk-operation target")
        model.view.search = ""
        model.toggleGroupSelection(["a", "b"])
        XCTAssertTrue(model.selectedItems.isEmpty)
        model.stop()
    }

    func testFinishedScoresDoNotClaimUnfinishedComparisonsAreComplete() throws {
        let model = model([item("a", score: 3), item("b", score: 3)])
        var run = try run(model)
        run.status = .paused
        model.comparisonRuns = [try stored(run)]
        XCTAssertEqual(model.pendingAnalysisCount, 0)
        XCTAssertEqual(model.unfinishedComparisonCount, 1)
        XCTAssertTrue(model.analysisSummaryDetail.contains("分析暂停或未成功"))
        model.view.automaticAnalysisPaused = true
        XCTAssertTrue(model.analysisSummaryDetail.contains("已暂停"))
        model.groupingProgress = "正在按场景整理照片"
        XCTAssertEqual(model.analysisSummaryDetail, model.groupingProgress)
        model.groupingProgress = nil; model.view.automaticAnalysisPaused = false
        model.comparisonProgress = "比较 2 张"
        XCTAssertEqual(model.analysisSummaryDetail, model.comparisonProgress)
        model.comparisonProgress = nil; run.status = .completed
        model.comparisonRuns = [try stored(run)]
        XCTAssertTrue(model.analysisSummaryDetail.contains("本次处理已完成"))
    }

    func testUncomparedGroupUsesAbsoluteScoresOnlyAsPreview() {
        let model = model([item("a", score: 2), item("b", score: 4), item("c")])
        let summary = model.groupRecommendation(in: ["a", "b", "c"])
        XCTAssertEqual(summary.previewIDs, ["b", "a"])
        XCTAssertTrue(summary.candidateIDs.isEmpty)
        XCTAssertFalse(summary.hasRun)
        XCTAssertFalse(summary.isComplete)
        XCTAssertTrue(summary.detail.contains("尚非组内首选"))
        XCTAssertNil(model.preferredDisplayID(in: ["a", "b", "c"]))
        XCTAssertNil(model.recommendationBadge(for: model.itemIndex["b"]!))
        XCTAssertTrue(model.selectionEvaluation.selectedIDs.isEmpty)
    }

    func testPartialCandidateIsVisibleButNeverLabelledFinal() throws {
        let model = model([item("a"), item("b"), item("c")])
        var run = try run(model)
        run.primaryCandidates = ["b"]; run.distinctMomentIDs = ["c"]
        run.status = .partial; run.reason = "budgetExhausted"
        model.comparisonRuns = [try stored(run)]
        let summary = model.groupRecommendation(in: ["a", "b", "c"])
        XCTAssertEqual(summary.candidateIDs, ["b"])
        XCTAssertEqual(summary.previewIDs, ["b"])
        XCTAssertEqual(summary.distinctIDs, ["c"])
        XCTAssertFalse(summary.isComplete)
        XCTAssertTrue(summary.canContinue)
        XCTAssertEqual(summary.analysisActionTitle, "继续分析")
        XCTAssertEqual(model.recommendationBadge(for: model.itemIndex["b"]!), "当前候选")
        XCTAssertEqual(model.recommendationBadge(for: model.itemIndex["c"]!), "不同瞬间 · 可共同保留")
    }

    func testCompletedExplicitResultRemainsVisibleWithAutomaticSchedulingOff() throws {
        let model = model([item("a", score: 2), item("b", score: 2)])
        model.selectionState?.control.automaticSuggestionsEnabled = false
        var run = try run(model)
        run.primaryCandidates = ["b"]; run.status = .completed; run.searchComplete = true
        model.comparisonRuns = [try stored(run)]
        let summary = model.groupRecommendation(in: ["a", "b"])
        XCTAssertTrue(summary.isComplete)
        XCTAssertNil(summary.analysisActionTitle)
        XCTAssertEqual(summary.previewIDs, ["b"])
        XCTAssertEqual(model.preferredDisplayID(in: ["a", "b"]), "b")
        XCTAssertEqual(model.recommendationBadge(for: model.itemIndex["b"]!), "组内首选")
        XCTAssertEqual(model.itemIndex["b"]?.currentGrade, 2, "Relative first choice must not promote absolute stars")
        XCTAssertTrue(model.selectionEvaluation.selectedIDs.isEmpty, "Showing a candidate must not make a human selection")
    }

    func testManualExclusionAndDeleteRatingRemoveCandidatesWithoutRewritingResults() throws {
        var deleted = item("b", score: 4)
        deleted.annotation = .init(grade: -1, sourceFingerprint: "v1", manualGradeOverride: true)
        let model = model([item("a", score: 4), deleted, item("c", score: 3)])
        model.selectionState?.records["a"] = .init(assetID: "a", sourceFingerprint: "v1", override: .exclude)
        var run = try run(model)
        run.primaryCandidates = ["a", "b"]; run.distinctMomentIDs = ["c"]
        run.status = .completed; run.searchComplete = true
        model.comparisonRuns = [try stored(run)]
        let summary = model.groupRecommendation(in: ["a", "b", "c"])
        XCTAssertTrue(summary.isComplete)
        XCTAssertTrue(summary.candidateIDs.isEmpty)
        XCTAssertEqual(summary.previewIDs, ["c"])
        XCTAssertEqual(summary.distinctIDs, ["c"])
        XCTAssertNil(model.preferredDisplayID(in: ["a", "b", "c"]))
        XCTAssertEqual(model.comparisonRun(model.comparisonRuns[0])?.primaryCandidates, ["a", "b"])
        XCTAssertEqual(model.selectionState?.records["a"]?.override, .exclude)
        XCTAssertEqual(model.itemIndex["b"]?.currentGrade, -1)
    }

    func testChangedGroupRevisionAndSourceDoNotDisplayOldWinner() throws {
        let model = model([item("a"), item("b")])
        var run = try run(model)
        run.primaryCandidates = ["b"]; run.status = .completed; run.searchComplete = true
        var old = try stored(run)
        old.inputRevision = "previous-group-revision"
        model.comparisonRuns = [old]
        XCTAssertFalse(model.groupRecommendation(in: ["a", "b"]).hasRun)
        old = try stored(run); old.sourceFingerprints["b"] = "previous-source"
        model.comparisonRuns = [old]
        XCTAssertTrue(model.groupRecommendation(in: ["a", "b"]).candidateIDs.isEmpty)
        old = try stored(run); old.status = .stale
        model.comparisonRuns = [old]
        XCTAssertFalse(model.groupRecommendation(in: ["a", "b"]).isComplete)
    }

    func testRunCacheIsLazyAndInvalidatesChangedPayloadsAndSupersededRuns() throws {
        let model = model([item("a"), item("b")])
        var original = try run(model)
        var journal = try stored(original)
        model.comparisonRuns = [journal]
        XCTAssertTrue(model.decodedComparisonRuns.isEmpty)
        XCTAssertEqual(model.comparisonRun(journal)?.primaryCandidates, original.primaryCandidates)
        XCTAssertEqual(model.decodedComparisonRuns.count, 1)
        journal.generation += 1
        journal.status = .paused
        model.comparisonRuns = [journal]
        XCTAssertEqual(model.comparisonRun(journal)?.generation, journal.generation)
        XCTAssertEqual(model.comparisonRun(journal)?.status, .paused)
        original.primaryCandidates = ["b"]
        journal.payload = try JSONEncoder().encode(original)
        model.comparisonRuns = [journal]
        XCTAssertTrue(model.decodedComparisonRuns.isEmpty)
        XCTAssertEqual(model.comparisonRun(journal)?.primaryCandidates, ["b"])
        journal.status = .stale
        model.comparisonRuns = [journal]
        XCTAssertTrue(model.decodedComparisonRuns.isEmpty)
        XCTAssertNil(model.storedComparison(for: ["a", "b"]))
    }

    func testStoredPausedStatusOverridesQueuedJournal() throws {
        let model = model([item("a"), item("b")])
        let run = try run(model)
        var journal = try stored(run)
        journal.status = .paused; journal.generation = 9; journal.reason = "paused"
        model.comparisonRuns = [journal]
        let summary = model.groupRecommendation(in: ["a", "b"])
        XCTAssertFalse(summary.isRunning)
        XCTAssertTrue(summary.canContinue)
        XCTAssertEqual(model.comparisonRun(journal)?.status, .paused)
        XCTAssertEqual(model.comparisonRun(journal)?.generation, 9)
    }

    func testCompletedWindowsNeverClaimWholeGroupWinner() throws {
        let ids = (0..<121).map { String(format: "%03d", $0) }
        let model = model(ids.map { item($0) })
        let snapshot = try XCTUnwrap(model.groupingSnapshot)
        let scopes = CullingGrouping.comparisonScopes(for: snapshot.groups[0], constraintRevision: snapshot.constraintRevision)
        model.comparisonRuns = try scopes.map { scope in
            var run = try CullingComparisonRun(scopeID: scope.id, scopeRevision: scope.revision,
                memberIDs: scope.memberIDs, sourceFingerprints: scope.sourceFingerprints)
            run.primaryCandidates = [scope.memberIDs[0]]; run.status = .completed; run.searchComplete = true
            return try stored(run)
        }
        let summary = model.groupRecommendation(in: ids)
        XCTAssertEqual(summary.completedScopes, 3)
        XCTAssertEqual(summary.totalScopes, 3)
        XCTAssertFalse(summary.isComplete)
        XCTAssertEqual(summary.candidateIDs, ["000", "058", "116"])
        XCTAssertTrue(summary.detail.contains("尚无整组首选"))
        XCTAssertNil(model.preferredDisplayID(in: ids))
        XCTAssertEqual(model.recommendationBadge(for: model.itemIndex["058"]!), "分段候选")
        model.showGroupCandidate("058")
        XCTAssertEqual(model.current?.id, "058")
        XCTAssertEqual(model.focusedComparisonScope?.id, scopes[1].id)
        XCTAssertEqual(model.mode, "single")
        XCTAssertNil(model.compareID)
        model.setMode("compare")
        XCTAssertNotEqual(model.compareID, "058")
        XCTAssertTrue(scopes[1].memberIDs.contains(model.compareID ?? ""), "The second photo must come from the selected candidate's comparison window")
        model.stop()
    }

    func testOpeningGroupNeverResumesPausedAnalysis() throws {
        let ids = (0..<121).map { String(format: "%03d", $0) }
        let model = model(ids.map { item($0) })
        let snapshot = try XCTUnwrap(model.groupingSnapshot)
        let scopes = CullingGrouping.comparisonScopes(for: snapshot.groups[0], constraintRevision: snapshot.constraintRevision)
        model.comparisonRuns = try scopes.enumerated().map { index, scope in
            var run = try CullingComparisonRun(scopeID: scope.id, scopeRevision: scope.revision,
                memberIDs: scope.memberIDs, sourceFingerprints: scope.sourceFingerprints)
            run.primaryCandidates = [scope.memberIDs[0]]
            run.status = index == 1 ? .paused : .completed; run.searchComplete = index != 1
            return try stored(run)
        }
        let before = model.comparisonRuns
        model.showGroupRecommendation(ids)
        XCTAssertEqual(model.mode, "grid")
        XCTAssertNil(model.compareID)
        XCTAssertEqual(model.comparisonRuns.map(\.payload), before.map(\.payload))
        XCTAssertEqual(model.comparisonRuns.map(\.generation), before.map(\.generation))
        XCTAssertNil(model.comparisonTask)
        model.stop()
    }

    func testOpeningCandidateIsSingleAndComparisonRequiresExplicitAction() throws {
        let model = model([item("a"), item("b"), item("c")])
        var run = try run(model)
        run.primaryCandidates = ["b", "c"]; run.status = .completed; run.searchComplete = true
        model.comparisonRuns = [try stored(run)]
        model.showGroupCandidate("c")
        XCTAssertEqual(model.mode, "single")
        XCTAssertEqual(model.current?.id, "c")
        XCTAssertNil(model.compareID)
        XCTAssertNil(model.view.comparisonAssetID)
        XCTAssertNil(model.comparisonTask)
        model.setMode("compare")
        XCTAssertEqual(model.mode, "compare")
        XCTAssertEqual(model.compareID, "b")
        XCTAssertNil(model.comparisonTask)
        XCTAssertTrue(model.selectionEvaluation.selectedIDs.isEmpty)
        // The summary uses select in an existing comparison; selecting its right
        // photo must swap sides instead of displaying the same photo twice.
        model.select("b")
        XCTAssertEqual(model.current?.id, "b")
        XCTAssertEqual(model.compareID, "c")
        model.stop()
    }

    func testCurrentStandaloneAndJointScoresAreReusedAndOnlyMissingRowsNeedFallback() {
        let model = model([item("old", score: 4), item("joint", score: 3, engine: CullingAutoAnalyzer.jointEngineVersion), item("missing")])
        XCTAssertFalse(model.needsInitialAnalysis(model.itemIndex["old"]!))
        XCTAssertFalse(model.needsInitialAnalysis(model.itemIndex["joint"]!))
        XCTAssertEqual(model.nextAnalysisWork(preferDetails: false)?.ids, ["missing"])
        XCTAssertEqual(model.scopeSuggestionCount, 2)
        model.view.automaticReanalysisIDs = ["joint"]
        XCTAssertTrue(model.needsInitialAnalysis(model.itemIndex["joint"]!), "An explicit reanalysis request still wins over score reuse")
    }

    func testFinishedDisagreementRemainsReviewableWithoutCreatingAnotherRun() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("culling-browse-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CullingStore(url: root.appendingPathComponent("culling.sqlite"))
        let batch = try await store.createBatch(name: "fixture", assets: [asset("a"), asset("b")])
        let model = CullingViewModel(); model.store = store; model.batch = try await store.loadBatch(id: batch.id)
        let snapshot = CullingGroupingSnapshot(groups: [group(["a", "b"])], orderedAssetIDs: ["a", "b"])
        try await store.saveGroupingSnapshot(batchID: batch.id, snapshot: snapshot, expectedConstraintRevision: 0)
        try await model.reloadSelection()
        model.updateGroups()
        let scope = try XCTUnwrap(CullingGrouping.comparisonScopes(in: snapshot).first)
        try await model.enqueueComparison(scope: scope, manual: false, explicit: true)
        var run = try XCTUnwrap(model.comparisonRuns.first.flatMap(model.comparisonRun))
        for winner in ["a", "b"] {
            let plan = try XCTUnwrap(run.nextPlan())
            let request = CullingComparisonRequest(memberIDs: plan.memberIDs, aliases: ["a": "p1", "b": "p2"],
                mode: plan.mode, images: plan.memberIDs.map { .init(assetID: $0, renderingRevision: "r", pixelDigest: $0) },
                contextRevision: "fixture", pairedRequestID: plan.pairedRequestID)
            let response = CullingComparisonResponse(inputIDs: plan.memberIDs,
                assessments: plan.memberIDs.map { .init(id: $0) }, primaryCandidates: [winner],
                relations: [.init(a: "a", b: "b", verdict: .preferred, preferredID: winner,
                    evidenceRefs: plan.memberIDs.enumerated().map { .init(id: $0.element, imageIndex: $0.offset, region: [0, 0, 1, 1]) },
                    reason: "synthetic disagreement")])
            try run.dispatch(request)
            _ = try await store.recordComparisonDispatch(runID: run.id, generation: run.generation,
                requestID: request.id, payload: JSONEncoder().encode(run))
            try run.accept(response, requestID: request.id, generation: run.generation)
            _ = try await store.saveComparisonProgress(runID: run.id, generation: run.generation,
                payload: JSONEncoder().encode(run), lastRequestID: request.id,
                status: CullingStoredComparisonStatus(rawValue: run.status.rawValue)!, reason: run.reason,
                preferredIDs: run.primaryCandidates)
        }
        try await model.reloadSelection()
        let before = try await store.loadComparisonRuns(batchID: batch.id)
        XCTAssertTrue(model.comparisonRun(try XCTUnwrap(before.first))?.awaitsUserChoice == true)
        let scheduled = try await model.prepareComparisonAnalysis([scope])
        XCTAssertFalse(scheduled)
        model.view.automaticAnalysisPaused = true
        model.showGroupRecommendation(["a", "b"])
        XCTAssertEqual(model.mode, "grid")
        model.showGroupCandidate("b")
        XCTAssertEqual(model.mode, "single")
        XCTAssertTrue(model.view.automaticAnalysisPaused)
        XCTAssertNil(model.comparisonTask)
        XCTAssertEqual(model.comparisonChoiceCount, 1)
        XCTAssertEqual(model.unfinishedComparisonCount, 0)
        XCTAssertNil(model.groupRecommendation(in: ["a", "b"]).analysisActionTitle)
        model.view.selectedAssetIDs = ["a", "b"]
        model.startManualComparison()
        XCTAssertEqual(model.mode, "compare")
        XCTAssertNil(model.comparisonTask, "Explicit side-by-side browsing must not start AI")
        let after = try await store.loadComparisonRuns(batchID: batch.id)
        XCTAssertEqual(after, before)
        model.stop()
    }

    func testAutomaticEnqueueIncludesUnratedAndLowRatedGroupsAfterGrouping() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("joint-app-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CullingStore(url: root.appendingPathComponent("culling.sqlite"))
        let batch = try await store.createBatch(name: "fixture", assets: ["a", "b", "c", "d"].map(asset))
        for id in ["c", "d"] {
            try await store.saveSuggestion(assetID: id,
                suggestion: .init(sourceFingerprint: "v1", grade: 2, reason: "fixture", method: "test"))
        }
        let model = CullingViewModel(); model.store = store; model.batch = try await store.loadBatch(id: batch.id)
        try await model.reloadSelection()
        XCTAssertNil(model.groupingSnapshot)
        try await model.enqueueAutomaticComparisons()
        var runs = try await store.loadComparisonRuns(batchID: batch.id)
        XCTAssertTrue(runs.isEmpty, "Do not enqueue before grouping establishes the scopes")
        let snapshot = CullingGroupingSnapshot(groups: [group(["a", "b"], id: "unrated"), group(["c", "d"], id: "low")], orderedAssetIDs: ["a", "b", "c", "d"])
        try await store.saveGroupingSnapshot(batchID: batch.id, snapshot: snapshot, expectedConstraintRevision: 0)
        try await model.reloadSelection()
        try await model.enqueueAutomaticComparisons()
        runs = try await store.loadComparisonRuns(batchID: batch.id)
        XCTAssertEqual(Set(runs.map(\.scopeID)), ["unrated", "low"])
        XCTAssertTrue(runs.allSatisfy { $0.usedRequests == 0 }, "Enqueue alone must not call a model")
        try await model.enqueueAutomaticComparisons()
        runs = try await store.loadComparisonRuns(batchID: batch.id)
        XCTAssertEqual(runs.count, 2, "Refreshing must not create duplicate runs")
        model.stop()
        await model.comparisonPauseTask?.value
    }

    func testExplicitMultiScopeResumeKeepsOrderAndDoesNotRegisterDuplicates() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("joint-explicit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CullingStore(url: root.appendingPathComponent("culling.sqlite"))
        let ids = ["a", "b", "c", "d"]
        let batch = try await store.createBatch(name: "fixture", assets: ids.map(asset))
        let snapshot = CullingGroupingSnapshot(groups: [group(["a", "b"], id: "one"), group(["c", "d"], id: "two")],
                                               orderedAssetIDs: ids)
        try await store.saveGroupingSnapshot(batchID: batch.id, snapshot: snapshot, expectedConstraintRevision: 0)
        let model = CullingViewModel(); model.store = store; model.batch = batch
        let scopes = CullingGrouping.comparisonScopes(in: snapshot)
        let scheduled = try await model.prepareComparisonAnalysis(scopes + scopes)
        XCTAssertTrue(scheduled)
        let journals = model.comparisonRuns
        XCTAssertEqual(journals.map(\.scopeID), ["one", "two"])
        let first = try XCTUnwrap(journals.first)
        _ = try await store.pauseComparisonRun(runID: first.id)
        let resumed = try await model.prepareComparisonAnalysis(scopes)
        XCTAssertTrue(resumed)
        let history = try await store.loadComparisonRuns(batchID: batch.id)
        XCTAssertEqual(history.map(\.id), journals.map(\.id))
        XCTAssertEqual(model.comparisonRuns, history)
        XCTAssertTrue(history.allSatisfy { $0.status == .queued && $0.usedRequests == 0 && !$0.usesBatchBudget })
        model.stop()
        await model.comparisonPauseTask?.value
    }

    func testScopedReanalysisOnlyEnqueuesGroupsIntersectingTheSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("joint-scope-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CullingStore(url: root.appendingPathComponent("culling.sqlite"))
        let batch = try await store.createBatch(name: "fixture", assets: ["a", "b", "c", "d"].map(asset))
        let snapshot = CullingGroupingSnapshot(groups: [group(["a", "b"], id: "selected"), group(["c", "d"], id: "outside")], orderedAssetIDs: ["a", "b", "c", "d"])
        try await store.saveGroupingSnapshot(batchID: batch.id, snapshot: snapshot, expectedConstraintRevision: 0)
        let model = CullingViewModel(); model.store = store; model.batch = batch
        model.view.automaticRunIDs = ["a"]
        try await model.reloadSelection()
        try await model.enqueueAutomaticComparisons()
        let runs = try await store.loadComparisonRuns(batchID: batch.id)
        XCTAssertEqual(runs.map(\.scopeID), ["selected"])
        XCTAssertEqual(Set(runs[0].sourceFingerprints.keys), ["a", "b"], "The comparison may use group peers as evidence")
        XCTAssertEqual(model.analysisScopeItems.map(\.id), ["a"], "Group evidence must not broaden the requested scoring scope")
        XCTAssertEqual(model.nextAnalysisWork(preferDetails: false)?.ids, ["a"])
        model.stop()
        await model.comparisonPauseTask?.value
    }

    func testResumePausedAnalysisKeepsSpentBudgetAndDoesNotResumeUnrelatedOrExhaustedRuns() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("joint-resume-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CullingStore(url: root.appendingPathComponent("culling.sqlite"))
        let ids = ["a", "b", "c", "d", "e", "f"]
        let batch = try await store.createBatch(name: "fixture", assets: ids.map(asset))
        let groups = [group(["a", "b"], id: "selected"), group(["c", "d"], id: "outside"), group(["e", "f"], id: "exhausted")]
        let snapshot = CullingGroupingSnapshot(groups: groups, orderedAssetIDs: ids)
        try await store.saveGroupingSnapshot(batchID: batch.id, snapshot: snapshot, expectedConstraintRevision: 0)
        var before: [String: CullingStoredComparisonRun] = [:]
        for group in groups {
            var run = try CullingComparisonRun(scopeID: group.id, scopeRevision: group.signature,
                memberIDs: group.memberIDs, sourceFingerprints: group.sourceFingerprints,
                requestLimit: group.id == "exhausted" ? 1 : 6)
            _ = try await store.startComparisonRun(batchID: batch.id, runID: run.id, scopeID: run.scopeID,
                sourceFingerprints: run.sourceFingerprints, inputRevision: run.scopeRevision,
                payload: JSONEncoder().encode(run), requestLimit: run.budget,
                foreground: false, expectedConstraintRevision: 0)
            if group.id != "outside" {
                let request = CullingComparisonRequest(memberIDs: run.memberIDs,
                    aliases: Dictionary(uniqueKeysWithValues: run.memberIDs.enumerated().map { ($0.element, "p\($0.offset + 1)") }),
                    mode: .decide, images: run.memberIDs.map { .init(assetID: $0, renderingRevision: "fixture", pixelDigest: "fixture-\($0)") },
                    contextRevision: "fixture")
                try run.dispatch(request)
                _ = try await store.recordComparisonDispatch(runID: run.id, generation: run.generation,
                    requestID: request.id, payload: JSONEncoder().encode(run))
            }
            before[group.id] = try await store.pauseComparisonRun(runID: run.id)
        }
        let model = CullingViewModel(); model.store = store; model.batch = batch
        model.view.automaticRunIDs = ["a", "e"]
        try await model.reloadSelection()
        let controlBefore = try XCTUnwrap(model.selectionState?.control)
        XCTAssertEqual(controlBefore.usedRequests, 2)
        try await model.resumePausedAnalysisComparisons()
        let after = Dictionary(uniqueKeysWithValues: model.comparisonRuns.map { ($0.scopeID, $0) })
        let resumed = try XCTUnwrap(after["selected"])
        XCTAssertEqual(resumed.status, .queued)
        XCTAssertEqual(resumed.usedRequests, 1)
        XCTAssertEqual(resumed.requestLimit, 6)
        XCTAssertEqual(resumed.generation, before["selected"]!.generation + 1)
        XCTAssertNil(resumed.pendingRequestID)
        let journal = try JSONDecoder().decode(CullingComparisonRun.self, from: resumed.payload)
        XCTAssertEqual(journal.usedRequests, 1)
        XCTAssertNil(journal.pendingRequest)
        XCTAssertEqual(after["outside"]?.status, .paused)
        XCTAssertEqual(after["outside"]?.generation, before["outside"]?.generation)
        XCTAssertEqual(after["exhausted"]?.status, .paused)
        XCTAssertEqual(after["exhausted"]?.requestLimit, 1)
        XCTAssertEqual(after["exhausted"]?.usedRequests, 1)
        XCTAssertEqual(model.selectionState?.control.usedRequests, controlBefore.usedRequests)
        XCTAssertEqual(model.selectionState?.control.requestLimit, controlBefore.requestLimit)
        XCTAssertEqual(model.selectionState?.control.budgetEpoch, controlBefore.budgetEpoch)
        model.stop()
        await model.comparisonPauseTask?.value
    }

    private func model(_ items: [CullingItem]) -> CullingViewModel {
        let result = CullingViewModel()
        result.batch = CullingBatch(id: "fixture", name: "fixture", purpose: "test", createdAt: Date(), updatedAt: Date(),
            view: CullingViewState(), items: items, completedAt: nil, isComplete: false)
        result.groupingSnapshot = .init(groups: [group(items.map(\.id))], orderedAssetIDs: items.map(\.id))
        result.selectionState = .init(records: [:], evaluation: .init(), control: .init())
        result.capturePositions = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($0.element.id, $0.offset) })
        result.updateGroups()
        return result
    }

    private func run(_ model: CullingViewModel) throws -> CullingComparisonRun {
        let scope = try XCTUnwrap(model.groupingSnapshot?.groups.first)
        return try CullingComparisonRun(scopeID: scope.id, scopeRevision: scope.signature,
            memberIDs: scope.memberIDs, sourceFingerprints: scope.sourceFingerprints)
    }

    private func stored(_ run: CullingComparisonRun) throws -> CullingStoredComparisonRun {
        .init(id: run.id, batchID: "fixture", scopeID: run.scopeID, sourceFingerprints: run.sourceFingerprints,
            analysisEpochs: run.sourceFingerprints.mapValues { _ in 0 }, inputRevision: run.scopeRevision,
            constraintRevision: 0, generation: run.generation, status: CullingStoredComparisonStatus(rawValue: run.status.rawValue)!,
            reason: run.reason, payload: try JSONEncoder().encode(run), requestLimit: run.budget, usedRequests: run.usedRequests,
            foreground: false, budgetSource: .batch, budgetEpoch: "fixture", pendingRequestID: nil,
            activeSeconds: run.activeSeconds, timeLimitSeconds: run.timeBudget, edges: [], preferredIDs: run.primaryCandidates,
            createdAt: Date(), updatedAt: Date())
    }

    private func group(_ ids: [String], id: String = "g") -> CullingPhotoGroup {
        .init(id: id, memberIDs: ids, sourceFingerprints: Dictionary(uniqueKeysWithValues: ids.map { ($0, "v1") }),
            signature: "\(id)-v1", sceneFeatureBased: true)
    }

    private func asset(_ id: String) -> MediaAssetRecord {
        .init(id: id, rootID: "root", relativePath: "\(id).jpg", standardizedPath: "/fixture/\(id).jpg",
            fileSize: 100, modificationDate: Date(timeIntervalSince1970: 1), durationMS: 0,
            videoTrackCount: 0, audioTrackCount: 0, isPlayable: true, fingerprint: "v1", status: .ready,
            errorMessage: nil, firstSeenAt: Date(timeIntervalSince1970: 1), lastSeenAt: Date(timeIntervalSince1970: 1),
            mediaKind: .image, pixelWidth: 1500, pixelHeight: 1000)
    }

    private func item(_ id: String, score: Double? = nil, engine: String = CullingAutoAnalyzer.engineVersion) -> CullingItem {
        let suggestion = score.map { score in
            CullingSuggestion(sourceFingerprint: "v1", grade: Int(score), reason: "fixture", method: "test",
                analysis: CullingAutoReport(score: score, confidence: 0.9, issues: [], strengths: [], ranges: [],
                    reviewRecommended: false, coverage: "fixture", engineVersion: engine,
                    dimensionScores: [score, score, score], assessmentMode: "overview", scoringVersion: CullingScoring.photoVersion))
        }
        return CullingItem(asset: CullingAssetSnapshot(asset(id)), annotation: CullingAnnotation(), review: CullingReview(),
            suggestion: suggestion, isAvailable: true)
    }
}
