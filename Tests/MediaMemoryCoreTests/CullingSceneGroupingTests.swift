import Foundation
@testable import MediaMemoryCore
import XCTest

final class CullingSceneGroupingTests: XCTestCase {
    func testSceneKeepsPoseChangesAndPausesAndIgnoresRatings() throws {
        let items = (0..<6).map { item($0) }
        let angles = [0.0, 0.30, -0.20, 0.25, -0.15, 0.05]
        let times = [0.0, 2.0, 4.0, 16.0, 22.0, 25.0]
        let features = items.indices.map { feature(items[$0], angle: angles[$0], time: times[$0], hash: $0.isMultiple(of: 2) ? 0 : .max) }
        let result = build(items, features)
        XCTAssertEqual(result.groups.map(\.memberIDs), [items.map(\.id)])
        XCTAssertEqual(result.groups.first?.sceneFeatureBased, true)
        let changedRatings = items.enumerated().map { index, value -> CullingItem in
            var item = value; item.annotation = CullingAnnotation(grade: index % 6, sourceFingerprint: "v1"); return item
        }
        XCTAssertEqual(build(changedRatings.reversed(), features.reversed(), previous: result), result)
    }

    func testTimeUsesPrecisionAndStrongerEvidenceAfterThirtySeconds() {
        let items = [item(0), item(1)]
        func count(gap: Double, angle: Double, precision: Double = 0) -> Int {
            var features = [feature(items[0], angle: 0, time: 0), feature(items[1], angle: angle, time: gap)]
            features[1].captureTime?.precision = precision
            return build(items, features).groups.count
        }
        XCTAssertEqual(count(gap: 30, angle: 0.5), 1)
        XCTAssertEqual(count(gap: 30.001, angle: 0.5), 2)
        XCTAssertEqual(count(gap: 29, angle: 0.5, precision: 1), 1)
        XCTAssertEqual(count(gap: 30, angle: 0.5, precision: 1), 2)
        XCTAssertEqual(count(gap: 120, angle: 0.3), 1)
        XCTAssertEqual(count(gap: 120.001, angle: 0.3), 2)
    }

    func testSceneRejectionCannotBeBypassedByHashCollision() {
        let items = [item(0), item(1)]
        let features = [feature(items[0], angle: 0, time: 0, hash: 0), feature(items[1], angle: 1.5, time: 0.1, hash: 0)]
        XCTAssertEqual(build(items, features).groups.count, 2)
    }

    func testGradualVisualChainCannotWalkAcrossScenes() {
        let items = (0..<80).map { item($0) }
        let features = items.indices.map { feature(items[$0], angle: Double($0) * 0.08, time: Double($0)) }
        let result = build(items, features)
        XCTAssertGreaterThan(result.groups.count, 4)
        XCTAssertEqual(result.orderedAssetIDs.count, items.count)
        XCTAssertEqual(Set(result.orderedAssetIDs), Set(items.map(\.id)))
    }

    func testHistoricalRepresentativeBoundsDriftWhenMeanLooksClose() {
        let angles = [-0.5, -0.25] + Array(repeating: 0.0, count: 20) + [0.25, 0.5]
        let items = angles.indices.map { item($0) }
        let features = angles.indices.map { feature(items[$0], angle: angles[$0], time: Double($0)) }
        let result = build(items, features)
        XCTAssertEqual(result.groups.count, 2)
        XCTAssertEqual(result.groups.last?.memberIDs, [items.last!.id])
    }

    func testUnknownTimeLowTextureAndCorruptDescriptorUseConservativeFallback() throws {
        let items = [item(0), item(1)]
        var features = [feature(items[0], angle: 0, time: 0, hash: 0), feature(items[1], angle: 0.1, time: 2, hash: .max)]
        features[0].captureTime = nil; features[1].captureTime = nil
        XCTAssertEqual(build(items, features).groups.count, 2)
        features[0].captureTime = .init(lowerBound: 0, precision: 0)
        features[1].captureTime = .init(lowerBound: 2, precision: 0)
        features[1].normalizedLuminanceVariance = 0
        XCTAssertEqual(build(items, features).groups.count, 2)
        features[1].normalizedLuminanceVariance = 0.1
        features[1].sceneDescriptor?.values[0] = .nan
        XCTAssertEqual(build(items, features).groups.count, 2)
        XCTAssertNil(CullingSceneDescriptor(values: [0, 1]))
        XCTAssertNil(CullingSceneDescriptor(values: Array(repeating: 0, count: 768)))
        var invalid = descriptor(0); invalid.version = "unknown"
        XCTAssertNil(invalid.distance(to: descriptor(0)))
        invalid = descriptor(0); invalid.values[0] = 2
        XCTAssertFalse(invalid.isValid)
    }

