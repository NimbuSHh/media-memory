import CoreGraphics
import Foundation
import ImageIO
@testable import MediaMemoryApp
@testable import MediaMemoryCore
import UniformTypeIdentifiers
import XCTest

@MainActor
final class CullingSelectionWorkflowTests: XCTestCase {
    func testSelectionUndoPreservesLaterRatingAndOtherBatch() async throws {
        let fixture = try Fixture()
        let store = try CullingStore(url: fixture.root.appendingPathComponent("culling.sqlite"))
        let assets = [asset("a"), asset("b")]
        let batch = try await store.createBatch(name: "first", assets: assets)
        let other = try await store.createBatch(name: "other", assets: assets)
        for id in ["a", "b"] { try await store.saveSuggestion(assetID: id, suggestion: suggestion()) }
        let model = CullingViewModel(); model.store = store; model.batch = try await store.loadBatch(id: batch.id)
        try await model.reloadSelection()
        model.view.selectedAssetID = "a"; model.view.selectedAssetIDs = ["a"]
        model.setSelection(.exclude); try await settled(model)
        XCTAssertEqual(model.selectionEvaluation.selectedIDs, ["b"])
        let global = try await store.loadSelectionState(batchID: other.id)
        XCTAssertEqual(Set(global.evaluation.selectedIDs), ["a", "b"])
        try await store.saveSuggestion(assetID: "a", suggestion: suggestion(grade: 5))
        model.performUndo(redo: false); try await settled(model)
        XCTAssertEqual(Set(model.selectionEvaluation.selectedIDs), ["a", "b"])
        let after = try await store.loadBatch(id: batch.id)
        XCTAssertEqual(after?.items.first { $0.id == "a" }?.currentGrade, 5)
        model.performUndo(redo: true); try await settled(model)
        XCTAssertEqual(model.selectionEvaluation.selectedIDs, ["b"])
        XCTAssertEqual(model.selectionState?.records["a"]?.manualRevision, 3)
    }

    func testOnlyThisUsesAuthorizedSourcesAndKeepsRatingsSeparate() async throws {
        let fixture = try Fixture()
        let files = fixture.root.appendingPathComponent("photos")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try writePNG(files.appendingPathComponent("a.png")); try writePNG(files.appendingPathComponent("b.png"))
        let catalog = try CullingSourceCatalog(url: fixture.root.appendingPathComponent("sources.json"))
        try await catalog.open([files]) { _ in }
        let assets = await catalog.assets()
        XCTAssertEqual(assets.count, 2)
        let store = try CullingStore(url: fixture.root.appendingPathComponent("culling.sqlite"))
        let batch = try await store.createBatch(name: "photos", assets: assets)
        let model = CullingViewModel(); model.store = store; model.sources = catalog; model.batch = batch
        try await model.reloadSelection()
        let ids = batch.items.map(\.id)
        model.manualComparisonIDs = ids; model.view.filter = "manualComparison"
        model.view.selectedAssetID = ids[0]; model.view.selectedAssetIDs = [ids[0]]
        model.selectOnlyCurrentInScope(); try await settled(model)
        XCTAssertEqual(model.selectionEvaluation.selectedIDs, [ids[0]])
        XCTAssertEqual(model.selectionState?.records[ids[0]]?.origin, .onlyThis)
        XCTAssertEqual(model.selectionState?.records[ids[1]]?.override, .exclude)
        XCTAssertTrue(model.batch!.items.allSatisfy { $0.currentGrade == nil })
        model.prepareExport(mode: "selected")
        XCTAssertEqual(model.exportSnapshot?.items.map(\.id), [ids[0]])
        XCTAssertEqual(model.exportSnapshot?.contexts[ids[0]]?.source, "explicitManual")
        model.performUndo(redo: false); try await settled(model)
        XCTAssertTrue(model.selectionEvaluation.selectedIDs.isEmpty)
        XCTAssertTrue(model.exportSnapshot!.hasHumanOrSourceChanges(items: model.batch!.items,
            manualRevisions: model.selectionState!.records.mapValues(\.manualRevision), constraintRevision: "0"))
    }

