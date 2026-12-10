import Foundation
@testable import MediaMemoryCore
import XCTest

final class CullingAutomaticStoreTests: XCTestCase {
    func testLearnedPhotoRoundTripsAlongsideUnchangedOldReportAndPreservesManualGrade() async throws {
        let fixture = try Fixture()
        var photo = CullingAssetSnapshot(asset()); photo.mediaKind = .image
        var oldPhoto = photo; oldPhoto.id = "previous-photo"
        let batch = try await fixture.store.createBatch(name: "新旧评分共存", assets: [photo.mediaAsset, oldPhoto.mediaAsset])
        let current = try tleSuggestion()
        var old = current; old.analysis?.engineVersion = "culling-auto-v6"
        try await fixture.store.saveAutomaticSuggestion(assetID: oldPhoto.id, suggestion: old, verifiedSourceFingerprint: "v1")
        try await save(current, in: fixture.store)
        let connection = try SQLiteConnection(url: fixture.url)
        func oldPayload() throws -> Data {
            let query = try connection.prepare("SELECT payload FROM culling_suggestion WHERE id = 'previous-photo'")
            XCTAssertTrue(try query.step())
            return try XCTUnwrap(query.blob(at: 0))
        }
        let retainedOldBytes = try oldPayload()
        let before = try await loaded(fixture.store, batch.id)
        let targetItem = try XCTUnwrap(before.items.first { $0.id == "asset" })
        _ = try await fixture.store.applyGrade(batchID: batch.id, targets: [target(targetItem)], grade: 5, markReviewed: true)
        let manuallyReviewed = try await loaded(fixture.store, batch.id)
        let annotation = try XCTUnwrap(manuallyReviewed.items.first { $0.id == "asset" }).annotation
        let learned = try CullingAutoAnalyzer.applyingLearnedAesthetic(current,
            learned: .init(modelVersion: CullingLearnedScoring.modelVersion, predictedMean: 0.7))
        try await save(learned, in: fixture.store)

        let reopened = try CullingStore(url: fixture.url)
        let restored = try await loaded(reopened, batch.id)
        let item = try XCTUnwrap(restored.items.first { $0.id == "asset" })
        XCTAssertEqual(item.currentAutoReport, learned.analysis)
        XCTAssertEqual(item.currentAutoReport?.scoringVersion, CullingScoring.learnedVersion)
        XCTAssertEqual(item.currentAutoReport?.learnedAesthetic?.predictedMean, 0.7)
        XCTAssertEqual(item.currentAutoReport?.learnedAesthetic?.modelVersion, CullingLearnedScoring.modelVersion)
        XCTAssertEqual(item.currentAutoReport?.dimensionScores, current.analysis?.dimensionScores)
        XCTAssertEqual(item.currentAutoReport?.comparableScore, learned.analysis?.score)
        XCTAssertEqual(item.currentGrade, 5)
        XCTAssertTrue(item.hasManualGrade)
        XCTAssertTrue(item.isReviewed)
        XCTAssertEqual(item.annotation, annotation)
        let retained = try XCTUnwrap(restored.items.first { $0.id == oldPhoto.id })
        XCTAssertEqual(retained.currentAutoReport, old.analysis)
        XCTAssertNil(retained.currentAutoReport?.learnedAesthetic)
        XCTAssertEqual(retained.currentAutoReport?.scoringVersion, CullingScoring.photoVersion)
        XCTAssertEqual(try oldPayload(), retainedOldBytes, "Loading a new scorer must not rewrite a prior scoring contract")
    }

    func testLearnedPhotoRejectsMissingOrUnknownModelTamperedTotalAndVideoWithoutReplacingStoredResult() async throws {
        let fixture = try Fixture()
        var photo = CullingAssetSnapshot(asset()); photo.mediaKind = .image
        let batch = try await fixture.store.createBatch(name: "整体评分契约", assets: [photo.mediaAsset])
        let valid = try CullingAutoAnalyzer.applyingLearnedAesthetic(tleSuggestion(),
            learned: .init(modelVersion: CullingLearnedScoring.modelVersion, predictedMean: 0.7))
        try await save(valid, in: fixture.store)
        let before = try await loaded(fixture.store, batch.id)
        var invalid: [CullingSuggestion] = []
        var bad = valid; bad.analysis?.learnedAesthetic?.modelVersion = "unknown-model"; invalid.append(bad)
        bad = valid; bad.analysis?.learnedAesthetic?.modelVersion = ""; invalid.append(bad)
        bad = valid; bad.analysis?.learnedAesthetic = nil; invalid.append(bad)
        bad = valid; bad.analysis?.score += 0.01; invalid.append(bad)
        bad = valid; bad.analysis?.scoringVersion = CullingScoring.photoVersion; invalid.append(bad)
        for value in invalid {
            do { try await save(value, in: fixture.store); XCTFail("Invalid learned report replaced a valid stored result") }
            catch CullingStoreError.invalidAutomaticSuggestion { }
        }
        // An absent modelVersion in persisted JSON must not acquire a current
        // version by default, even if the enclosing scoring version is known.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(valid)) as? [String: Any])
        var analysis = try XCTUnwrap(object["analysis"] as? [String: Any])
        var learned = try XCTUnwrap(analysis["learnedAesthetic"] as? [String: Any])
        learned.removeValue(forKey: "modelVersion"); analysis["learnedAesthetic"] = learned; object["analysis"] = analysis
        XCTAssertThrowsError(try JSONDecoder().decode(CullingSuggestion.self,
            from: JSONSerialization.data(withJSONObject: object)))
        let after = try await loaded(CullingStore(url: fixture.url), batch.id)
        XCTAssertEqual(after, before)

        let video = try Fixture()
        let videoBatch = try await video.store.createBatch(name: "视频不使用照片学习评分", assets: [asset()])
        do { try await save(valid, in: video.store); XCTFail("Learned photo score accepted for video") }
        catch CullingStoreError.invalidAutomaticSuggestion { }
        let unchangedVideo = try await loaded(video.store, videoBatch.id)
        XCTAssertNil(unchangedVideo.items[0].suggestion)
    }