    func testScenePathAllowsRotatedCameraButStillRespectsSourceAndClock() {
        let items = [item(0), item(1)]
        var features = [feature(items[0], angle: 0, time: 0), feature(items[1], angle: 0.2, time: 2)]
        features[1].displayWidth = 1000; features[1].displayHeight = 1500
        XCTAssertEqual(build(items, features).groups.count, 1)
        features[1].captureTime?.clockDomain = "absolute"
        XCTAssertEqual(build(items, features).groups.count, 2)
        features[1].captureTime?.clockDomain = "local-wall"
        features[1].cameraSerial = "another-camera"
        XCTAssertEqual(build(items, features).groups.count, 2)
    }

    func testMissingVectorCannotBridgeContradictingSceneEvidence() {
        let items = (0..<3).map { item($0) }
        var features = [feature(items[0], angle: 0, time: 0), feature(items[1], angle: 0, time: 0.5),
                        feature(items[2], angle: 1.5, time: 1)]
        features[1].sceneDescriptor = nil
        XCTAssertEqual(build(items, features).groups.map(\.memberIDs), [[items[0].id, items[1].id], [items[2].id]])
    }

    func testFixedMemberIsBarrierForBothSceneAndBurstScopes() {
        let items = (0..<15).map { item($0) }
        let features = items.indices.map { feature(items[$0], angle: 0, time: Double($0) * 0.1) }
        let fixed = CullingFixedPartition(id: "barrier", members: [items[7].id: "v1"])
        let result = build(items, features, fixed: [fixed])
        XCTAssertEqual(result.groups.map(\.memberIDs), [Array(items[0..<7]).map(\.id), [items[7].id], Array(items[8..<15]).map(\.id)])
        XCTAssertEqual(result.burstScopes.map { $0.memberIDs.count }, [7, 7])
        XCTAssertTrue(result.groups[1].isFixed)
    }

    func testMergingExpandsWholeGroupsAndPreservesOtherFixedPartition() throws {
        let items = (0..<5).map { item($0) }
        let groups = [group(Array(items[0..<2]), id: "a"), group(Array(items[2..<4]), id: "b"), group([items[4]], id: "c")]
        let snapshot = CullingGroupingSnapshot(groups: groups, orderedAssetIDs: items.map(\.id))
        let other = CullingFixedPartition(id: "keep", members: [items[4].id: "v1"])
        let result = try CullingGrouping.merging(groupIDs: ["a", "b"], snapshot: snapshot, items: items, existing: [other])
        XCTAssertTrue(result.contains(other))
        XCTAssertEqual(result.first { $0.id != "keep" }?.members.count, 4)
        XCTAssertThrowsError(try CullingGrouping.merging(groupIDs: ["a"], snapshot: snapshot, items: items))
        var changed = items; changed[1].asset.fingerprint = "new"
        XCTAssertThrowsError(try CullingGrouping.merging(groupIDs: ["a", "b"], snapshot: snapshot, items: changed))
    }

    func testLargeWindowsCoverAllMembersWithTwoFrameOverlapAndStableAppend() {
        for count in [60, 61, 118, 119, 120, 121, 1000] {
            let items = (0..<count).map { item($0) }
            let windows = CullingGrouping.comparisonScopes(for: group(items), constraintRevision: "fixed")
            XCTAssertEqual(Set(windows.flatMap(\.memberIDs)), Set(items.map(\.id)))
            XCTAssertTrue(windows.allSatisfy { (2...60).contains($0.memberIDs.count) })
            for (a, b) in zip(windows, windows.dropFirst()) { XCTAssertEqual(Array(a.memberIDs.suffix(2)), Array(b.memberIDs.prefix(2))) }
            if count > 60 { XCTAssertTrue(windows.allSatisfy { $0.kind == .sceneWindow }) }
        }
        let old = CullingGrouping.comparisonScopes(for: group((0..<121).map { item($0) }), constraintRevision: "fixed")
        var appended = group((0..<122).map { item($0) }); appended.signature = "new-whole-group"
        let new = CullingGrouping.comparisonScopes(for: appended, constraintRevision: "fixed")
        XCTAssertEqual(old[0], new[0]); XCTAssertEqual(old[1], new[1])
        XCTAssertEqual(old[2].id, new[2].id); XCTAssertNotEqual(old[2].revision, new[2].revision)
    }