    func testManualOnlyExportDoesNotIncludeGlobalManualHighStars() async throws {
        let fixture = try Fixture(), store = try CullingStore(url: fixture.root.appendingPathComponent("culling.sqlite"))
        let batch = try await store.createBatch(name: "batch", assets: [asset("a"), asset("b")])
        let target = CullingMutationTarget(assetID: "a", sourceFingerprint: "v1", expectedAnnotationRevision: 0, verifiedSourceFingerprint: "v1")
        _ = try await store.applyGrade(batchID: batch.id, targets: [target], grade: 5)
        _ = try await store.applySelection(batchID: batch.id, targets: [.init(assetID: "b", sourceFingerprint: "v1", expectedManualRevision: 0, verifiedSourceFingerprint: "v1")], override: .include)
        let model = CullingViewModel(); model.store = store; model.batch = try await store.loadBatch(id: batch.id)
        try await model.reloadSelection()
        model.prepareExport(mode: "manual")
        XCTAssertEqual(model.exportSnapshot?.items.map(\.id), ["b"])
        model.prepareExport(mode: "selected")
        XCTAssertEqual(Set(model.exportSnapshot!.items.map(\.id)), ["a", "b"])
        XCTAssertEqual(model.exportSnapshot?.contexts["a"]?.source, "manualRating")
    }

    func testGroupChangesKeepFocusAndRefuseOldFullGroupAction() async throws {
        let fixture = try Fixture(), store = try CullingStore(url: fixture.root.appendingPathComponent("culling.sqlite"))
        let batch = try await store.createBatch(name: "batch", assets: [asset("a"), asset("b"), asset("c")])
        let model = CullingViewModel(); model.store = store; model.batch = batch
        try await model.reloadSelection()
        model.groupingSnapshot = .init(groups: [group(["a", "b"], revision: 1)], orderedAssetIDs: ["a", "b", "c"])
        model.updateGroups(); model.view.filter = "groups"; model.view.similarityAnchorID = "a"
        model.view.selectedAssetID = "a"; model.view.selectedAssetIDs = ["a"]
        model.groupingSnapshot = .init(groups: [group(["a", "b", "c"], revision: 2)], orderedAssetIDs: ["a", "b", "c"])
        model.updateGroups()
        XCTAssertEqual(model.activeSimilarityGroupIDs, ["a", "b"])
        XCTAssertEqual(model.current?.id, "a")
        model.selectOnlyCurrentInScope()
        XCTAssertFalse(model.isBusy)
        XCTAssertTrue(model.notice?.contains("新增或变化") == true)
        let state = try await store.loadSelectionState(batchID: batch.id)
        XCTAssertTrue(state.records.isEmpty)
    }

    func testPausedRunUsesPersistentStatusAndQueueIsNotHumanReview() async throws {
        let fixture = try Fixture(), store = try CullingStore(url: fixture.root.appendingPathComponent("culling.sqlite"))
        let batch = try await store.createBatch(name: "batch", assets: [asset("a"), asset("b")])
        let run = try CullingComparisonRun(scopeID: "manual", scopeRevision: "v1", memberIDs: ["a", "b"], sourceFingerprints: ["a": "v1", "b": "v1"])
        let stored = try await store.startComparisonRun(batchID: batch.id, runID: run.id, scopeID: run.scopeID,
            sourceFingerprints: run.sourceFingerprints, inputRevision: "v1", payload: JSONEncoder().encode(run), requestLimit: 6,
            foreground: true, expectedConstraintRevision: 0)
        let model = CullingViewModel(); model.store = store; model.batch = batch
        model.manualComparisonIDs = ["a", "b"]; model.view.filter = "manualComparison"
        try await model.reloadSelection()
        XCTAssertTrue(model.attentionIDs.isEmpty)
        XCTAssertEqual(model.activeComparisonRun?.status, .queued)
        _ = try await store.pauseComparisonRun(runID: stored.id)
        try await model.reloadSelection()
        XCTAssertEqual(model.activeComparisonRun?.status, .paused)
        XCTAssertTrue(model.attentionIDs.isEmpty)
    }