    func testMeanProjectionKeepsStoredEvidenceStableAndManualReviewWins() async throws {
        let fixture = try Fixture()
        var photo = CullingAssetSnapshot(asset()); photo.mediaKind = .image
        let batch = try await fixture.store.createBatch(name: "旧记录按新规则展示", assets: [photo.mediaAsset])
        var legacy = suggestion(grade: 5)
        legacy.analysis?.score = 85
        legacy.analysis?.dimensionScores = [4, 4, 4, 4, 4]
        legacy.analysis?.photoCalibration = .init(visionScore: 0.89208984375)
        legacy.analysis?.engineVersion = "culling-auto-v4"
        try await save(legacy, in: fixture.store)
        let connection = try SQLiteConnection(url: fixture.url)
        // Simulate a confirmation written by the previous application version.
        let oldReview = CullingReview(sourceFingerprint: "v1", annotationRevision: 0, revision: 1,
                                      suggestionRevision: legacy.effectiveRevision)
        let insert = try connection.prepare("INSERT INTO culling_review(batch_id, asset_id, payload) VALUES (?, ?, ?)")
        try insert.bind(.text(batch.id), at: 1); try insert.bind(.text("asset"), at: 2)
        try insert.bind(.blob(JSONEncoder().encode(oldReview)), at: 3); _ = try insert.step()
        let first = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(first.items[0].currentAutoReport?.score, 4.1)
        XCTAssertEqual(first.items[0].currentGrade, 4)
        XCTAssertFalse(first.items[0].isReviewed, "A previous automatic confirmation cannot approve the new rule")
        XCTAssertEqual(first.items[0].resultFreshness(engineVersion: CullingAutoAnalyzer.engineVersion), .legacy)
        XCTAssertEqual(first.items[0].resultFreshness(engineVersion: "culling-auto-v5"), .current)
        let reopened = try CullingStore(url: fixture.url)
        let same = try await loaded(reopened, batch.id)
        XCTAssertEqual(same, first)
        _ = try await reopened.applyGrade(batchID: batch.id, targets: same.items.map(target), grade: 5, markReviewed: true)
        let manual = try await loaded(reopened, batch.id)
        XCTAssertEqual(manual.items[0].currentGrade, 5)
        XCTAssertTrue(manual.items[0].isReviewed)
        XCTAssertEqual(manual.items[0].currentAutoReport?.score, 4.1)
        let query = try connection.prepare("SELECT payload FROM culling_suggestion WHERE id = 'asset'")
        XCTAssertTrue(try query.step())
        let retained = try JSONDecoder().decode(CullingSuggestion.self, from: XCTUnwrap(query.blob(at: 0)))
        XCTAssertEqual(retained, legacy, "Read-time conversion must preserve the original report")
    }

    func testMeanReportRejectsTamperingAndRoundTrips() async throws {
        let fixture = try Fixture()
        var photo = CullingAssetSnapshot(asset()); photo.mediaKind = .image
        let batch = try await fixture.store.createBatch(name: "统一量程", assets: [photo.mediaAsset])
        var legacy = suggestion(grade: 5)
        legacy.analysis?.score = 85; legacy.analysis?.dimensionScores = [4,4,4,4,4]
        legacy.analysis?.photoCalibration = .init(visionScore: 0.89208984375)
        let valid = CullingScoring.updatingLegacy(legacy)
        try await save(valid, in: fixture.store)
        let before = try await loaded(fixture.store, batch.id)
        var values: [CullingSuggestion] = []
        var bad = valid; bad.analysis?.score = 4.2; values.append(bad)
        bad = valid; bad.analysis?.overallScore = 4.7; values.append(bad)
        bad = valid; bad.analysis?.dimensionScores = nil; values.append(bad)
        bad = valid; bad.analysis?.scoringVersion = "future"; values.append(bad)
        bad = valid; bad.grade = 5; values.append(bad)
        bad = valid; bad.analysis?.scoringVersion = nil; bad.analysis?.dimensionScores = nil; values.append(bad)
        for value in values {
            do { try await save(value, in: fixture.store); XCTFail("Invalid mean report accepted") }
            catch CullingStoreError.invalidAutomaticSuggestion { }
        }
        let reopened = try CullingStore(url: fixture.url)
        let after = try await loaded(reopened, batch.id)
        XCTAssertEqual(after, before)
        XCTAssertEqual(after.items[0].currentAutoReport?.scoringVersion, CullingScoring.version)
        XCTAssertEqual(after.items[0].currentAutoReport?.overallScore, 4.6)
    }

    func testNewPhotoDimensionsPersistWithoutReinterpretingOldReportsOrVideo() async throws {
        let fixture = try Fixture()
        var photo = CullingAssetSnapshot(asset()); photo.mediaKind = .image
        let batch = try await fixture.store.createBatch(name: "新照片子分", assets: [photo.mediaAsset])
        var value = suggestion(grade: 4)
        value.analysis?.dimensionScores = [3.5,4.5,3]
        value.analysis?.photoCalibration = .init(visionScore: 0.525)
        value.analysis?.overallScore = 3.1
        value.analysis?.scoringVersion = CullingScoring.photoVersion
        value.analysis?.engineVersion = CullingAutoAnalyzer.engineVersion
        value.analysis?.score = 3.53
        try await save(value, in: fixture.store)
        let reopened = try CullingStore(url: fixture.url)
        let before = try await loaded(reopened, batch.id)
        XCTAssertEqual(before.items[0].currentAutoReport?.dimensionScores, [3.5,4.5,3])
        XCTAssertEqual(before.items[0].currentAutoReport?.score, 3.53)
        XCTAssertEqual(before.items[0].resultFreshness(engineVersion: CullingAutoAnalyzer.engineVersion), .current)
        var invalid = value; invalid.analysis?.dimensionScores = [3.5,4,4.5,4,3]
        do { try await save(invalid, in: reopened); XCTFail("Five values mislabelled as T/L/E") }
        catch CullingStoreError.invalidAutomaticSuggestion { }
        invalid = value; invalid.analysis?.score = 3.52
        do { try await save(invalid, in: reopened); XCTFail("Incorrect rounded mean accepted") }
        catch CullingStoreError.invalidAutomaticSuggestion { }
        let after = try await loaded(reopened, batch.id)
        XCTAssertEqual(after, before)
        let video = try Fixture()
        _ = try await video.store.createBatch(name: "video", assets: [asset()])
        do { try await save(value, in: video.store); XCTFail("Photo scoring applied to video") }
        catch CullingStoreError.invalidAutomaticSuggestion { }
    }