    func testPartialBurstNeverSuppressesTheRestOfAScene() {
        let items = (0..<20).map { item($0) }
        let burstItems = Array(items[4..<12])
        let burst = CullingGroupingScope(id: "burst", memberIDs: burstItems.map(\.id),
            sourceFingerprints: Dictionary(uniqueKeysWithValues: burstItems.map { ($0.id, "v1") }), revision: "b", kind: .burst)
        var snapshot = CullingGroupingSnapshot(groups: [group(items)], burstScopes: [burst], orderedAssetIDs: items.map(\.id))
        let planned = CullingGrouping.comparisonScopes(in: snapshot)
        XCTAssertEqual(planned.count, 1); XCTAssertEqual(planned.first?.memberIDs.count, 20)
        snapshot.groups[0].sceneFeatureBased = false
        let fallback = CullingGrouping.comparisonScopes(in: snapshot)
        XCTAssertTrue(fallback.contains { $0.memberIDs.count == 20 })
        XCTAssertTrue(fallback.contains { $0.kind == .burst })
    }

    func testLegacyFeaturesRemainReadableAndCurrentVersionWins() async throws {
        let directory = try Directory(); let store = try CullingStore(url: directory.database)
        let batch = try await store.createBatch(name: "legacy", assets: [asset(0)])
        var legacy = feature(batch.items[0], angle: 0, time: 0)
        legacy.featureVersion = CullingGroupingFeature.legacyVersion; legacy.sceneDescriptor = nil
        try await store.saveGroupingFeatures([legacy])
        let old = try await store.loadGroupingFeatures(assetIDs: [batch.items[0].id])
        XCTAssertEqual(old[batch.items[0].id]?.featureVersion, CullingGroupingFeature.legacyVersion)
        let current = feature(batch.items[0], angle: 0.1, time: 0)
        try await store.saveGroupingFeatures([current])
        let loaded = try await store.loadGroupingFeatures(assetIDs: [batch.items[0].id])
        XCTAssertEqual(loaded[batch.items[0].id], current)
        let data = try JSONEncoder().encode(legacy)
        XCTAssertNil(try JSONDecoder().decode(CullingGroupingFeature.self, from: data).sceneDescriptor)
        let changed = asset(0, fingerprint: "v2")
        try await store.synchronizeAssets([changed])
        let empty = try await store.loadGroupingFeatures(assetIDs: [batch.items[0].id])
        XCTAssertTrue(empty.isEmpty)
    }

    func testTransactionRejectsChangedGroupAndIncompleteSnapshot() async throws {
        let directory = try Directory(); let store = try CullingStore(url: directory.database)
        let batch = try await store.createBatch(name: "merge", assets: (0..<4).map { asset($0) })
        var snapshot = CullingGroupingSnapshot(groups: [group(Array(batch.items[0..<2]), id: "a"), group(Array(batch.items[2..<4]), id: "b")], orderedAssetIDs: batch.items.map(\.id))
        try await store.saveGroupingSnapshot(batchID: batch.id, snapshot: snapshot, expectedConstraintRevision: 0)
        let partitions = try CullingGrouping.merging(groupIDs: ["a", "b"], snapshot: snapshot, items: batch.items)
        snapshot.groups[0].signature = "new"
        try await store.saveGroupingSnapshot(batchID: batch.id, snapshot: snapshot, expectedConstraintRevision: 0)
        do {
            _ = try await store.saveFixedPartitions(batchID: batch.id, partitions: partitions, expectedRevision: 0,
                expectedGroupSignatures: ["a": "original", "b": "original"])
            XCTFail("Changed automatic grouping must reject an old merge confirmation")
        } catch CullingSelectionError.staleConstraints { }
        let fixed = try await store.loadFixedPartitions(batchID: batch.id)
        XCTAssertTrue(fixed.partitions.isEmpty)
        snapshot.groups.removeLast()
        do {
            try await store.saveGroupingSnapshot(batchID: batch.id, snapshot: snapshot, expectedConstraintRevision: 0)
            XCTFail("orderedAssetIDs alone cannot make a snapshot complete")
        } catch CullingSelectionError.invalidOperation { }
    }