    func testManualComparisonNavigationRoundTripsWithoutStartingNewRun() async throws {
        let fixture = try Fixture(), store = try CullingStore(url: fixture.root.appendingPathComponent("culling.sqlite"))
        var batch = try await store.createBatch(name: "batch", assets: [asset("a"), asset("b")])
        var view = batch.view; view.filter = "manualComparison"; view.presentationMode = "compare"
        view.manualComparisonAssetIDs = ["a", "b"]; view.selectedAssetID = "a"; view.comparisonAssetID = "b"; view.revision += 1
        try await store.saveView(batchID: batch.id, view: view)
        let loaded = try await store.loadBatch(id: batch.id)
        batch = try XCTUnwrap(loaded)
        let model = CullingViewModel(); model.store = store; model.openBatch(batch)
        XCTAssertEqual(model.manualComparisonIDs, ["a", "b"])
        XCTAssertEqual(model.view.filter, "manualComparison")
        XCTAssertEqual(model.mode, "compare")
        XCTAssertEqual(model.current?.id, "a")
        XCTAssertEqual(model.compareID, "b")
        model.stop()
        let runs = try await store.loadComparisonRuns(batchID: batch.id)
        XCTAssertTrue(runs.isEmpty, "Restoring navigation must never open a new model budget")
    }

    func testStartingManualComparisonPersistsBothVisiblePhotos() async throws {
        let fixture = try Fixture(), store = try CullingStore(url: fixture.root.appendingPathComponent("culling.sqlite"))
        let batch = try await store.createBatch(name: "batch", assets: [asset("a"), asset("b")])
        let model = CullingViewModel(); model.store = store; model.batch = batch
        try await model.reloadSelection()
        model.view.selectedAssetID = "a"; model.view.selectedAssetIDs = ["a", "b"]
        model.startManualComparison()
        await model.viewSaveTask?.value
        let saved = try await store.loadBatch(id: batch.id)
        XCTAssertEqual(saved?.view.manualComparisonAssetIDs, ["a", "b"])
        XCTAssertEqual(saved?.view.selectedAssetID, "a")
        XCTAssertEqual(saved?.view.comparisonAssetID, "b")
        XCTAssertEqual(saved?.view.presentationMode, "compare")
        model.stop()
    }

    func testInitialViewKeepsSingletonsAndGroupCountWithoutImplicitSelection() async throws {
        let fixture = try Fixture(), store = try CullingStore(url: fixture.root.appendingPathComponent("culling.sqlite"))
        let batch = try await store.createBatch(name: "batch", assets: [asset("a"), asset("b"), asset("c")])
        let model = CullingViewModel(); model.store = store; model.batch = batch
        try await model.reloadSelection()
        model.groupingSnapshot = .init(groups: [group(["a", "b"], revision: 1)], orderedAssetIDs: ["a", "b", "c"])
        model.updateGroups(); model.view.filter = "initial"
        XCTAssertEqual(model.initialCardItems.map(\.id), ["a", "c"])
        model.selectAllVisible()
        XCTAssertEqual(Set(model.view.selectedAssetIDs), ["a", "b", "c"])
        XCTAssertTrue(model.selectionEvaluation.selectedIDs.isEmpty)
    }

