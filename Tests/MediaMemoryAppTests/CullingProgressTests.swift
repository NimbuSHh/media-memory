import Foundation
@testable import MediaMemoryApp
@testable import MediaMemoryCore
import XCTest

@MainActor
final class CullingProgressTests: XCTestCase {
    func testUsableSuggestionsAreCountedWhileDetailsRemainAndFailuresAreTerminal() {
        let model = CullingViewModel()
        let detail = item("detail", detail: true)
        let failed = missing("failed")
        var unavailable = missing("unavailable"); unavailable.isAvailable = false
        model.batch = batch([item("ready"), detail, failed, unavailable])
        model.analysisFailures[failed.id] = "无法解码"
        XCTAssertEqual(model.scopeSuggestionCount, 2)
        XCTAssertEqual(model.scopeFailureCount, 1)
        XCTAssertEqual(model.scopeUnverifiableCount, 1)
        XCTAssertEqual(model.pendingAnalysisCount, 1)
        XCTAssertEqual(model.scoreText(detail), "4.00 / 5")
        XCTAssertEqual(model.resultLabel(detail), "主体细节待核对")
        XCTAssertFalse(model.showsSuggestionProgress, "Failures and unavailable files cannot leave a stuck suggestion bar")
        model.analysisFailures[detail.id] = "核对失败"
        XCTAssertEqual(model.pendingAnalysisCount, 0)
        XCTAssertEqual(model.waitingDetailCount, 0)
        XCTAssertFalse(model.showsSuggestionProgress)
        XCTAssertEqual(model.scopeSuggestionCount, 2)
        XCTAssertTrue(model.analysisSummaryDetail.contains("未成功"))
        model.view.filter = "analysisFailures"
        XCTAssertEqual(Set(model.visibleItems.map(\.id)), ["failed", "detail"])
    }

    func testAllSuggestionsHideProgressEvenWhileCheckingDetails() {
        let model = CullingViewModel()
        model.batch = batch([item("ready"), item("detail", detail: true)])
        XCTAssertEqual(model.scopeSuggestionCount, 2)
        XCTAssertEqual(model.scopeDetailCount, 1)
        XCTAssertFalse(model.showsSuggestionProgress)
        XCTAssertEqual(model.pendingAnalysisCount, 1)
    }

    func testFailureSurvivesRestartButDoesNotApplyToChangedSource() throws {
        let model = CullingViewModel()
        var photo = missing("photo")
        model.batch = batch([photo])
        model.analysisFailures[photo.id] = "读图失败"
        let saved = try JSONEncoder().encode(model.view)
        let restored = CullingViewModel(); restored.batch = model.batch
        restored.view = try JSONDecoder().decode(CullingViewState.self, from: saved)
        XCTAssertEqual(restored.analysisFailures[photo.id], "读图失败")
        XCTAssertNil(restored.nextAnalysisWork(preferDetails: false))
        photo.asset.fingerprint = "changed"
        restored.batch = batch([photo])
        XCTAssertNil(restored.analysisFailures[photo.id])
        XCTAssertEqual(restored.nextAnalysisWork(preferDetails: false)?.ids, [photo.id])
    }

    func testSelectedRerunScopePersistsAndNeverSchedulesOutsideAssets() throws {
        let model = CullingViewModel()
        model.batch = batch([missing("outside"), missing("selected-a"), item("selected-b")])
        model.view.automaticRunIDs = ["selected-a", "selected-b"]
        model.view.selectedAssetID = "outside"
        model.view = try JSONDecoder().decode(CullingViewState.self, from: JSONEncoder().encode(model.view))
        XCTAssertEqual(model.analysisSummaryTitle, "所选素材 · 1/2 项已有选片建议")
        XCTAssertEqual(model.nextAnalysisWork(preferDetails: false)?.ids, ["selected-a"])
        model.analysisFailures["selected-a"] = "失败"
        XCTAssertNil(model.nextAnalysisWork(preferDetails: false))
        XCTAssertFalse(model.showsSuggestionProgress)
        model.resumeAnalysis()
        XCTAssertEqual(model.nextAnalysisWork(preferDetails: false)?.ids, ["selected-a"])
    }

    func testFailureDoesNotShadowANewerSharedSuggestion() {
        let model = CullingViewModel()
        var photo = item("photo", detail: true)
        model.batch = batch([photo]); model.analysisFailures[photo.id] = "旧复核失败"
        XCTAssertEqual(model.scopeFailureCount, 1)
        photo.suggestion?.revision = "new-shared-result"
        photo.suggestion?.analysis?.issues = []
        model.batch = batch([photo])
        XCTAssertNil(model.failureMessage(photo))
        XCTAssertEqual(model.scopeFailureCount, 0)
    }

    func testSchedulerInterleavesAndPrioritizesExplicitReviewAndCurrentPhoto() {
        let model = CullingViewModel()
        model.batch = batch([missing("first"), missing("current"), item("doubt", detail: true), item("explicit")])
        model.view.selectedAssetID = "current"
        XCTAssertEqual(model.nextAnalysisWork(preferDetails: false), .init(ids: ["current", "first"], details: false))
        XCTAssertEqual(model.nextAnalysisWork(preferDetails: true), .init(ids: ["doubt"], details: true))
        model.view.automaticDetailIDs = ["explicit"]
        XCTAssertEqual(model.nextAnalysisWork(preferDetails: false), .init(ids: ["explicit"], details: true))
    }

