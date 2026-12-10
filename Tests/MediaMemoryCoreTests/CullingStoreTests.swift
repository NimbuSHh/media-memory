import Foundation
@testable import MediaMemoryCore
import XCTest

final class CullingStoreTests: XCTestCase {
    func testRestartPreservesFixedMembershipViewRatingsRangesAndCompletion() async throws {
        let directory = try TestDirectory()
        let url = directory.url.appending(path: "culling.sqlite")
        var store: CullingStore? = try CullingStore(url: url)
        let batch = try await store!.createBatch(name: "拍摄", assets: [asset("a"), asset("b")])
        _ = try await store!.saveRange(batchID: batch.id, target: target(batch.items[0]),
                                      range: CullingRange(startMS: 100, endMS: 500, use: .audio, sourceFingerprint: "v1"))
        let withRange = try await loaded(store!, batch.id)
        _ = try await store!.applyGrade(batchID: batch.id, targets: withRange.items.map(target), grade: 5, markReviewed: true)
        var view = CullingViewState()
        view.activeAssetID = "b"; view.filter = "best"; view.videoPositionMS = 42; view.autoAdvance = true; view.revision = 1
        view.presentationMode = "single"
        view.rangeDraft = CullingRangeDraft(assetID: "b", sourceFingerprint: "v1", start: "0.2", end: "0.8", use: .visual)
        try await store!.saveView(batchID: batch.id, view: view)
        _ = try await store!.finishBatch(id: batch.id)
        store = nil

        let reopened = try CullingStore(url: url)
        try await reopened.synchronizeAssets([asset("a"), asset("b"), asset("new")])
        let restored = try await loaded(reopened, batch.id)
        XCTAssertEqual(restored.items.map(\.id), ["a", "b"])
        XCTAssertEqual(restored.view, view)
        XCTAssertEqual(restored.items[0].annotation.ranges.first?.use, .audio)
        XCTAssertEqual(restored.reviewedCount, 2)
        XCTAssertTrue(restored.isComplete)
    }