    func testMergeExpandsHiddenMembersAndUndoKeepsManualState() async throws {
        let fixture = try Fixture(), store = try CullingStore(url: fixture.root.appendingPathComponent("culling.sqlite"))
        let batch = try await store.createBatch(name: "merge", assets: [asset("a"), asset("b"), asset("c"), asset("d")])
        for id in ["a", "b", "c", "d"] { try await store.saveSuggestion(assetID: id, suggestion: suggestion()) }
        _ = try await store.applySelection(batchID: batch.id,
            targets: [.init(assetID: "b", sourceFingerprint: "v1", expectedManualRevision: 0, verifiedSourceFingerprint: "v1")], override: .exclude)
        var second = group(["c", "d"], revision: 1); second.id = "other"
        let snapshot = CullingGroupingSnapshot(groups: [group(["a", "b"], revision: 1), second], orderedAssetIDs: ["a", "b", "c", "d"])
        try await store.saveGroupingSnapshot(batchID: batch.id, snapshot: snapshot, expectedConstraintRevision: 0)
        let model = CullingViewModel(); model.store = store; model.batch = try await store.loadBatch(id: batch.id)
        try await model.reloadSelection(); model.updateGroups()
        model.view.filter = "selected"; model.view.selectedAssetID = "a"; model.view.selectedAssetIDs = ["a", "c"]
        let before = model.selectionEvaluation.selectedIDs
        XCTAssertEqual(Set(model.mergeGroupItems.map(\.id)), ["a", "b", "c", "d"])
        model.mergeSelectedGroups(); try await settled(model); try await rebuildGrouping(model, store: store, batchID: batch.id)
        XCTAssertEqual(model.groupingSnapshot?.groups.map(\.memberIDs), [["a", "b", "c", "d"]])
        XCTAssertTrue(model.groupingSnapshot?.groups.first?.isFixed == true)
        XCTAssertEqual(model.selectionEvaluation.selectedIDs, before)
        XCTAssertTrue(model.batch!.items.allSatisfy { $0.currentGrade == 4 })
        model.performUndo(redo: false); try await settled(model); try await rebuildGrouping(model, store: store, batchID: batch.id)
        let undone = try await store.loadFixedPartitions(batchID: batch.id)
        XCTAssertTrue(undone.partitions.isEmpty)
        XCTAssertEqual(model.selectionEvaluation.selectedIDs, before)
        model.performUndo(redo: true); try await settled(model); try await rebuildGrouping(model, store: store, batchID: batch.id)
        XCTAssertEqual(model.groupingSnapshot?.groups.first?.memberIDs.count, 4)
        XCTAssertEqual(model.selectionEvaluation.selectedIDs, before)
        model.view.similarityAnchorID = "a"; model.view.filter = "groups"
        model.restoreAutomaticGrouping(); try await settled(model); try await rebuildGrouping(model, store: store, batchID: batch.id)
        let restored = try await store.loadFixedPartitions(batchID: batch.id)
        XCTAssertTrue(restored.partitions.isEmpty)
        XCTAssertEqual(model.selectionState?.records["b"]?.override, .exclude)
        model.stop()
    }

    func testLongSceneNavigationKeepsWholeGroupActionsSeparateFromWindow() async throws {
        let fixture = try Fixture(), store = try CullingStore(url: fixture.root.appendingPathComponent("culling.sqlite"))
        let ids = (0..<121).map { String(format: "%03d", $0) }
        let batch = try await store.createBatch(name: "long", assets: ids.map { asset($0) })
        let model = CullingViewModel(); model.store = store; model.batch = batch
        try await model.reloadSelection()
        model.groupingSnapshot = .init(groups: [group(ids, revision: 1)], orderedAssetIDs: ids)
        model.updateGroups(); model.view.filter = "groups"; model.view.similarityAnchorID = ids[0]
        model.view.selectedAssetID = ids[0]; model.view.selectedAssetIDs = [ids[0]]
        XCTAssertEqual(model.activeComparisonItems.count, 121)
        XCTAssertEqual(model.comparisonWindows.map { $0.memberIDs.count }, [60, 60, 5])
        XCTAssertEqual(model.comparisonWindowIndex, 0)
        model.moveComparisonWindow(1)
        XCTAssertEqual(model.comparisonWindowIndex, 1)
        XCTAssertEqual(model.current?.id, ids[58]); XCTAssertEqual(model.compareID, ids[59])
        XCTAssertEqual(model.activeComparisonItems.count, 121)
        model.moveComparisonWindow(1); XCTAssertEqual(model.comparisonWindowIndex, 2)
        model.moveComparisonWindow(-1); XCTAssertEqual(model.comparisonWindowIndex, 1)
        model.moveComparisonWindow(-1); XCTAssertEqual(model.comparisonWindowIndex, 0)
        XCTAssertNil(model.preferredDisplayID(in: ids))
        model.stop()
    }