    func testLegacyHighStarQueueDoesNotTriggerButExplicitRequestStillDoes() {
        let model = CullingViewModel()
        var preferred = item("preferred", detail: true)
        preferred.suggestion?.analysis?.issues[0].severity = "info"
        preferred.suggestion?.analysis?.issues[0].detail = "整体表现值得优选；首轮完成后会核对主体细节，再更新评分。"
        model.batch = batch([preferred])
        XCTAssertNil(model.nextAnalysisWork(preferDetails: true))
        XCTAssertEqual(model.scoreLabel(preferred), "自动评分")
        model.view.automaticDetailIDs = [preferred.id]
        XCTAssertEqual(model.nextAnalysisWork(preferDetails: true), .init(ids: [preferred.id], details: true))
    }

    func testInconclusiveIsFinishedWithoutPretendingDetailsWereVerified() {
        let model = CullingViewModel()
        var photo = item("photo")
        photo.suggestion?.analysis?.issues = [CullingIssue(code: "detail_review_inconclusive", title: "眼部细节未能确认",
            detail: "裁块未覆盖眼睛", severity: "warning", confidence: 1)]
        model.batch = batch([photo])
        XCTAssertNil(model.nextAnalysisWork(preferDetails: true))
        XCTAssertEqual(model.scopeSuggestionCount, 1)
        XCTAssertEqual(model.scopeUnverifiableCount, 1)
        XCTAssertEqual(model.resultLabel(photo), "部分细节未能核实")
        XCTAssertFalse(model.showsSuggestionProgress)
    }

    func testManualGradeIsIndependentOfQueueAndPauseResume() {
        let model = CullingViewModel()
        var photo = item("manual", detail: true)
        photo.annotation = CullingAnnotation(grade: 5, sourceFingerprint: "v1", revision: 2, manualGradeOverride: true)
        model.batch = batch([photo])
        model.view.automaticAnalysisPaused = true
        XCTAssertEqual(model.scopeSuggestionCount, 1)
        XCTAssertEqual(model.pendingAnalysisCount, 1)
        XCTAssertTrue(model.analysisSummaryDetail.contains("已暂停"))
        model.resumeAnalysis()
        XCTAssertEqual(model.batch?.items.first?.currentGrade, 5)
        XCTAssertEqual(model.nextAnalysisWork(preferDetails: true)?.ids, [photo.id])
    }

    func testLearnedTotalIsDisplayedAndSortedWithoutChangingManualGrade() {
        let model = CullingViewModel()
        var learned = item("z-learned")
        learned.suggestion?.analysis?.scoringVersion = CullingScoring.learnedVersion
        learned.suggestion?.analysis?.score = 4.12
        learned.annotation = CullingAnnotation(grade: 5, sourceFingerprint: "v1", revision: 2, manualGradeOverride: true)
        let oldMean = item("a-old-mean")
        model.batch = batch([oldMean, learned])
        model.view.sort = "score"
        XCTAssertEqual(model.scoreText(learned), "4.12 / 5")
        XCTAssertEqual(model.scoreText(oldMean), "4.00 / 5")
        XCTAssertEqual(model.visibleItems.map(\.id), [learned.id, oldMean.id])
        XCTAssertEqual(learned.currentGrade, 5)
        XCTAssertEqual(learned.suggestion?.grade, 4)
    }

    func testOldViewPayloadDecodesWithoutNewPersistenceFields() throws {
        let data = try JSONEncoder().encode(CullingViewState())
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "automaticRunIDs"); object.removeValue(forKey: "automaticFailures")
        let view = try JSONDecoder().decode(CullingViewState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(view.automaticRunIDs)
        XCTAssertNil(view.automaticFailures)
        XCTAssertFalse(view.automaticAnalysisPaused)
    }

    private func batch(_ items: [CullingItem]) -> CullingBatch {
        CullingBatch(id: "fixture", name: "进度测试", purpose: "test", createdAt: Date(), updatedAt: Date(),
                     view: CullingViewState(), items: items, completedAt: nil, isComplete: false)
    }
    private func missing(_ id: String) -> CullingItem { var value = item(id); value.suggestion = nil; return value }
    private func item(_ id: String, detail: Bool = false) -> CullingItem {
        let asset = MediaAssetRecord(id: id, rootID: "root", relativePath: "\(id).jpg", standardizedPath: "/fixture/\(id).jpg",
            fileSize: 100, modificationDate: Date(timeIntervalSince1970: 1), durationMS: 0,
            videoTrackCount: 0, audioTrackCount: 0, isPlayable: true, fingerprint: "v1", status: .ready,
            errorMessage: nil, firstSeenAt: Date(timeIntervalSince1970: 1), lastSeenAt: Date(timeIntervalSince1970: 1),
            mediaKind: .image, pixelWidth: 1500, pixelHeight: 1000)
        let issues = detail ? [CullingIssue(code: "detail_review_pending", title: "主体清晰度待核对",
                                          detail: "疑似主体失焦", severity: "warning", confidence: 1)] : []
        let report = CullingAutoReport(score: 4, confidence: 0.9, issues: issues, strengths: [], ranges: [],
            reviewRecommended: detail, coverage: "fixture", engineVersion: CullingAutoAnalyzer.engineVersion,
            dimensionScores: [4, 4, 4], assessmentMode: "overview", scoringVersion: CullingScoring.photoVersion)
        return CullingItem(asset: CullingAssetSnapshot(asset), annotation: CullingAnnotation(), review: CullingReview(),
            suggestion: CullingSuggestion(sourceFingerprint: "v1", grade: 4, reason: "fixture", method: "test", analysis: report),
            isAvailable: true)
    }
}