    func testAppendRetainsUnchangedWindowButInvalidatesChangedTail() async throws {
        let directory = try Directory(); let store = try CullingStore(url: directory.database)
        let batch = try await store.createBatch(name: "long", assets: (0..<61).map { asset($0) })
        let initial = CullingGroupingSnapshot(groups: [group(batch.items)], orderedAssetIDs: batch.items.map(\.id))
        try await store.saveGroupingSnapshot(batchID: batch.id, snapshot: initial, expectedConstraintRevision: 0)
        var control = try await store.loadSelectionState(batchID: batch.id).control
        control.automaticSuggestionsEnabled = true
        _ = try await store.saveComparisonControl(batchID: batch.id, control: control, expectedRevision: control.revision)
        let scopes = CullingGrouping.comparisonScopes(in: initial)
        var runs: [CullingStoredComparisonRun] = []
        for scope in scopes {
            runs.append(try await store.startComparisonRun(batchID: batch.id, scopeID: scope.id,
                sourceFingerprints: scope.sourceFingerprints, inputRevision: scope.revision, payload: Data(), requestLimit: 6,
                foreground: false, expectedConstraintRevision: 0))
        }
        let appended = try await store.appendAssets(batchID: batch.id, assets: [asset(61)])
        var whole = group(appended.items); whole.signature = "appended"
        try await store.saveGroupingSnapshot(batchID: batch.id,
            snapshot: .init(groups: [whole], orderedAssetIDs: appended.items.map(\.id)), expectedConstraintRevision: 0)
        let loaded = try await store.loadComparisonRuns(batchID: batch.id)
        XCTAssertEqual(loaded.first { $0.id == runs[0].id }?.status, .queued)
        XCTAssertEqual(loaded.first { $0.id == runs[1].id }?.status, .stale)
    }

    private func descriptor(_ angle: Double) -> CullingSceneDescriptor {
        var values = Array(repeating: Float(0), count: CullingSceneDescriptor.dimension)
        values[0] = Float(cos(angle)); values[1] = Float(sin(angle))
        return CullingSceneDescriptor(values: values)!
    }
    private func asset(_ n: Int, fingerprint: String = "v1") -> MediaAssetRecord {
        let id = String(format: "%04d", n)
        return .init(id: id, rootID: "test", relativePath: "IMG_\(id).jpg", standardizedPath: "/scene/IMG_\(id).jpg",
            fileSize: 100, modificationDate: Date(timeIntervalSince1970: 1), durationMS: 0, videoTrackCount: 0,
            audioTrackCount: 0, isPlayable: true, fingerprint: fingerprint, status: .ready, errorMessage: nil,
            firstSeenAt: Date(timeIntervalSince1970: 1), lastSeenAt: Date(timeIntervalSince1970: 1), mediaKind: .image,
            pixelWidth: 1500, pixelHeight: 1000)
    }
    private func item(_ n: Int) -> CullingItem {
        .init(asset: CullingAssetSnapshot(asset(n)), annotation: .init(), review: .init(),
            suggestion: .init(sourceFingerprint: "v1", grade: 4, reason: "test", method: "test"), isAvailable: true)
    }
    private func feature(_ item: CullingItem, angle: Double, time: Double, hash: UInt64 = 0) -> CullingGroupingFeature {
        .init(assetID: item.id, sourceFingerprint: "v1", captureTime: .init(lowerBound: time, precision: 0),
            displayWidth: 1500, displayHeight: 1000, perceptualHash: hash, normalizedLuminanceVariance: 0.1,
            sceneDescriptor: descriptor(angle))
    }
    private func group(_ items: [CullingItem], id: String = "scene") -> CullingPhotoGroup {
        .init(id: id, memberIDs: items.map(\.id), sourceFingerprints: Dictionary(uniqueKeysWithValues: items.map { ($0.id, "v1") }),
            signature: "original", sceneFeatureBased: true)
    }
    private func build<S: Sequence, F: Sequence>(_ items: S, _ features: F, fixed: [CullingFixedPartition] = [],
                                               previous: CullingGroupingSnapshot? = nil) -> CullingGroupingSnapshot
    where S.Element == CullingItem, F.Element == CullingGroupingFeature {
        CullingGrouping.build(batchID: "test", items: Array(items), features: Array(features), fixedPartitions: fixed, previous: previous)
    }
    private final class Directory {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("scene-test-\(UUID().uuidString)")
        var database: URL { root.appendingPathComponent("culling.sqlite") }
        init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: root) }
    }
}