    func testSidebarCountsAndIndependentFilterUseLatestGroupingAfterLeavingFrozenGroup() async throws {
        let fixture = try Fixture(), store = try CullingStore(url: fixture.root.appendingPathComponent("culling.sqlite"))
        let batch = try await store.createBatch(name: "sidebar", assets: [asset("a"), asset("b"), asset("c"), asset("d")])
        let model = CullingViewModel(); model.store = store; model.batch = batch
        try await model.reloadSelection()
        model.groupingSnapshot = .init(groups: [group(["a", "b"], revision: 1)], orderedAssetIDs: ["a", "b", "c", "d"])
        model.updateGroups()
        XCTAssertEqual(model.groupingCounts.total, 3)
        XCTAssertEqual(model.groupingCounts.grouped, 1)
        XCTAssertEqual(model.groupingCounts.independent, 2)
        model.view.filter = "groups"; model.view.similarityAnchorID = "a"; model.view.selectedAssetID = "a"
        model.groupingSnapshot = .init(groups: [group(["a", "b", "c"], revision: 2)], orderedAssetIDs: ["a", "b", "c", "d"])
        model.updateGroups()
        XCTAssertEqual(model.activeSimilarityGroupIDs, ["a", "b"])
        model.showSelectionSection("independent")
        XCTAssertEqual(model.visibleItems.map(\.id), ["d"])
        XCTAssertEqual(model.groupingCounts.total, 2)
        model.showSelectionSection("initial")
        XCTAssertEqual(model.initialCardItems.map(\.id), ["a", "d"])
        model.showSimilarityGroups()
        XCTAssertEqual(model.visibleItems.map(\.id), ["a", "b", "c"])
        model.stop()
    }

    private func rebuildGrouping(_ model: CullingViewModel, store: CullingStore, batchID: String) async throws {
        let loaded = try await store.loadBatch(id: batchID)
        let batch = try XCTUnwrap(loaded)
        let fixed = try await store.loadFixedPartitions(batchID: batchID)
        let snapshot = CullingGrouping.build(batchID: batchID, items: batch.items, features: [], fixedPartitions: fixed.partitions)
        try await store.saveGroupingSnapshot(batchID: batchID, snapshot: snapshot, expectedConstraintRevision: fixed.revision)
        try await model.reloadSelection()
    }

    private func settled(_ model: CullingViewModel) async throws {
        let deadline = Date().addingTimeInterval(5)
        while model.isBusy && Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(model.isBusy); XCTAssertNil(model.error)
    }
    private func suggestion(grade: Int = 4) -> CullingSuggestion { .init(sourceFingerprint: "v1", grade: grade, reason: "fixture", method: "test") }
    private func group(_ ids: [String], revision: Int64) -> CullingPhotoGroup {
        .init(id: "g", memberIDs: ids, revision: revision, sourceFingerprints: Dictionary(uniqueKeysWithValues: ids.map { ($0, "v1") }), signature: "g-\(revision)")
    }
    private func asset(_ id: String) -> MediaAssetRecord {
        .init(id: id, rootID: "root", relativePath: "\(id).jpg", standardizedPath: "/fixture/\(id).jpg", fileSize: 1,
            modificationDate: Date(timeIntervalSince1970: 1), durationMS: 0, videoTrackCount: 0, audioTrackCount: 0,
            isPlayable: true, fingerprint: "v1", status: .ready, errorMessage: nil,
            firstSeenAt: Date(timeIntervalSince1970: 1), lastSeenAt: Date(timeIntervalSince1970: 1), mediaKind: .image, pixelWidth: 100, pixelHeight: 100)
    }
    private func writePNG(_ url: URL) throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 96, height: 64, bitsPerComponent: 8, bytesPerRow: 384,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.7, green: 0.4, blue: 0.2, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 96, height: 64))
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil); XCTAssertTrue(CGImageDestinationFinalize(destination))
    }
    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("selection-workflow-\(UUID().uuidString)")
        init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: root) }
    }
}