    func testSavedViewWithoutNewOptionalRecoveryFieldsStillDecodes() throws {
        let data = try JSONEncoder().encode(CullingViewState())
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "rangeDraft")
        object.removeValue(forKey: "presentationMode")
        object.removeValue(forKey: "comparisonAssetID")
        let decoded = try JSONDecoder().decode(CullingViewState.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.rangeDraft)
        XCTAssertNil(decoded.presentationMode)
        XCTAssertEqual(decoded.filter, "all")
    }

    func testAppendingToCompletedBatchPreservesExistingWorkAndReopensOnlyNewMembers() async throws {
        let directory = try TestDirectory()
        let url = directory.url.appending(path: "culling.sqlite")
        let store = try CullingStore(url: url)
        let initial = try await store.createBatch(name: "本次拍摄", purpose: "保留已有决定", assets: [asset("a")])
        _ = try await store.saveRange(batchID: initial.id, target: target(initial.items[0]),
            range: CullingRange(startMS: 100, endMS: 500, use: .audio, sourceFingerprint: "v1"))
        let ranged = try await loaded(store, initial.id)
        _ = try await store.applyGrade(batchID: initial.id, targets: ranged.items.map(target), grade: 5, markReviewed: true)
        var view = CullingViewState()
        view.activeAssetID = "a"; view.selectedAssetIDs = ["a"]; view.filter = "best"
        view.sort = "grade"; view.ascending = false; view.videoPositionMS = 300; view.revision = 7
        try await store.saveView(batchID: initial.id, view: view)
        let completed = try await store.finishBatch(id: initial.id)
        XCTAssertTrue(completed.isComplete)

        let expanded = try await store.appendAssets(batchID: initial.id,
            assets: [asset("c"), asset("a", fingerprint: "stale"), asset("b"), asset("c")])
        XCTAssertEqual(expanded.items.map(\.id), ["a", "c", "b"])
        XCTAssertEqual(expanded.items[0], completed.items[0])
        XCTAssertEqual(expanded.view, view)
        XCTAssertEqual(expanded.name, completed.name)
        XCTAssertEqual(expanded.purpose, completed.purpose)
        XCTAssertEqual(expanded.createdAt, completed.createdAt)
        XCTAssertEqual(expanded.reviewedCount, 1)
        XCTAssertFalse(expanded.isComplete)
        XCTAssertNil(expanded.completedAt)
        XCTAssertTrue(expanded.items.dropFirst().allSatisfy { !$0.isReviewed && $0.annotation.grade == nil })

        let reopened = try CullingStore(url: url)
        let restored = try await loaded(reopened, initial.id)
        XCTAssertEqual(restored, expanded)
    }

    func testAppendingOnlyExistingMembersOrNothingHasNoSideEffects() async throws {
        let directory = try TestDirectory()
        let store = try CullingStore(url: directory.url.appending(path: "culling.sqlite"))
        let initial = try await store.createBatch(name: "已完成", assets: [asset("a"), asset("b")])
        _ = try await store.applyGrade(batchID: initial.id, targets: initial.items.map(target), grade: 4, markReviewed: true)
        let completed = try await store.finishBatch(id: initial.id)

        let repeated = try await store.appendAssets(batchID: initial.id,
            assets: [asset("b", fingerprint: "stale"), asset("a"), asset("b")])
        XCTAssertEqual(repeated, completed)
        let empty = try await store.appendAssets(batchID: initial.id, assets: [])
        XCTAssertEqual(empty, completed)
    }

    func testAppendingGloballyRatedAssetSharesRatingButNotAnotherBatchReview() async throws {
        let directory = try TestDirectory()
        let store = try CullingStore(url: directory.url.appending(path: "culling.sqlite"))
        let original = try await store.createBatch(name: "原批次", assets: [asset("shared")])
        _ = try await store.applyGrade(batchID: original.id, targets: original.items.map(target), grade: 4, markReviewed: true)
        let originalCompleted = try await store.finishBatch(id: original.id)
        let destination = try await store.createBatch(name: "本次拍摄", assets: [asset("local")])
        _ = try await store.applyGrade(batchID: destination.id, targets: destination.items.map(target), grade: 2, markReviewed: true)
        let previousDestination = try await loaded(store, destination.id)

        let expanded = try await store.appendAssets(batchID: destination.id, assets: [asset("shared")])
        XCTAssertEqual(expanded.items[0], previousDestination.items[0])
        XCTAssertEqual(expanded.items[1].annotation, originalCompleted.items[0].annotation)
        XCTAssertEqual(expanded.items[1].currentGrade, 4)
        XCTAssertEqual(expanded.items[1].annotation.sourceBatchID, original.id)
        XCTAssertFalse(expanded.items[1].isReviewed)
        XCTAssertEqual(expanded.items[1].review, CullingReview())
        let untouchedOriginal = try await loaded(store, original.id)
        XCTAssertEqual(untouchedOriginal, originalCompleted)

        _ = try await store.applyGrade(batchID: destination.id, targets: [target(expanded.items[1])], grade: 5, markReviewed: true)
        let updatedOriginal = try await loaded(store, original.id)
        XCTAssertEqual(updatedOriginal.items[0].currentGrade, 5)
        XCTAssertFalse(updatedOriginal.items[0].isReviewed)
        XCTAssertFalse(updatedOriginal.isComplete)
    }

    func testAppendingAnEarlierSnapshotCannotReplaceTheLatestSharedSource() async throws {
        let directory = try TestDirectory()
        let store = try CullingStore(url: directory.url.appending(path: "culling.sqlite"))
        let stale = asset("shared")
        let source = try await store.createBatch(name: "来源", assets: [stale])
        try await store.synchronizeAssets([asset("shared", fingerprint: "v2", path: "/updated.mov")])
        let latest = try await loaded(store, source.id)
        _ = try await store.applyGrade(batchID: source.id, targets: latest.items.map(target), grade: 5, markReviewed: true)
        let sourceCompleted = try await store.finishBatch(id: source.id)
        let destination = try await store.createBatch(name: "追加", assets: [asset("local")])

        let expanded = try await store.appendAssets(batchID: destination.id, assets: [stale, stale])
        XCTAssertEqual(expanded.items.map(\.id), ["local", "shared"])
        XCTAssertEqual(expanded.items[1].asset, sourceCompleted.items[0].asset)
        XCTAssertEqual(expanded.items[1].asset.fingerprint, "v2")
        XCTAssertEqual(expanded.items[1].currentGrade, 5)
        XCTAssertFalse(expanded.items[1].isReviewed)
        let unchangedSource = try await loaded(store, source.id)
        XCTAssertEqual(unchangedSource, sourceCompleted)
    }

    func testDeletingRealLibraryRootPreservesHumanDataAndPriorOfflineReview() async throws {
        let directory = try TestDirectory()
        let media = try MediaDatabase(url: directory.url.appending(path: "media.sqlite"))
        let root = try await media.addLibraryRoot(path: directory.url.path, bookmark: Data())
        try await media.applyScan(rootID: root.id, result: MediaScanResult(assets: [ScannedMediaAsset(
            relativePath: "a.mov", standardizedPath: directory.url.appending(path: "a.mov").path,
            fileIdentifier: "file-a", fileSize: 100, modificationDate: Date(), durationMS: 1_000,
            videoTrackCount: 1, audioTrackCount: 1, isPlayable: true, fingerprint: "v1",
            status: .ready, errorMessage: nil)], unstableFileCount: 0, skippedFileCount: 0, errors: []))
        let snapshot = try await media.librarySnapshot()
        let store = try CullingStore(url: directory.url.appending(path: "culling.sqlite"))
        let batch = try await store.createBatch(name: "保留", assets: snapshot.assets)
        _ = try await store.applyGrade(batchID: batch.id, targets: batch.items.map(target), grade: 4, markReviewed: true)
        _ = try await store.finishBatch(id: batch.id)
        try await media.removeLibraryRoot(id: root.id)
        let empty = try await media.librarySnapshot()
        XCTAssertTrue(empty.assets.isEmpty)
        try await store.synchronizeAssets(empty.assets)
        let retained = try await loaded(store, batch.id)
        XCTAssertEqual(retained.items[0].currentGrade, 4)
        XCTAssertFalse(retained.items[0].isAvailable)
        XCTAssertTrue(retained.items[0].isReviewed)
        XCTAssertTrue(retained.isComplete)
        await expect(.sourceUnavailable(retained.items[0].id)) {
            _ = try await store.markReviewed(batchID: batch.id, targets: retained.items.map(self.target))
        }
    }

    func testNewIdentityWithSamePathNeverInheritsOldAnnotations() async throws {
        let directory = try TestDirectory()
        let store = try CullingStore(url: directory.url.appending(path: "culling.sqlite"))
        let old = try await store.createBatch(name: "旧", assets: [asset("old", path: "/same.mov")])
        _ = try await store.applyGrade(batchID: old.id, targets: old.items.map(target), grade: 5, markReviewed: true)
        try await store.synchronizeAssets([asset("new", path: "/same.mov")])
        let new = try await store.createBatch(name: "新", assets: [asset("new", path: "/same.mov")])
        XCTAssertNil(new.items[0].annotation.grade)
        XCTAssertFalse(new.items[0].isReviewed)
        let prior = try await loaded(store, old.id)
        XCTAssertEqual(prior.items[0].annotation.grade, 5)
        XCTAssertFalse(prior.items[0].isAvailable)
    }

    func testSourceChangeInvalidatesReviewAndRefusesUndoWithoutErasingHistory() async throws {
        let directory = try TestDirectory()
        let store = try CullingStore(url: directory.url.appending(path: "culling.sqlite"))
        let batch = try await store.createBatch(name: "源变化", assets: [asset("a")])
        let receipt = try await store.applyGrade(batchID: batch.id, targets: batch.items.map(target), grade: 5, markReviewed: true)
        _ = try await store.finishBatch(id: batch.id)
        try await store.synchronizeAssets([asset("a", fingerprint: "v2")])
        await expect(.sourceChanged("a")) { _ = try await store.undo(receipt) }
        let changed = try await loaded(store, batch.id)
        XCTAssertEqual(changed.items[0].annotation.grade, 5)
        XCTAssertNil(changed.items[0].currentGrade)
        XCTAssertFalse(changed.items[0].isReviewed)
        XCTAssertFalse(changed.isComplete)
        XCTAssertEqual(changed.items[0].asset.fingerprint, "v2")
    }

    func testDelayedBatchCreationCannotRestoreAnOlderSourceProjection() async throws {
        let directory = try TestDirectory()
        let store = try CullingStore(url: directory.url.appending(path: "culling.sqlite"))
        let oldAsset = asset("a")
        _ = try await store.createBatch(name: "初始", assets: [oldAsset])
        try await store.synchronizeAssets([asset("a", fingerprint: "v2")])
        let delayed = try await store.createBatch(name: "较早捕获的操作", assets: [oldAsset])
        XCTAssertEqual(delayed.items[0].asset.fingerprint, "v2")
        XCTAssertFalse(delayed.items[0].isReviewed)
    }

    func testCrossBatchAnnotationChangeInvalidatesEarlierCompletionAndUndo() async throws {
        let directory = try TestDirectory()
        let store = try CullingStore(url: directory.url.appending(path: "culling.sqlite"))
        let a = try await store.createBatch(name: "A", assets: [asset("a")])
        let b = try await store.createBatch(name: "B", assets: [asset("a")])
        let receipt = try await store.applyGrade(batchID: a.id, targets: a.items.map(target), grade: 5, markReviewed: true)
        _ = try await store.finishBatch(id: a.id)
        let currentB = try await loaded(store, b.id)
        XCTAssertFalse(currentB.items[0].isReviewed)
        _ = try await store.applyGrade(batchID: b.id, targets: currentB.items.map(target), grade: 3, markReviewed: true)
        await expect(.staleAnnotation("a")) { _ = try await store.undo(receipt) }
        let currentA = try await loaded(store, a.id)
        XCTAssertEqual(currentA.items[0].currentGrade, 3)
        XCTAssertFalse(currentA.isComplete)
        XCTAssertFalse(currentA.items[0].isReviewed)
    }

    func testUndoRedoOnlyOwnsHumanFieldsAndUsesMonotonicRevisions() async throws {
        let directory = try TestDirectory()
        let store = try CullingStore(url: directory.url.appending(path: "culling.sqlite"))
        let batch = try await store.createBatch(name: "撤销", assets: [asset("a")])
        let receipt = try await store.applyGrade(batchID: batch.id, targets: batch.items.map(target), grade: 4, markReviewed: true)
        let suggestion = CullingSuggestion(sourceFingerprint: "v1", grade: 2, reason: "建议独立", method: "test")
        try await store.saveSuggestion(assetID: "a", suggestion: suggestion)
        try await store.synchronizeAssets([asset("a", path: "/moved.mov")])
        let inverse = try await store.undo(receipt)
        let undone = try await loaded(store, batch.id)
        XCTAssertNil(undone.items[0].annotation.grade)
        XCTAssertEqual(undone.items[0].currentGrade, 2)
        XCTAssertTrue(undone.items[0].isAutomaticGrade)
        XCTAssertEqual(undone.items[0].annotation.revision, 2)
        XCTAssertEqual(undone.items[0].asset.standardizedPath, "/moved.mov")
        XCTAssertEqual(undone.items[0].suggestion, suggestion)
        _ = try await store.redo(inverse)
        let redone = try await loaded(store, batch.id)
        XCTAssertEqual(redone.items[0].currentGrade, 4)
        XCTAssertEqual(redone.items[0].annotation.revision, 3)
        XCTAssertTrue(redone.items[0].isReviewed)
        await expect(.staleAnnotation("a")) { _ = try await store.undo(receipt) }
    }

    func testRangeConflictConfirmationBindsRevisionAndReverseConflictIsAtomic() async throws {
        let directory = try TestDirectory()
        let store = try CullingStore(url: directory.url.appending(path: "culling.sqlite"))
        let batch = try await store.createBatch(name: "范围", assets: [asset("a")])
        let range = CullingRange(id: "range", startMS: 100, endMS: 500, sourceFingerprint: "v1")
        _ = try await store.saveRange(batchID: batch.id, target: target(batch.items[0]), range: range)
        var current = try await loaded(store, batch.id)
        await expect(.rangeConflict("a")) {
            _ = try await store.applyGrade(batchID: batch.id, targets: current.items.map(self.target), grade: -1,
                                           rejectRangeRevisionOverrides: ["a": 0])
        }
        _ = try await store.applyGrade(batchID: batch.id, targets: current.items.map(target), grade: -1,
                                       rejectRangeRevisionOverrides: ["a": 1], markReviewed: true)
        current = try await loaded(store, batch.id)
        XCTAssertEqual(current.items[0].currentGrade, -1)
        let added = try await store.saveRange(batchID: batch.id, target: target(current.items[0]),
            range: CullingRange(id: "range2", startMS: 600, endMS: 800, use: .audio, sourceFingerprint: "v1"))
        current = try await loaded(store, batch.id)
        XCTAssertNil(current.items[0].currentGrade)
        XCTAssertEqual(current.items[0].currentRanges.count, 2)
        XCTAssertFalse(current.items[0].isReviewed)
        _ = try await store.undo(added)
        current = try await loaded(store, batch.id)
        XCTAssertEqual(current.items[0].currentGrade, -1)
        XCTAssertEqual(current.items[0].currentRanges.count, 1)
        XCTAssertTrue(current.items[0].isReviewed)
    }

    func testRangeChangeInvalidatesOtherBatchReviewAndPreservesOldSourceRanges() async throws {
        let directory = try TestDirectory()
        let store = try CullingStore(url: directory.url.appending(path: "culling.sqlite"))
        let a = try await store.createBatch(name: "A", assets: [asset("a")])
        let b = try await store.createBatch(name: "B", assets: [asset("a")])
        _ = try await store.applyGrade(batchID: a.id, targets: a.items.map(target), grade: 5, markReviewed: true)
        _ = try await store.finishBatch(id: a.id)
        let currentB = try await loaded(store, b.id)
        _ = try await store.saveRange(batchID: b.id, target: target(currentB.items[0]),
            range: CullingRange(startMS: 100, endMS: 900, sourceFingerprint: "v1"))
        let currentA = try await loaded(store, a.id)
        XCTAssertFalse(currentA.isComplete)
        XCTAssertFalse(currentA.items[0].isReviewed)
        try await store.synchronizeAssets([asset("a", fingerprint: "v2")])
        let changed = try await loaded(store, a.id)
        XCTAssertEqual(changed.items[0].annotation.ranges.count, 1)
        XCTAssertTrue(changed.items[0].currentRanges.isEmpty)
    }

    func testBatchConflictAndDatabaseWriteFailureBothRollbackEveryMember() async throws {
        let directory = try TestDirectory()
        let url = directory.url.appending(path: "culling.sqlite")
        let store = try CullingStore(url: url)
        let batch = try await store.createBatch(name: "原子保存", assets: [asset("a"), asset("b")])
        var invalid = batch.items.map(target)
        invalid[1].expectedAnnotationRevision = 9
        await expect(.staleAnnotation("b")) {
            _ = try await store.applyGrade(batchID: batch.id, targets: invalid, grade: 4)
        }
        var current = try await loaded(store, batch.id)
        XCTAssertTrue(current.items.allSatisfy { $0.annotation.revision == 0 })
        let connection = try SQLiteConnection(url: url)
        try connection.execute("""
            CREATE TRIGGER deny_second BEFORE INSERT ON culling_annotation WHEN NEW.id = 'b'
            BEGIN SELECT RAISE(ABORT, 'test write failure'); END;
            """)
        do {
            _ = try await store.applyGrade(batchID: batch.id, targets: current.items.map(target), grade: 4)
            XCTFail("Write failure must propagate")
        } catch is SQLiteFailure { }
        current = try await loaded(store, batch.id)
        XCTAssertTrue(current.items.allSatisfy { $0.annotation.revision == 0 && $0.annotation.grade == nil })
    }

    func testUndoConflictRollsBackEarlierMembersOfSameReceipt() async throws {
        let directory = try TestDirectory()
        let store = try CullingStore(url: directory.url.appending(path: "culling.sqlite"))
        let batch = try await store.createBatch(name: "原子撤销", assets: [asset("a"), asset("b")])
        let receipt = try await store.applyGrade(batchID: batch.id, targets: batch.items.map(target), grade: 5, markReviewed: true)
        let current = try await loaded(store, batch.id)
        _ = try await store.applyGrade(batchID: batch.id, targets: [target(current.items[1])], grade: 3, markReviewed: true)
        await expect(.staleAnnotation("b")) { _ = try await store.undo(receipt) }
        let unchanged = try await loaded(store, batch.id)
        XCTAssertEqual(unchanged.items[0].currentGrade, 5)
        XCTAssertEqual(unchanged.items[0].annotation.revision, 1)
        XCTAssertTrue(unchanged.items[0].isReviewed)
        XCTAssertEqual(unchanged.items[1].currentGrade, 3)
    }

    func testDeferredAndUnverifiedItemsCannotCompleteAndViewCannotOverwriteAnnotation() async throws {
        let directory = try TestDirectory()
        let store = try CullingStore(url: directory.url.appending(path: "culling.sqlite"))
        let batch = try await store.createBatch(name: "审阅", assets: [asset("a")])
        var unverified = target(batch.items[0]); unverified.verifiedSourceFingerprint = nil
        await expect(.unverifiedSource("a")) {
            _ = try await store.applyGrade(batchID: batch.id, targets: [unverified], grade: 4, markReviewed: true)
        }
        _ = try await store.applyGrade(batchID: batch.id, targets: [unverified], grade: 4)
        await expect(.incompleteBatch) { _ = try await store.finishBatch(id: batch.id) }
        var current = try await loaded(store, batch.id)
        _ = try await store.markReviewed(batchID: batch.id, targets: current.items.map(target))
        current = try await loaded(store, batch.id)
        let deferred = try await store.deferItems(batchID: batch.id, targets: current.items.map(target))
        await expect(.incompleteBatch) { _ = try await store.finishBatch(id: batch.id) }
        _ = try await store.undo(deferred)
        var view = CullingViewState(); view.revision = 2; view.query = "a"
        try await store.saveView(batchID: batch.id, view: view)
        var stale = view; stale.revision = 1; stale.query = "old"
        await expect(.staleView) { try await store.saveView(batchID: batch.id, view: stale) }
        current = try await loaded(store, batch.id)
        XCTAssertEqual(current.items[0].currentGrade, 4)
        XCTAssertTrue(current.items[0].isReviewed)
        XCTAssertEqual(current.view.query, "a")
        let finished = try await store.finishBatch(id: batch.id)
        XCTAssertTrue(finished.isComplete)
    }

    func testRangeBoundsAndImageRangeAreRejected() async throws {
        let directory = try TestDirectory()
        let store = try CullingStore(url: directory.url.appending(path: "culling.sqlite"))
        let batch = try await store.createBatch(name: "边界", assets: [asset("a"), asset("photo", kind: .image)])
        for range in [CullingRange(startMS: 10, endMS: 10, sourceFingerprint: "v1"),
                      CullingRange(startMS: -1, endMS: 100, sourceFingerprint: "v1"),
                      CullingRange(startMS: 0, endMS: 1_001, sourceFingerprint: "v1"),
                      CullingRange(startMS: 0, endMS: 100, sourceFingerprint: "wrong")] {
            await expect(.invalidRange) {
                _ = try await store.saveRange(batchID: batch.id, target: self.target(batch.items[0]), range: range)
            }
        }
        await expect(.invalidRange) {
            _ = try await store.saveRange(batchID: batch.id, target: self.target(batch.items[1]),
                range: CullingRange(startMS: 0, endMS: 100, sourceFingerprint: "v1"))
        }
    }

    func testUnknownSchemaAndUnrelatedDatabaseAreNotModified() throws {
        let directory = try TestDirectory()
        let futureURL = directory.url.appending(path: "future.sqlite")
        let future = try SQLiteConnection(url: futureURL)
        try future.execute("PRAGMA user_version = 99")
        XCTAssertThrowsError(try CullingStore(url: futureURL)) {
            XCTAssertEqual($0 as? CullingStoreError, .unsupportedSchemaVersion(99))
        }
        let otherURL = directory.url.appending(path: "other.sqlite")
        let other = try SQLiteConnection(url: otherURL)
        try other.execute("CREATE TABLE unrelated (value TEXT)")
        XCTAssertThrowsError(try CullingStore(url: otherURL)) {
            XCTAssertEqual($0 as? CullingStoreError, .invalidDatabase)
        }
        let check = try other.prepare("SELECT name FROM sqlite_master WHERE name LIKE 'culling_%'")
        XCTAssertFalse(try check.step())
    }

    private func loaded(_ store: CullingStore, _ id: String) async throws -> CullingBatch {
        let batch = try await store.loadBatch(id: id)
        return try XCTUnwrap(batch)
    }

    private func target(_ item: CullingItem) -> CullingMutationTarget {
        CullingMutationTarget(assetID: item.id, sourceFingerprint: item.asset.fingerprint,
                              expectedAnnotationRevision: item.annotation.revision,
                              verifiedSourceFingerprint: item.asset.fingerprint)
    }

    private func asset(_ id: String, fingerprint: String = "v1", path: String? = nil,
                       kind: MediaKind = .video) -> MediaAssetRecord {
        MediaAssetRecord(id: id, rootID: "root", relativePath: "\(id).mov",
            standardizedPath: path ?? "/\(id).mov", fileSize: 100, modificationDate: Date(timeIntervalSince1970: 1),
            durationMS: 1_000, videoTrackCount: 1, audioTrackCount: 1, isPlayable: true,
            fingerprint: fingerprint, status: .ready, errorMessage: nil,
            firstSeenAt: Date(timeIntervalSince1970: 1), lastSeenAt: Date(timeIntervalSince1970: 1), mediaKind: kind)
    }

    private func expect(_ expected: CullingStoreError, operation: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do { try await operation(); XCTFail("Expected \(expected)", file: file, line: line) }
        catch { XCTAssertEqual(error as? CullingStoreError, expected, file: file, line: line) }
    }

    private final class TestDirectory {
        let url = FileManager.default.temporaryDirectory.appending(path: "CullingStoreTests-\(UUID().uuidString)")
        init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: url) }
    }
}