    func testPhotoCalibrationPersistsAndTamperedScoresCannotReplaceTheResult() async throws {
        let fixture = try Fixture()
        var photo = CullingAssetSnapshot(asset()); photo.mediaKind = .image
        let batch = try await fixture.store.createBatch(name: "校准依据", assets: [photo.mediaAsset])
        var valid = suggestion(grade: 4)
        valid.analysis?.dimensionScores = [4, 4, 4, 4, 4]
        valid.analysis?.assessmentMode = "native"
        valid.analysis?.photoCalibration = .init(visionScore: 0.5)
        valid.analysis?.score = 70
        try await save(valid, in: fixture.store)
        let reopened = try CullingStore(url: fixture.url)
        let before = try await loaded(reopened, batch.id)
        XCTAssertEqual(before.items[0].currentAutoReport?.photoCalibration, valid.analysis?.photoCalibration)
        XCTAssertEqual(before.items[0].currentAutoReport?.score, 3.83)
        var invalid: [CullingSuggestion] = []
        var bad = valid; bad.analysis?.score = 71; invalid.append(bad)
        bad = valid; bad.analysis?.photoCalibration?.visionScore = 0.6; invalid.append(bad)
        bad = valid; bad.analysis?.photoCalibration?.version = "unknown"; invalid.append(bad)
        bad = valid; bad.analysis?.dimensionScores = nil; invalid.append(bad)
        for value in invalid {
            do { try await save(value, in: reopened); XCTFail("Inconsistent calibration must fail") }
            catch CullingStoreError.invalidAutomaticSuggestion { }
        }
        let after = try await loaded(reopened, batch.id)
        XCTAssertEqual(after, before)

        let videoFixture = try Fixture()
        _ = try await videoFixture.store.createBatch(name: "视频不校准", assets: [asset()])
        do { try await save(valid, in: videoFixture.store); XCTFail("Photo calibration cannot be attached to video") }
        catch CullingStoreError.invalidAutomaticSuggestion { }
    }

    func testResetDeletesEntireReportAndQueuesAcrossBatchesAndSurvivesReopen() async throws {
        let fixture = try Fixture()
        let first = try await fixture.store.createBatch(name: "重分析", assets: [asset()])
        let second = try await fixture.store.createBatch(name: "共享素材", assets: [asset()])
        var automatic = suggestion(ranges: [range("old-range")])
        automatic.analysis?.issues = [CullingIssue(code: "detail_review_pending", title: "待检查", detail: "旧问题",
                                                  severity: "warning", confidence: 0.8)]
        automatic.analysis?.perceptualHash = 123
        automatic.analysis?.luminanceVariance = 0.2
        try await save(automatic, in: fixture.store)
        for batch in [first, second] {
            let current = try await loaded(fixture.store, batch.id)
            _ = try await fixture.store.markReviewed(batchID: batch.id, targets: current.items.map(target))
            _ = try await fixture.store.finishBatch(id: batch.id)
            var view = batch.view
            view.automaticReanalysisIDs = ["asset"]
            view.automaticDetailIDs = ["asset"]
            view.automaticAnalysisPaused = true
            try await fixture.store.saveView(batchID: batch.id, view: view)
        }
        let old = try await loaded(fixture.store, first.id)
        _ = try await fixture.store.resetAutomaticAnalysis(batchID: first.id, targets: old.items.map(target))
        let reopened = try CullingStore(url: fixture.url)
        for batch in [first, second] {
            let reset = try await loaded(reopened, batch.id)
            let item = reset.items[0]
            XCTAssertNil(item.suggestion)
            XCTAssertNil(item.currentAutoReport)
            XCTAssertNil(item.currentGrade)
            XCTAssertNil(item.currentSuggestionRevision)
            XCTAssertTrue(item.currentRanges.isEmpty)
            XCTAssertEqual(item.resultFreshness(engineVersion: "test-1"), .missing)
            XCTAssertFalse(item.isReviewed)
            XCTAssertNil(item.review.suggestionRevision)
            XCTAssertFalse(reset.isComplete)
            XCTAssertNil(reset.completedAt)
            XCTAssertTrue(reset.view.automaticReanalysisIDs.isEmpty)
            XCTAssertTrue(reset.view.automaticDetailIDs.isEmpty)
            XCTAssertTrue(reset.view.automaticAnalysisPaused)
        }
        // Identical reruns must establish fresh range/revision identities after a reset.
        var rerun = automatic
        rerun.revision = nil
        rerun.analysis?.ranges = [range("new-range")]
        try await save(rerun, in: reopened)
        let updated = try await loaded(reopened, first.id)
        XCTAssertNotEqual(updated.items[0].currentSuggestionRevision, old.items[0].currentSuggestionRevision)
        XCTAssertEqual(updated.items[0].currentRanges.first?.id, "new-range")
        XCTAssertFalse(updated.items[0].isReviewed)
    }

    func testResetPreservesManualDecisionsAndUnselectedResults() async throws {
        let fixture = try Fixture()
        var other = CullingAssetSnapshot(asset()); other.id = "other"
        let batch = try await fixture.store.createBatch(name: "选择范围", assets: [asset(), other.mediaAsset])
        try await save(suggestion(), in: fixture.store)
        try await fixture.store.saveAutomaticSuggestion(assetID: "other", suggestion: suggestion(), verifiedSourceFingerprint: "v1")
        var current = try await loaded(fixture.store, batch.id)
        _ = try await fixture.store.saveRange(batchID: batch.id, target: target(current.items[0]), range: range("manual"))
        current = try await loaded(fixture.store, batch.id)
        _ = try await fixture.store.applyGrade(batchID: batch.id, targets: [target(current.items[0])], grade: 5, markReviewed: true)
        var view = batch.view; view.automaticDetailIDs = ["asset", "other"]
        view.automaticFailures = [
            "asset": .init(sourceFingerprint: "v1", stage: "details", message: "旧失败"),
            "other": .init(sourceFingerprint: "v1", stage: "details", message: "其他失败")
        ]
        view.selectedAssetID = "asset"; view.comparisonAssetID = "other"
        view.presentationMode = "compare"
        try await fixture.store.saveView(batchID: batch.id, view: view)
        let before = try await loaded(fixture.store, batch.id)
        let reset = try await fixture.store.resetAutomaticAnalysis(batchID: batch.id, targets: [target(before.items[0])])
        XCTAssertNil(reset.items[0].suggestion)
        XCTAssertEqual(reset.items[0].annotation, before.items[0].annotation)
        XCTAssertEqual(reset.items[0].review, before.items[0].review)
        XCTAssertEqual(reset.items[0].currentGrade, 5)
        XCTAssertEqual(reset.items[0].currentRanges, [range("manual")])
        XCTAssertTrue(reset.items[0].isReviewed)
        XCTAssertEqual(reset.items[1], before.items[1])
        XCTAssertEqual(reset.view.automaticDetailIDs, ["other"])
        let reopened = try await loaded(CullingStore(url: fixture.url), batch.id)
        XCTAssertEqual(reopened.view.automaticRunIDs, ["asset"])
        XCTAssertNil(reopened.view.automaticFailures?["asset"])
        XCTAssertEqual(reopened.view.automaticFailures?["other"]?.message, "其他失败")
        XCTAssertEqual(reopened.view.selectedAssetID, "asset")
        XCTAssertEqual(reopened.view.comparisonAssetID, "other")
        XCTAssertEqual(reopened.view.presentationMode, "compare")
    }

    func testResetRollsBackOnChangedSourceAndAlsoDeletesStaleOrLegacySuggestions() async throws {
        let fixture = try Fixture()
        var other = CullingAssetSnapshot(asset()); other.id = "other"
        let batch = try await fixture.store.createBatch(name: "事务", assets: [asset(), other.mediaAsset])
        try await save(suggestion(), in: fixture.store)
        var legacy = suggestion(); legacy.analysis = nil
        try await fixture.store.saveSuggestion(assetID: "other", suggestion: legacy)
        let before = try await loaded(fixture.store, batch.id)
        var invalid = target(before.items[1]); invalid.sourceFingerprint = "wrong"
        await expect(.sourceChanged("other")) {
            _ = try await fixture.store.resetAutomaticAnalysis(batchID: batch.id, targets: [self.target(before.items[0]), invalid])
        }
        let unchanged = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(unchanged, before)
        try await fixture.store.synchronizeAssets([asset(fingerprint: "v2"), other.mediaAsset])
        let changed = try await loaded(fixture.store, batch.id)
        XCTAssertNotNil(changed.items[0].suggestion)
        XCTAssertNil(changed.items[0].currentAutoReport)
        let reset = try await fixture.store.resetAutomaticAnalysis(batchID: batch.id, targets: changed.items.map(target))
        XCTAssertTrue(reset.items.allSatisfy { $0.suggestion == nil })
    }

    func testCancelledWorkerCannotRestoreReportAfterReset() async throws {
        let fixture = try Fixture()
        let batch = try await fixture.store.createBatch(name: "取消旧任务", assets: [asset()])
        try await save(suggestion(), in: fixture.store)
        let current = try await loaded(fixture.store, batch.id)
        _ = try await fixture.store.resetAutomaticAnalysis(batchID: batch.id, targets: current.items.map(target))
        let store = fixture.store
        let oldReport = suggestion()
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await store.saveAutomaticSuggestion(assetID: "asset", suggestion: oldReport, verifiedSourceFingerprint: "v1")
        }
        do { try await cancelled.value; XCTFail("Cancelled analysis must not restore a deleted report") }
        catch is CancellationError { }
        let reset = try await loaded(fixture.store, batch.id)
        XCTAssertNil(reset.items[0].suggestion)
    }

    func testResultFreshnessSeparatesLegacyNewAndSourceChangesWithoutChangingManualGrade() async throws {
        let fixture = try Fixture()
        let batch = try await fixture.store.createBatch(name: "升级状态", assets: [asset()])
        var current = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(current.items[0].resultFreshness(engineVersion: "new-engine"), .missing)
        try await save(suggestion(), in: fixture.store)
        current = try await loaded(fixture.store, batch.id)
        _ = try await fixture.store.applyGrade(batchID: batch.id, targets: current.items.map(target), grade: 5)
        current = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(current.items[0].resultFreshness(engineVersion: "new-engine"), .legacy)
        XCTAssertEqual(current.items[0].currentGrade, 5)

        var updated = suggestion(grade: 3); updated.analysis?.engineVersion = "new-engine"
        try await save(updated, in: fixture.store)
        current = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(current.items[0].resultFreshness(engineVersion: "new-engine"), .current)
        XCTAssertEqual(current.items[0].currentGrade, 5)
        try await fixture.store.synchronizeAssets([asset(fingerprint: "v2")])
        current = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(current.items[0].resultFreshness(engineVersion: "new-engine"), .missing)
    }

    func testQueuedReanalysisDoesNotCountRetainedResultAsNewEvenAfterRelaunch() async throws {
        let fixture = try Fixture()
        let batch = try await fixture.store.createBatch(name: "重评状态", assets: [asset()])
        try await save(suggestion(), in: fixture.store)
        var view = batch.view; view.automaticReanalysisIDs = ["asset"]; view.automaticAnalysisPaused = true
        try await fixture.store.saveView(batchID: batch.id, view: view)
        let reopened = try CullingStore(url: fixture.url)
        let restored = try await loaded(reopened, batch.id)
        let item = restored.items[0]
        XCTAssertEqual(item.resultFreshness(engineVersion: "test-1",
            reanalysisRequested: restored.view.automaticReanalysisIDs.contains(item.id)), .reanalysisPending)
        XCTAssertEqual(item.currentGrade, 4)
        XCTAssertNotNil(item.currentAutoReport)
        XCTAssertEqual(item.resultFreshness(engineVersion: "test-1", reanalysisRequested: false), .current)
    }

    func testAutomaticGradeBecomesEffectiveWithoutPretendingItWasManuallyReviewed() async throws {
        let fixture = try Fixture()
        let batch = try await fixture.store.createBatch(name: "自动", assets: [asset()])
        let automatic = suggestion(grade: 4, ranges: [range("one")])
        try await save(automatic, in: fixture.store)
        var current = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(current.items[0].currentGrade, 4)
        XCTAssertTrue(current.items[0].isAutomaticGrade)
        XCTAssertFalse(current.items[0].hasManualGrade)
        XCTAssertEqual(current.items[0].annotation.revision, 0)
        XCTAssertEqual(current.items[0].currentRanges, automatic.analysis?.ranges)
        XCTAssertFalse(current.items[0].isReviewed)
        var stale = target(current.items[0]); stale.expectedSuggestionRevision = nil
        await expect(.staleSuggestion("asset")) {
            _ = try await fixture.store.markReviewed(batchID: batch.id, targets: [stale])
        }
        _ = try await fixture.store.markReviewed(batchID: batch.id, targets: current.items.map(target))
        let finished = try await fixture.store.finishBatch(id: batch.id)
        XCTAssertTrue(finished.isComplete)
        try await save(suggestion(grade: 2), in: fixture.store)
        current = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(current.items[0].currentGrade, 2)
        XCTAssertFalse(current.items[0].isReviewed)
        XCTAssertFalse(current.isComplete)
        XCTAssertEqual(current.items[0].annotation.revision, 0)
    }

    func testManualGradeAndReviewTakePrecedenceWhileClearAndResetHaveDifferentMeaning() async throws {
        let fixture = try Fixture()
        let batch = try await fixture.store.createBatch(name: "人工调整", assets: [asset()])
        try await save(suggestion(grade: 4), in: fixture.store)
        var current = try await loaded(fixture.store, batch.id)
        _ = try await fixture.store.applyGrade(batchID: batch.id, targets: current.items.map(target), grade: 5, markReviewed: true)
        _ = try await fixture.store.finishBatch(id: batch.id)
        try await save(suggestion(grade: 2), in: fixture.store)
        current = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(current.items[0].currentGrade, 5)
        XCTAssertTrue(current.items[0].hasManualGrade)
        XCTAssertFalse(current.items[0].isAutomaticGrade)
        XCTAssertTrue(current.isComplete)

        _ = try await fixture.store.applyGrade(batchID: batch.id, targets: current.items.map(target), grade: nil)
        current = try await loaded(fixture.store, batch.id)
        XCTAssertNil(current.items[0].currentGrade)
        XCTAssertTrue(current.items[0].hasManualGrade)
        try await save(suggestion(grade: 3), in: fixture.store)
        current = try await loaded(fixture.store, batch.id)
        XCTAssertNil(current.items[0].currentGrade)
        let reset = try await fixture.store.resetManualGrade(batchID: batch.id, targets: current.items.map(target))
        current = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(current.items[0].currentGrade, 3)
        XCTAssertFalse(current.items[0].hasManualGrade)
        XCTAssertFalse(current.items[0].isReviewed)
        let redo = try await fixture.store.undo(reset)
        try await save(suggestion(grade: 1), in: fixture.store)
        current = try await loaded(fixture.store, batch.id)
        XCTAssertNil(current.items[0].currentGrade)
        _ = try await fixture.store.redo(redo)
        current = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(current.items[0].currentGrade, 1)
        XCTAssertTrue(current.items[0].isAutomaticGrade)
    }

    func testManualRangesDetachFromAutomaticRangesIncludingAnExplicitEmptyList() async throws {
        let fixture = try Fixture()
        let batch = try await fixture.store.createBatch(name: "区间调整", assets: [asset()])
        let original = range("automatic")
        try await save(suggestion(ranges: [original]), in: fixture.store)
        var current = try await loaded(fixture.store, batch.id)
        let manual = range("manual", start: 600, end: 900)
        _ = try await fixture.store.saveRange(batchID: batch.id, target: target(current.items[0]), range: manual)
        try await save(suggestion(grade: 5, ranges: [range("replacement", start: 300, end: 700)]), in: fixture.store)
        current = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(current.items[0].currentRanges, [original, manual])
        XCTAssertEqual(current.items[0].currentGrade, 5)
        XCTAssertFalse(current.items[0].hasManualGrade)
        for rangeID in ["automatic", "manual"] {
            _ = try await fixture.store.removeRange(batchID: batch.id, target: target(current.items[0]), rangeID: rangeID)
            current = try await loaded(fixture.store, batch.id)
        }
        XCTAssertTrue(current.items[0].hasManualRanges)
        XCTAssertTrue(current.items[0].currentRanges.isEmpty)
        XCTAssertEqual(current.items[0].currentAutoReport?.ranges.count, 1)
        let reopened = try CullingStore(url: fixture.url)
        let restored = try await loaded(reopened, batch.id)
        XCTAssertTrue(restored.items[0].currentRanges.isEmpty)
    }

    func testAutomaticRejectionCannotBypassHumanUsableRanges() async throws {
        let fixture = try Fixture()
        let batch = try await fixture.store.createBatch(name: "拒绝冲突", assets: [asset()])
        _ = try await fixture.store.saveRange(batchID: batch.id, target: target(batch.items[0]), range: range("manual"))
        try await save(suggestion(grade: -1), in: fixture.store)
        var current = try await loaded(fixture.store, batch.id)
        XCTAssertNil(current.items[0].currentGrade)
        XCTAssertTrue(current.items[0].automaticGradeConflict)
        XCTAssertEqual(current.items[0].suggestion?.grade, -1)
        XCTAssertEqual(current.items[0].currentRanges.count, 1)
        await expect(.rangeConflict("asset")) {
            _ = try await fixture.store.applyGrade(batchID: batch.id, targets: current.items.map(self.target), grade: -1)
        }
        _ = try await fixture.store.applyGrade(batchID: batch.id, targets: current.items.map(target), grade: -1,
            rejectRangeRevisionOverrides: ["asset": current.items[0].annotation.rangeRevision], markReviewed: true)
        current = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(current.items[0].currentGrade, -1)
        XCTAssertTrue(current.items[0].hasManualGrade)
        XCTAssertTrue(current.items[0].isReviewed)
    }

    func testAutomaticRevisionProtectsRejectConfirmationAndRangeEdits() async throws {
        let fixture = try Fixture()
        let batch = try await fixture.store.createBatch(name: "过期确认", assets: [asset()])
        try await save(suggestion(ranges: [range("old")]), in: fixture.store)
        let old = try await loaded(fixture.store, batch.id)
        let captured = target(old.items[0])
        try await save(suggestion(grade: 2, ranges: [range("new", start: 500, end: 900)]), in: fixture.store)
        await expect(.staleSuggestion("asset")) {
            _ = try await fixture.store.applyGrade(batchID: batch.id, targets: [captured], grade: -1,
                rejectRangeRevisionOverrides: ["asset": 0])
        }
        await expect(.staleSuggestion("asset")) {
            _ = try await fixture.store.saveRange(batchID: batch.id, target: captured, range: self.range("manual"))
        }
        await expect(.staleSuggestion("asset")) {
            _ = try await fixture.store.removeRange(batchID: batch.id, target: captured, rangeID: "old")
        }
        // Even a later report with no ranges cannot silently authorize the old confirmation.
        try await save(suggestion(grade: 3), in: fixture.store)
        await expect(.staleSuggestion("asset")) {
            _ = try await fixture.store.applyGrade(batchID: batch.id, targets: [captured], grade: -1,
                rejectRangeRevisionOverrides: ["asset": 0])
        }
        let unchanged = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(unchanged.items[0].annotation.revision, 0)
    }

    func testUndoRestoresOnlyManualFieldsAndCannotRestoreReviewOfAnOldAutomaticReport() async throws {
        let fixture = try Fixture()
        let batch = try await fixture.store.createBatch(name: "自动与撤销", assets: [asset()])
        try await save(suggestion(grade: 4), in: fixture.store)
        var current = try await loaded(fixture.store, batch.id)
        _ = try await fixture.store.markReviewed(batchID: batch.id, targets: current.items.map(target))
        current = try await loaded(fixture.store, batch.id)
        let manual = try await fixture.store.applyGrade(batchID: batch.id, targets: current.items.map(target), grade: 5, markReviewed: true)
        try await save(suggestion(grade: 2), in: fixture.store)
        current = try await loaded(fixture.store, batch.id)
        let latest = current.items[0].suggestion
        _ = try await fixture.store.undo(manual)
        current = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(current.items[0].suggestion, latest)
        XCTAssertEqual(current.items[0].currentGrade, 2)
        XCTAssertFalse(current.items[0].isReviewed)
        XCTAssertEqual(current.items[0].annotation.revision, 2)
    }

    func testUndoCannotRestoreRejectAgainstNewUnconfirmedAutomaticRanges() async throws {
        let fixture = try Fixture()
        let batch = try await fixture.store.createBatch(name: "撤销与新证据", assets: [asset()])
        try await save(suggestion(grade: 2), in: fixture.store)
        var current = try await loaded(fixture.store, batch.id)
        _ = try await fixture.store.applyGrade(batchID: batch.id, targets: current.items.map(target), grade: -1)
        current = try await loaded(fixture.store, batch.id)
        let manual = try await fixture.store.applyGrade(batchID: batch.id, targets: current.items.map(target), grade: 5)
        try await save(suggestion(ranges: [range("new-evidence")]), in: fixture.store)
        await expect(.staleSuggestion("asset")) { _ = try await fixture.store.undo(manual) }
        current = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(current.items[0].currentGrade, 5)
    }

    func testIdenticalReportRerunPreservesRevisionReviewAndRangeIdentity() async throws {
        let fixture = try Fixture()
        let batch = try await fixture.store.createBatch(name: "重复分析", assets: [asset()])
        try await save(suggestion(ranges: [range("first-id")]), in: fixture.store)
        var current = try await loaded(fixture.store, batch.id)
        _ = try await fixture.store.markReviewed(batchID: batch.id, targets: current.items.map(target))
        let completed = try await fixture.store.finishBatch(id: batch.id)
        let connection = try SQLiteConnection(url: fixture.url)
        try connection.execute("CREATE TRIGGER reject_rewrite BEFORE UPDATE ON culling_suggestion BEGIN SELECT RAISE(ABORT, 'unchanged report must not write'); END;")
        try await save(suggestion(ranges: [range("different-id")]), in: fixture.store)
        current = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(current, completed)
        try connection.execute("DROP TRIGGER reject_rewrite")
        var changed = suggestion(grade: 2)
        changed.revision = completed.items[0].suggestion?.revision
        try await save(changed, in: fixture.store)
        current = try await loaded(fixture.store, batch.id)
        XCTAssertNotEqual(current.items[0].currentSuggestionRevision, completed.items[0].currentSuggestionRevision)
        XCTAssertFalse(current.items[0].isReviewed)
    }

    func testCancelledAutomaticSaveCannotReplaceAnExistingResult() async throws {
        let fixture = try Fixture()
        let batch = try await fixture.store.createBatch(name: "取消后不得写入", assets: [asset()])
        try await save(suggestion(grade: 4), in: fixture.store)
        let before = try await loaded(fixture.store, batch.id)
        let store = fixture.store
        let replacement = suggestion(grade: 1)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await store.saveAutomaticSuggestion(assetID: "asset", suggestion: replacement,
                                                    verifiedSourceFingerprint: "v1")
        }
        do { try await cancelled.value; XCTFail("Cancelled analysis must not publish") }
        catch is CancellationError { }
        let after = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(after, before)
    }

    func testLegacyPayloadsRemainManualAndNewPauseFieldDefaultsToFalse() throws {
        var annotationObject = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(
            CullingAnnotation(grade: 4, sourceFingerprint: "v1", revision: 3))) as? [String: Any])
        annotationObject.removeValue(forKey: "manualGradeOverride")
        annotationObject.removeValue(forKey: "manualRangeOverride")
        annotationObject.removeValue(forKey: "manualRangeSourceFingerprint")
        let annotation = try JSONDecoder().decode(CullingAnnotation.self, from: JSONSerialization.data(withJSONObject: annotationObject))
        var suggestionObject = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(suggestion(grade: 2))) as? [String: Any])
        suggestionObject.removeValue(forKey: "analysis"); suggestionObject.removeValue(forKey: "revision")
        let legacy = try JSONDecoder().decode(CullingSuggestion.self, from: JSONSerialization.data(withJSONObject: suggestionObject))
        let item = CullingItem(asset: CullingAssetSnapshot(asset()), annotation: annotation,
            review: CullingReview(sourceFingerprint: "v1", annotationRevision: 3), suggestion: legacy, isAvailable: true)
        XCTAssertEqual(item.currentGrade, 4)
        XCTAssertTrue(item.hasManualGrade)
        XCTAssertTrue(item.isReviewed)
        XCTAssertNil(legacy.analysis)
        XCTAssertNil(legacy.revision)
        XCTAssertFalse(legacy.effectiveRevision.isEmpty)
        var view = CullingViewState(); view.automaticAnalysisPaused = true
        let encoded = try JSONEncoder().encode(view)
        XCTAssertTrue(try JSONDecoder().decode(CullingViewState.self, from: encoded).automaticAnalysisPaused)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "automaticAnalysisPaused")
        let oldView = try JSONDecoder().decode(CullingViewState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertFalse(oldView.automaticAnalysisPaused)
    }

    func testPendingReanalysisIDsRoundTripAndMissingLegacyFieldDefaultsToEmpty() throws {
        XCTAssertTrue(CullingViewState().automaticReanalysisIDs.isEmpty)
        var view = CullingViewState()
        view.automaticReanalysisIDs = ["photo-1", "video-2"]
        let encoded = try JSONEncoder().encode(view)
        let restored = try JSONDecoder().decode(CullingViewState.self, from: encoded)
        XCTAssertEqual(restored.automaticReanalysisIDs, ["photo-1", "video-2"])
        XCTAssertEqual(restored, view)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "automaticReanalysisIDs")
        let legacy = try JSONDecoder().decode(CullingViewState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertTrue(legacy.automaticReanalysisIDs.isEmpty)
    }

    func testDetailQueueRestoresIndependentlyOfReanalysisAndDefaultsEmptyForLegacyViews() async throws {
        XCTAssertTrue(CullingViewState().automaticDetailIDs.isEmpty)
        let fixture = try Fixture()
        let batch = try await fixture.store.createBatch(name: "两类恢复队列", assets: [asset()])
        var view = CullingViewState()
        view.automaticDetailIDs = ["asset"]
        view.automaticReanalysisIDs = ["other-asset"]
        try await fixture.store.saveView(batchID: batch.id, view: view)
        let reopened = try CullingStore(url: fixture.url)
        let restored = try await loaded(reopened, batch.id)
        XCTAssertEqual(restored.view.automaticDetailIDs, ["asset"])
        XCTAssertEqual(restored.view.automaticReanalysisIDs, ["other-asset"])

        var cleared = restored.view
        cleared.automaticDetailIDs = []; cleared.revision += 1
        try await reopened.saveView(batchID: batch.id, view: cleared)
        let saved = try await loaded(fixture.store, batch.id)
        XCTAssertTrue(saved.view.automaticDetailIDs.isEmpty)
        XCTAssertEqual(saved.view.automaticReanalysisIDs, ["other-asset"])
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(view)) as? [String: Any])
        object.removeValue(forKey: "automaticDetailIDs")
        let legacy = try JSONDecoder().decode(CullingViewState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertTrue(legacy.automaticDetailIDs.isEmpty)
        XCTAssertEqual(legacy.automaticReanalysisIDs, ["other-asset"])
    }

    func testDimensionAndAssessmentChangesArePersistedAndChangeTheReportRevision() async throws {
        let fixture = try Fixture()
        let batch = try await fixture.store.createBatch(name: "固定审美尺度", assets: [asset()])
        var report = suggestion(grade: 3)
        report.analysis?.dimensionScores = [3, 3, 3, 3, 3]
        report.analysis?.assessmentMode = "overview"
        try await save(report, in: fixture.store)
        var current = try await loaded(fixture.store, batch.id)
        _ = try await fixture.store.markReviewed(batchID: batch.id, targets: current.items.map(target))
        let reviewed = try await loaded(fixture.store, batch.id)
        try await save(report, in: fixture.store)
        current = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(current, reviewed)

        // The same total does not make a different judgement the same report.
        report.analysis?.dimensionScores = [3.5, 3, 2.5, 3, 3]
        try await save(report, in: fixture.store)
        current = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(current.items[0].currentAutoReport?.score, 3)
        XCTAssertNotEqual(current.items[0].currentSuggestionRevision, reviewed.items[0].currentSuggestionRevision)
        XCTAssertFalse(current.items[0].isReviewed)
        let dimensionRevision = current.items[0].currentSuggestionRevision

        report.analysis?.assessmentMode = "native"
        try await save(report, in: fixture.store)
        let reopened = try CullingStore(url: fixture.url)
        let restored = try await loaded(reopened, batch.id)
        XCTAssertEqual(restored.items[0].currentAutoReport?.dimensionScores, [3.5, 3, 2.5, 3, 3])
        XCTAssertEqual(restored.items[0].currentAutoReport?.assessmentMode, "native")
        XCTAssertNotEqual(restored.items[0].currentSuggestionRevision, dimensionRevision)
    }

    func testNewScoringContractRejectsInconsistentReportsWithoutReplacingPriorResult() async throws {
        let fixture = try Fixture()
        let batch = try await fixture.store.createBatch(name: "审美合同校验", assets: [asset()])
        var valid = suggestion(grade: 3)
        valid.analysis?.dimensionScores = [3, 3, 3, 3, 3]
        valid.analysis?.assessmentMode = "video"
        try await save(valid, in: fixture.store)
        let before = try await loaded(fixture.store, batch.id)
        var invalid: [CullingSuggestion] = []
        for dimensions: [Double] in [[3, 3], [3, 3, 3, 3, 3, 3], [.nan, 3, 3, 3, 3],
                                    [.infinity, 3, 3, 3, 3], [-0.5, 3, 3, 3, 3],
                                    [5.5, 3, 3, 3, 3], [3.25, 3, 3, 3, 3]] {
            var bad = valid; bad.analysis?.dimensionScores = dimensions; invalid.append(bad)
        }
        var bad = valid; bad.analysis?.score = 61; invalid.append(bad)
        bad = valid; bad.grade = 4; invalid.append(bad)
        bad = valid; bad.analysis?.assessmentMode = "unknown"; invalid.append(bad)
        bad = valid; bad.analysis?.dimensionScores = nil; bad.grade = 4; invalid.append(bad)
        for value in invalid {
            do { try await save(value, in: fixture.store); XCTFail("Inconsistent score must fail") }
            catch CullingStoreError.invalidAutomaticSuggestion { }
        }
        let after = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(after, before)
    }

    func testLegacyReportsRemainCompatibleAndExplicitRejectDoesNotUseStarMapping() async throws {
        let fixture = try Fixture()
        let batch = try await fixture.store.createBatch(name: "旧报告兼容", assets: [asset()])
        var legacy = suggestion(grade: 5)
        legacy.analysis?.score = 60 // Old models could disagree; keep their saved judgement readable.
        let encoded = try JSONEncoder().encode(try XCTUnwrap(legacy.analysis))
        let decoded = try JSONDecoder().decode(CullingAutoReport.self, from: encoded)
        XCTAssertNil(decoded.dimensionScores); XCTAssertNil(decoded.assessmentMode); XCTAssertNil(decoded.photoCalibration)
        try await save(legacy, in: fixture.store)
        let restored = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(restored.items[0].currentGrade, 5)
        XCTAssertEqual(restored.items[0].currentAutoReport?.score, 60)

        var reject = suggestion(grade: -1)
        reject.analysis?.dimensionScores = [0, 0, 0, 0, 0]
        reject.analysis?.assessmentMode = "native"
        try await save(reject, in: fixture.store)
        let rejected = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(rejected.items[0].currentGrade, -1)
        reject.analysis?.score = 1
        do { try await save(reject, in: fixture.store); XCTFail("X still requires a consistent weighted total") }
        catch CullingStoreError.invalidAutomaticSuggestion { }
    }

    func testAutomaticSaveRejectsInvalidReportsAndWrongSourceWithoutReplacingPriorResult() async throws {
        let fixture = try Fixture()
        let batch = try await fixture.store.createBatch(name: "验证", assets: [asset()])
        try await save(suggestion(), in: fixture.store)
        let before = try await loaded(fixture.store, batch.id)
        var invalid: [CullingSuggestion] = []
        var bad = suggestion(); bad.analysis?.score = 101; invalid.append(bad)
        bad = suggestion(); bad.analysis?.confidence = .nan; invalid.append(bad)
        bad = suggestion(); bad.analysis?.luminanceVariance = .infinity; invalid.append(bad)
        bad = suggestion(); bad.analysis?.issues = [CullingIssue(code: "x", title: "x", detail: "", severity: "warning", confidence: -0.1)]; invalid.append(bad)
        bad = suggestion(); bad.analysis?.issues = [CullingIssue(code: "x", title: "x", detail: "", severity: "warning", confidence: 0.5, timeMS: 1_001)]; invalid.append(bad)
        bad = suggestion(); bad.analysis?.issues = [CullingIssue(code: "x", title: "x", detail: "", severity: "warning", confidence: 0.5, region: [0.9, 0, 0.5, 1])]; invalid.append(bad)
        bad = suggestion(); bad.analysis?.ranges = [range("bad", end: 1_001)]; invalid.append(bad)
        bad = suggestion(); bad.analysis?.ranges = [range("duplicate"), range("duplicate", start: 600, end: 900)]; invalid.append(bad)
        invalid.append(suggestion(grade: -1, ranges: [range("conflict")]))
        bad = suggestion(); bad.analysis = nil; invalid.append(bad)
        for value in invalid {
            do { try await save(value, in: fixture.store); XCTFail("Invalid automatic report must fail") }
            catch CullingStoreError.invalidAutomaticSuggestion { }
        }
        var wrong = suggestion(); wrong.sourceFingerprint = "v2"
        await expect(.sourceChanged("asset")) { try await self.save(wrong, in: fixture.store) }
        await expect(.unverifiedSource("asset")) {
            try await fixture.store.saveAutomaticSuggestion(assetID: "asset", suggestion: self.suggestion(), verifiedSourceFingerprint: "wrong")
        }
        let after = try await loaded(fixture.store, batch.id)
        XCTAssertEqual(after, before)
        try await fixture.store.synchronizeAssets([asset(fingerprint: "v2")])
        let changed = try await loaded(fixture.store, batch.id)
        XCTAssertNil(changed.items[0].currentGrade)
        XCTAssertNil(changed.items[0].currentAutoReport)
    }

    private func loaded(_ store: CullingStore, _ id: String) async throws -> CullingBatch {
        let value = try await store.loadBatch(id: id)
        return try XCTUnwrap(value)
    }
    private func target(_ item: CullingItem) -> CullingMutationTarget {
        CullingMutationTarget(assetID: item.id, sourceFingerprint: item.asset.fingerprint,
            expectedAnnotationRevision: item.annotation.revision, verifiedSourceFingerprint: item.asset.fingerprint,
            expectedSuggestionRevision: item.currentSuggestionRevision)
    }
    private func save(_ suggestion: CullingSuggestion, in store: CullingStore) async throws {
        try await store.saveAutomaticSuggestion(assetID: "asset", suggestion: suggestion, verifiedSourceFingerprint: "v1")
    }
    private func range(_ id: String, start: Int64 = 100, end: Int64 = 500) -> CullingRange {
        CullingRange(id: id, startMS: start, endMS: end, use: .visual, sourceFingerprint: "v1")
    }
    private func suggestion(grade: Int = 4, ranges: [CullingRange] = []) -> CullingSuggestion {
        CullingSuggestion(sourceFingerprint: "v1", grade: grade, reason: "自动评分", method: "local",
            analysis: CullingAutoReport(score: Double(grade == -1 ? 0 : grade * 20), confidence: 0.8, issues: [],
                strengths: ["可用画面"], ranges: ranges, reviewRecommended: false, coverage: "sampled", engineVersion: "test-1"))
    }
    private func tleSuggestion() throws -> CullingSuggestion {
        var value = suggestion()
        value.analysis?.dimensionScores = [3.5, 4.5, 3]
        value.analysis?.photoCalibration = .init(visionScore: 0.525)
        value.analysis?.overallScore = 3.1
        value.analysis?.scoringVersion = CullingScoring.photoVersion
        value.analysis?.engineVersion = CullingAutoAnalyzer.engineVersion
        value.analysis?.score = 3.53
        XCTAssertEqual(try CullingScoring.validatedScore(for: XCTUnwrap(value.analysis)), 3.53)
        return value
    }
    private func asset(fingerprint: String = "v1") -> MediaAssetRecord {
        MediaAssetRecord(id: "asset", rootID: "root", relativePath: "clip.mov", standardizedPath: "/clip.mov",
            fileSize: 100, modificationDate: Date(timeIntervalSince1970: 1), durationMS: 1_000,
            videoTrackCount: 1, audioTrackCount: 1, isPlayable: true, fingerprint: fingerprint,
            status: .ready, errorMessage: nil, firstSeenAt: Date(timeIntervalSince1970: 1), lastSeenAt: Date(timeIntervalSince1970: 1))
    }
    private func expect(_ expected: CullingStoreError, operation: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do { try await operation(); XCTFail("Expected \(expected)", file: file, line: line) }
        catch { XCTAssertEqual(error as? CullingStoreError, expected, file: file, line: line) }
    }
    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: "CullingAutomaticStoreTests-\(UUID().uuidString)")
        let store: CullingStore
        var url: URL { directory.appending(path: "culling.sqlite") }
        init() throws { store = try CullingStore(url: directory.appending(path: "culling.sqlite")) }
        deinit { try? FileManager.default.removeItem(at: directory) }
    }
}
